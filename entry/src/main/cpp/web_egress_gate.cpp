#include "web_egress_gate.h"
#ifndef MUSE_OHOS_NETWORK_BINDING
#include "web_egress_gate_test.h"
#endif

#include <arpa/inet.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_set>
#include <vector>
#ifdef MUSE_OHOS_NETWORK_BINDING
#include <hilog/log.h>
#include <network/netmanager/net_connection.h>
#endif

namespace muse {
namespace {
constexpr size_t MAX_HEADER = 32768;
constexpr size_t MAX_CLIENTS = 64;
// Relay workers only hold small header/relay buffers (~20 KB deepest frame),
// so cap each detached thread stack at 256 KB (>= PTHREAD_STACK_MIN) to keep
// peak virtual/RSS memory compact under 64 concurrent SSE/WS/media tunnels.
constexpr size_t RELAY_THREAD_STACK_BYTES = 256 * 1024;
constexpr size_t RELAY_STACK_PAGE_BYTES = 4096;
constexpr int IO_SLICE_MS = 1000;
constexpr int CONNECT_TIMEOUT_MS = 10000;
constexpr int HANDOFF_WAIT_MS = 12000;
constexpr int SEND_TIMEOUT_MS = 30000;
constexpr int ACCEPT_BACKOFF_MS = 50;
#ifndef MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS
// Keep quiet streams alive while bounding black-holed tunnel resources.
#define MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS 300000
#endif
constexpr int RELAY_IDLE_TIMEOUT_MS = MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS;
static_assert(RELAY_IDLE_TIMEOUT_MS > 0, "relay idle timeout must be positive");

#ifndef MUSE_OHOS_NETWORK_BINDING
std::atomic<int> testDefaultNetwork{1};
#endif

struct Route {
    uint64_t epoch = 0;
    int upstreamPort = -1; // -1 blocks; 0 is an intentional direct route.
    int directNetworkId = 0;
};

struct Gate {
    std::mutex mutex;
    int listener = -1;
    int port = 0;
    bool watchdogStarted = false;
    Route route;
    bool waitingForRoute = false;
    int pausedProxyPort = -1;
    int64_t resumeBy = 0;
    std::condition_variable routeChanged;
    unsigned loggedStages = 0;
    size_t clients = 0;
    std::unordered_set<int> sockets;
};

// Native process owner: renderer/account remounts must not destroy live routes.
Gate &State()
{
    static Gate *gate = new Gate();
    return *gate;
}

int64_t NowMs()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

size_t RelayThreadStackBytes()
{
    size_t bytes = RELAY_THREAD_STACK_BYTES;
#ifdef PTHREAD_STACK_MIN
    const size_t minimum = static_cast<size_t>(PTHREAD_STACK_MIN);
    if (bytes < minimum) {
        bytes = minimum;
    }
#endif
    return (bytes + RELAY_STACK_PAGE_BYTES - 1) & ~(RELAY_STACK_PAGE_BYTES - 1);
}

bool CurrentLocked(const Gate &gate, const Route &route)
{
    return gate.route.epoch == route.epoch && gate.route.upstreamPort >= 0;
}

// A repeated proxy handoff can extend the pause while a worker is asleep.
void WaitForRoute(Gate &gate, std::unique_lock<std::mutex> &lock, const Route &route, int64_t deadline)
{
    while (gate.waitingForRoute && gate.route.epoch == route.epoch) {
        const int64_t until = gate.pausedProxyPort > 0 ? std::min(deadline, gate.resumeBy) : deadline;
        const int64_t remaining = until - NowMs();
        if (remaining <= 0) {
            break;
        }
        gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining));
    }
}

// No sends while approval is pending. Only an already proxied route can wait.
bool AwaitRoute(Gate &gate, std::unique_lock<std::mutex> &lock, const Route &route, int64_t deadline = INT64_MAX)
{
    if (route.upstreamPort > 0 && gate.pausedProxyPort == route.upstreamPort) {
        WaitForRoute(gate, lock, route, deadline);
    }
    return CurrentLocked(gate, route) && gate.route.upstreamPort == route.upstreamPort;
}

bool Current(const Route &route, int64_t deadline = INT64_MAX)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    return AwaitRoute(gate, lock, route, deadline);
}

enum class IoStage : unsigned { DNS, BIND, CONNECT, RECEIVED, HEADER, NETWORK_CHANGED };

// At most one numeric sample per stage per route. Never log a destination.
void TraceIo(const Route &route, IoStage stage, int code)
{
#ifdef MUSE_OHOS_NETWORK_BINDING
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        const unsigned bit = 1U << static_cast<unsigned>(stage);
        if (!CurrentLocked(gate, route) || (gate.loggedStages & bit) != 0) {
            return;
        }
        gate.loggedStages |= bit;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x4D55, "WebEgressIO",
        "epoch=%{public}llu proxy=%{public}d stage=%{public}u code=%{public}d",
        static_cast<unsigned long long>(route.epoch), route.upstreamPort > 0 ? 1 : 0,
        static_cast<unsigned>(stage), code);
#else
    (void)route;
    (void)stage;
    (void)code;
#endif
}

bool ConfigureSocket(int fd)
{
    const int noDelay = 1;
    const int flags = fcntl(fd, F_GETFL, 0);
    return setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay)) == 0 &&
        flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 &&
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
}

void CloseSocket(int fd)
{
    if (fd < 0) {
        return;
    }
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        gate.sockets.erase(fd);
        // Keep fd ownership under this lock until close; a barrier must never
        // shut down a recycled descriptor now belonging to another subsystem.
        close(fd);
    }
}

bool Wait(int fd, short events, const Route &route, int64_t deadline)
{
    while (Current(route, deadline)) {
        const int64_t remaining = deadline - NowMs();
        if (remaining <= 0) {
            return false;
        }
        pollfd pending{fd, events, 0};
        const int timeout = static_cast<int>(std::min<int64_t>(remaining, IO_SLICE_MS));
        const int result = poll(&pending, 1, timeout);
        if (result < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (result > 0) {
            if ((pending.revents & events) != 0) {
                return true;
            }
            if ((pending.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
                return false;
            }
        }
    }
    return false;
}

void BlockLocked(Gate &gate);

// The system can switch its default route before ArkTS receives netLost.
// Check from the relay thread, never under the gate lock or on the UI thread.
// DNS and sockets remain pinned to the approved handle even if the OS changes
// the default between this check and the following system call.
bool AllowOutbound(const Route &route)
{
    if (route.upstreamPort != 0) {
        return route.upstreamPort > 0;
    }
#ifdef MUSE_OHOS_NETWORK_BINDING
    NetConn_NetHandle current{};
    const bool approved = OH_NetConn_GetDefaultNet(&current) == 0 &&
        current.netId > 0 && current.netId == route.directNetworkId;
#else
    const int network = testDefaultNetwork.load();
    const bool approved = network > 0 && network == route.directNetworkId;
#endif
    if (approved) {
        return true;
    }
    TraceIo(route, IoStage::NETWORK_CHANGED, ENETDOWN);
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (CurrentLocked(gate, route) && gate.route.upstreamPort == 0 &&
        gate.route.directNetworkId == route.directNetworkId) {
        // A late check for an old route must never cut a newly verified one.
        BlockLocked(gate);
    }
    return false;
}

bool SendAll(int fd, const char *bytes, size_t length, const Route &route, bool outbound = true)
{
    const int64_t deadline = NowMs() + SEND_TIMEOUT_MS;
    size_t sent = 0;
    while (sent < length) {
        if (outbound && !AllowOutbound(route)) {
            return false;
        }
        ssize_t count;
        {
            Gate &gate = State();
            std::unique_lock<std::mutex> lock(gate.mutex);
            if (!AwaitRoute(gate, lock, route)) {
                return false;
            }
            // Nonblocking send is serialized with the barrier. Once Block
            // returns, no worker with the previous epoch may send a byte.
            count = send(fd, bytes + sent, length - sent, MSG_NOSIGNAL);
        }
        if (count > 0) {
            sent += static_cast<size_t>(count);
        } else if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            if (!Wait(fd, POLLOUT, route, deadline)) {
                return false;
            }
        } else {
            return false;
        }
    }
    return true;
}

// Keep at most two nonblocking connects in this relay worker. Each socket
// remains registered with the route barrier until closed or handed to Serve.
constexpr int DIAL_STAGGER_MS = 250;
constexpr int DIAL_ROTATE_MS = 1500;

struct PendingDials {
    pollfd sockets[2]{};
    int64_t started[2]{};
    size_t count = 0;

    void Add(int fd)
    {
        started[count] = NowMs();
        sockets[count++] = {fd, POLLOUT, 0};
    }

    int Take(size_t index)
    {
        const int fd = sockets[index].fd;
        if (++index < count) {
            sockets[index - 1] = sockets[index];
            started[index - 1] = started[index];
        }
        --count;
        return fd;
    }

    ~PendingDials()
    {
        while (count > 0) {
            CloseSocket(Take(count - 1));
        }
    }
};

// Alternate IPv4/IPv6 while preserving the resolver's order within each
// family. Literal addresses take the same path, without heap allocations.
struct DialOrder {
    const addrinfo *next;
    const addrinfo *other;

    explicit DialOrder(const addrinfo *list) : next(list), other(list)
    {
        while (other && other->ai_family == list->ai_family) {
            other = other->ai_next;
        }
    }

    const addrinfo *Pop()
    {
        const addrinfo *address = next;
        do {
            next = next->ai_next;
        } while (next && next->ai_family != address->ai_family);
        if (other) {
            const addrinfo *following = other;
            other = next;
            next = following;
        }
        return address;
    }
};

int DialAddresses(const addrinfo *addresses, const Route &route)
{
    const int64_t deadline = NowMs() + CONNECT_TIMEOUT_MS;
    DialOrder order(addresses);
    PendingDials pending;
    int64_t launchAt = 0;
    while ((order.next || pending.count > 0) && Current(route, deadline) && NowMs() < deadline) {
        if (order.next && (pending.count == 0 || NowMs() >= launchAt)) {
            // Do not throw away a slow first attempt just to start a second.
            // If both stall, retire only the oldest after allowing a SYN retry.
            if (pending.count == 2) {
                CloseSocket(pending.Take(0));
            }
            const addrinfo *address = order.Pop();
            const int fd = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
            if (fd < 0) {
                continue;
            }
            if (!ConfigureSocket(fd)) {
                close(fd);
                continue;
            }
#ifdef MUSE_OHOS_NETWORK_BINDING
            if (route.upstreamPort == 0) {
                NetConn_NetHandle network{route.directNetworkId};
                const int bindResult = OH_NetConn_BindSocket(fd, &network);
                if (bindResult != 0) {
                    TraceIo(route, IoStage::BIND, bindResult);
                    close(fd);
                    continue;
                }
            }
#endif
            if (!AllowOutbound(route)) {
                close(fd);
                return -1;
            }
            int result;
            int error;
            {
                Gate &gate = State();
                std::lock_guard<std::mutex> lock(gate.mutex);
                if (!CurrentLocked(gate, route) || NowMs() >= deadline) {
                    close(fd);
                    return -1;
                }
                gate.sockets.insert(fd);
                // Nonblocking connect cannot cross a completed barrier.
                result = connect(fd, address->ai_addr, address->ai_addrlen);
                error = errno;
            }
            if (result < 0 && error != EINPROGRESS) {
                TraceIo(route, IoStage::CONNECT, error);
                CloseSocket(fd);
                continue;
            }
            pending.Add(fd);
            if (result == 0) {
                return AllowOutbound(route) && Current(route, deadline) && NowMs() < deadline ?
                    pending.Take(pending.count - 1) : -1;
            }
            launchAt = pending.count == 2 ? pending.started[0] + DIAL_ROTATE_MS : NowMs() + DIAL_STAGGER_MS;
        }

        const int64_t now = NowMs();
        int64_t wakeAt = deadline;
        if (order.next && launchAt < wakeAt) {
            wakeAt = launchAt;
        }
        if (wakeAt <= now) {
            continue;
        }
        const int timeout = static_cast<int>(std::min<int64_t>(wakeAt - now, IO_SLICE_MS));
        const int ready = poll(pending.sockets, pending.count, timeout);
        if (ready < 0) {
            if (errno == EINTR) { continue; }
            return -1;
        }
        if (ready == 0) {
            continue;
        }
        for (size_t i = 0; i < pending.count;) {
            const pollfd &candidate = pending.sockets[i];
            if (candidate.revents == 0) {
                ++i;
                continue;
            }
            int error = 0;
            socklen_t size = sizeof(error);
            if (getsockopt(candidate.fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0) {
                error = errno;
            }
            if (error == 0 && (candidate.revents & POLLOUT) != 0 &&
                (candidate.revents & (POLLERR | POLLHUP | POLLNVAL)) == 0) {
                // Exactly one transport reaches CONNECT 200 or request writes.
                return AllowOutbound(route) && Current(route, deadline) && NowMs() < deadline ?
                    pending.Take(i) : -1;
            }
            TraceIo(route, IoStage::CONNECT, error == 0 ? ECONNABORTED : error);
            CloseSocket(pending.Take(i));
            launchAt = 0; // A hard failure need not wait for the stagger.
        }
    }
    if (pending.count > 0 && NowMs() >= deadline) {
        TraceIo(route, IoStage::CONNECT, ETIMEDOUT);
    }
    return -1;
}

int Connect(const std::string &host, int port, const Route &route)
{
    if (!Current(route) || !AllowOutbound(route)) {
        return -1;
    }
    // Stack-owned literals bypass both resolvers and still use the same
    // network binding, epoch barrier and socket configuration as DNS results.
    addrinfo literal{};
    literal.ai_socktype = SOCK_STREAM;
    sockaddr_in v4{};
    sockaddr_in6 v6{};
    if (inet_pton(AF_INET, host.c_str(), &v4.sin_addr) == 1) {
        v4.sin_family = AF_INET;
        v4.sin_port = htons(port);
        literal.ai_family = AF_INET;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v4);
        literal.ai_addrlen = sizeof(v4);
        return DialAddresses(&literal, route);
    }
    if (inet_pton(AF_INET6, host.c_str(), &v6.sin6_addr) == 1) {
        v6.sin6_family = AF_INET6;
        v6.sin6_port = htons(port);
        literal.ai_family = AF_INET6;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v6);
        literal.ai_addrlen = sizeof(v6);
        return DialAddresses(&literal, route);
    }

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICSERV;
    addrinfo *addresses = nullptr;
    const std::string service = std::to_string(port);
    int resolved = -1;
#ifdef MUSE_OHOS_NETWORK_BINDING
    if (route.upstreamPort == 0) {
        std::vector<char> hostText(host.begin(), host.end());
        std::vector<char> serviceText(service.begin(), service.end());
        hostText.push_back('\0');
        serviceText.push_back('\0');
        resolved = OH_NetConn_GetAddrInfo(hostText.data(), serviceText.data(), &hints,
            &addresses, route.directNetworkId);
    } else {
        resolved = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
    }
#else
    resolved = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
#endif
    if (resolved != 0) {
        TraceIo(route, IoStage::DNS, resolved);
        return -1;
    }
    const int connected = Current(route) ? DialAddresses(addresses, route) : -1;
#ifdef MUSE_OHOS_NETWORK_BINDING
    if (route.upstreamPort == 0) {
        OH_NetConn_FreeDnsResult(addresses);
    } else {
        freeaddrinfo(addresses);
    }
#else
    freeaddrinfo(addresses);
#endif
    return connected;
}

bool ReadHeader(int client, std::string &request, size_t &headerEnd, const Route &route)
{
    const int64_t deadline = NowMs() + CONNECT_TIMEOUT_MS;
    char bytes[4096];
    while (request.size() < MAX_HEADER && Wait(client, POLLIN, route, deadline)) {
        const ssize_t count = recv(client, bytes, sizeof(bytes), 0);
        if (count > 0) {
            request.append(bytes, static_cast<size_t>(count));
            const size_t end = request.find("\r\n\r\n");
            if (end != std::string::npos) {
                headerEnd = end + 4;
                return headerEnd <= MAX_HEADER;
            }
        } else if (count == 0 || (errno != EAGAIN && errno != EINTR)) {
            return false;
        }
    }
    return false;
}

bool ParseAuthority(const std::string &authority, int defaultPort, std::string &host, int &port)
{
    if (authority.empty() || authority.size() > 1024) {
        return false;
    }
    std::string portText;
    if (authority[0] == '[') {
        const size_t end = authority.find(']');
        if (end == std::string::npos) {
            return false;
        }
        host = authority.substr(1, end - 1);
        if (end + 1 < authority.size()) {
            if (authority[end + 1] != ':') {
                return false;
            }
            portText = authority.substr(end + 2);
            if (portText.empty()) {
                return false;
            }
        }
    } else {
        const size_t colon = authority.find(':');
        host = authority.substr(0, colon);
        if (colon != std::string::npos) {
            portText = authority.substr(colon + 1);
            if (portText.empty()) {
                return false;
            }
        }
    }
    if (host.empty() || host.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:") != std::string::npos) {
        return false;
    }
    port = defaultPort;
    if (!portText.empty()) {
        if (portText.size() > 5 || portText.find_first_not_of("0123456789") != std::string::npos) {
            return false;
        }
        port = 0;
        for (char digit : portText) {
            port = port * 10 + (digit - '0');
        }
    }
    return port > 0 && port <= 65535;
}

std::string Lower(std::string text)
{
    for (char &letter : text) {
        if (letter >= 'A' && letter <= 'Z') {
            letter += 'a' - 'A';
        }
    }
    return text;
}

bool HasHeaderToken(std::string_view value, std::string_view token)
{
    while (!value.empty()) {
        const size_t comma = value.find(',');
        const std::string_view item = value.substr(0, comma);
        const size_t start = item.find_first_not_of(" \t");
        if (start != std::string_view::npos &&
            item.substr(start, item.find_last_not_of(" \t") - start + 1) == token) {
            return true;
        }
        if (comma == std::string_view::npos) {
            break;
        }
        value.remove_prefix(comma + 1);
    }
    return false;
}

bool DirectRequest(const std::string &request, size_t headerEnd, std::string &host,
    int &port, bool &tunnel, std::string &forward)
{
    const size_t lineEnd = request.find("\r\n");
    const size_t space = request.find(' ');
    const size_t version = request.find(' ', space == std::string::npos ? 0 : space + 1);
    if (space == std::string::npos || version == std::string::npos || version >= lineEnd ||
        lineEnd == std::string::npos || space > 32 ||
        request.substr(version + 1, lineEnd - version - 1) != "HTTP/1.1") {
        return false;
    }
    const std::string method = request.substr(0, space);
    const std::string target = request.substr(space + 1, version - space - 1);
    tunnel = method == "CONNECT";
    if (tunnel) {
        return ParseAuthority(target, 443, host, port);
    }
    const bool wsTarget = target.compare(0, 5, "ws://") == 0;
    if (!wsTarget && target.compare(0, 7, "http://") != 0) {
        return false;
    }
    const size_t authorityStart = wsTarget ? 5 : 7;
    const size_t pathStart = target.find_first_of("/?", authorityStart);
    const std::string authority = target.substr(authorityStart,
        pathStart == std::string::npos ? std::string::npos : pathStart - authorityStart);
    if (!ParseAuthority(authority, 80, host, port)) {
        return false;
    }
    std::string resource = pathStart == std::string::npos ? "/" : target.substr(pathStart);
    if (!resource.empty() && resource[0] == '?') {
        resource = "/" + resource;
    }
    forward = method + " " + resource + " HTTP/1.1\r\n";
    bool connectionUpgrade = false;
    bool websocketUpgrade = false;
    size_t start = lineEnd + 2;
    while (start < headerEnd - 2) {
        const size_t end = request.find("\r\n", start);
        if (end == std::string::npos) {
            return false;
        }
        const std::string line = request.substr(start, end - start);
        const size_t colon = line.find(':');
        if (colon == std::string::npos) {
            return false;
        }
        const std::string name = Lower(line.substr(0, colon));
        if (name == "connection") {
            connectionUpgrade |= HasHeaderToken(Lower(line.substr(colon + 1)), "upgrade");
        } else if (name == "upgrade") {
            websocketUpgrade |= HasHeaderToken(Lower(line.substr(colon + 1)), "websocket");
        } else if (name != "proxy-connection" && name != "proxy-authorization") {
            forward += line + "\r\n";
        }
        start = end + 2;
    }
    if (method == "GET" && connectionUpgrade && websocketUpgrade) {
        forward += "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
    } else if (wsTarget) {
        return false;
    } else {
        // One destination per plain HTTP connection; prevent cross-host reuse.
        forward += "Connection: close\r\n\r\n";
    }
    forward += request.substr(headerEnd);
    return true;
}

void Relay(int client, int upstream, const Route &route)
{
    char buffer[16384];
    bool observedReply = false;
    const int sockets[2] = {client, upstream};
    pollfd pending[2] = {{client, POLLIN, 0}, {upstream, POLLIN, 0}};
    int64_t idleDeadline = NowMs() + RELAY_IDLE_TIMEOUT_MS;
    while ((pending[0].fd >= 0 || pending[1].fd >= 0) && Current(route)) {
        const int64_t remaining = idleDeadline - NowMs();
        if (remaining <= 0) {
            return;
        }
        const int timeout = static_cast<int>(remaining < INT_MAX ? remaining : INT_MAX);
        const int count = poll(pending, 2, timeout);
        if (count < 0 && errno != EINTR) {
            return;
        }
        if (count == 0) {
            return;
        }
        for (size_t i = 0; i < 2 && count > 0; i++) {
            const short events = pending[i].revents;
            if ((events & (POLLERR | POLLNVAL)) != 0) {
                return;
            }
            if ((events & (POLLIN | POLLHUP)) == 0) {
                continue;
            }
            // POLLHUP may accompany more than one buffer of queued data.
            const ssize_t bytes = recv(pending[i].fd, buffer, sizeof(buffer), 0);
            const bool wouldBlock = bytes < 0 && (errno == EAGAIN || errno == EWOULDBLOCK);
            if ((bytes < 0 && errno == EINTR) || (wouldBlock && !(events & POLLHUP))) {
                continue;
            }
            const int peer = sockets[1 - i];
            if (bytes == 0 || (wouldBlock && (events & POLLHUP))) {
                // A negative fd suppresses even a sticky HUP. Keep the original
                // socket available as the destination of the reverse stream.
                pending[i].fd = -1;
                Gate &gate = State();
                std::unique_lock<std::mutex> lock(gate.mutex);
                if (!AwaitRoute(gate, lock, route) || shutdown(peer, SHUT_WR) < 0) {
                    return;
                }
                continue;
            }
            if (bytes < 0 || !SendAll(peer, buffer, static_cast<size_t>(bytes), route, i == 0)) {
                return;
            }
            idleDeadline = NowMs() + RELAY_IDLE_TIMEOUT_MS;
            if (i == 1 && !observedReply) {
                observedReply = true;
                TraceIo(route, IoStage::RECEIVED, 0);
            }
        }
    }
}

void Serve(int client, Route route)
{
    int upstream = -1;
    // Only sockets accepted AFTER the synchronous cut may wait. No DNS,
    // connect, read or write occurs until the same epoch gets a route.
    if (route.upstreamPort < 0) {
        Gate &gate = State();
        std::unique_lock<std::mutex> lock(gate.mutex);
        WaitForRoute(gate, lock, route, gate.pausedProxyPort > 0 ? INT64_MAX : NowMs() + HANDOFF_WAIT_MS);
        if (CurrentLocked(gate, route)) {
            route = gate.route;
        }
    }
    std::string request;
    size_t headerEnd = 0;
    if (route.upstreamPort >= 0 && ReadHeader(client, request, headerEnd, route)) {
        std::string host;
        std::string forward;
        int port = 0;
        bool tunnel = false;
        if (route.upstreamPort > 0) {
            upstream = Connect("127.0.0.1", route.upstreamPort, route);
            forward = request;
        } else if (DirectRequest(request, headerEnd, host, port, tunnel, forward)) {
            upstream = Connect(host, port, route);
            if (upstream >= 0 && tunnel) {
                const std::string established = "HTTP/1.1 200 Connection Established\r\n\r\n";
                if (!SendAll(client, established.data(), established.size(), route, false)) {
                    CloseSocket(upstream);
                    upstream = -1;
                }
                forward = request.substr(headerEnd);
            }
        } else {
            TraceIo(route, IoStage::HEADER, EPROTO);
        }
        if (upstream >= 0 && SendAll(upstream, forward.data(), forward.size(), route)) {
            Relay(client, upstream, route);
        }
    }
    CloseSocket(upstream);
    CloseSocket(client);
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    gate.clients--;
}

struct RelayJob {
    int client;
    Route route;
};

void *RelayThreadMain(void *argument)
{
    std::unique_ptr<RelayJob> job(static_cast<RelayJob *>(argument));
    Serve(job->client, job->route);
    return nullptr;
}

bool StartDetached(void *(*entry)(void *), void *argument, size_t stackBytes = 0)
{
    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) != 0) {
        return false;
    }
    bool started = false;
    if ((stackBytes == 0 || pthread_attr_setstacksize(&attributes, stackBytes) == 0) &&
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED) == 0) {
        pthread_t thread;
        started = pthread_create(&thread, &attributes, entry, argument) == 0;
    }
    pthread_attr_destroy(&attributes);
    return started;
}

bool StartRelayThread(int client, const Route &route)
{
    RelayJob *job = new (std::nothrow) RelayJob{client, route};
    if (job == nullptr || !StartDetached(RelayThreadMain, job, RelayThreadStackBytes())) {
        delete job;
        return false;
    }
    return true;
}

void *AcceptLoop(void *)
{
    Gate &gate = State();
    int listener;
    {
        // Ensure holds this lock until it has published the new listener.
        std::lock_guard<std::mutex> lock(gate.mutex);
        listener = gate.listener;
    }
    bool invalid = false;
    while (true) {
        pollfd pending{listener, POLLIN, 0};
        const int polled = poll(&pending, 1, -1);
        if (polled < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (errno == ENOMEM || errno == EAGAIN) {
                std::this_thread::sleep_for(std::chrono::milliseconds(ACCEPT_BACKOFF_MS));
                continue;
            }
            break;
        }
        if (polled == 0) {
            continue;
        }
        if ((pending.revents & (POLLERR | POLLNVAL | POLLHUP)) != 0) {
            invalid = (pending.revents & POLLNVAL) != 0;
            break;
        }
        if ((pending.revents & POLLIN) == 0) {
            break;
        }
        Route route;
        int client = -1;
        bool accepted = false;
        int acceptError = 0;
        {
            std::lock_guard<std::mutex> lock(gate.mutex);
            client = accept(listener, nullptr, nullptr);
            if (client < 0) {
                acceptError = errno;
            } else if ((gate.route.upstreamPort >= 0 || gate.waitingForRoute) && gate.clients < MAX_CLIENTS &&
                ConfigureSocket(client)) {
                route = gate.route;
                gate.sockets.insert(client);
                gate.clients++;
                accepted = true;
            }
        }
        if (client < 0) {
            if (acceptError == EBADF || acceptError == ENOTSOCK || acceptError == EINVAL) {
                invalid = acceptError != EINVAL;
                break;
            }
            if (acceptError == EMFILE || acceptError == ENFILE || acceptError == ENOBUFS || acceptError == ENOMEM) {
                // Leave the barrier lock available while the process is resource-starved.
                std::this_thread::sleep_for(std::chrono::milliseconds(ACCEPT_BACKOFF_MS));
            }
            continue;
        }
        if (!accepted) {
            close(client);
            continue;
        }
        if (!StartRelayThread(client, route)) {
            CloseSocket(client);
            std::lock_guard<std::mutex> lock(gate.mutex);
            gate.clients--;
        }
    }
    // Only the poller retires a published listener. A later Ensure starts blocked.
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener == listener) {
        gate.listener = -1;
        gate.port = 0;
        BlockLocked(gate);
        if (!invalid) {
            close(listener);
        }
    }
    return nullptr;
}

void BlockLocked(Gate &gate)
{
    gate.pausedProxyPort = -1;
    gate.resumeBy = 0;
    gate.route.epoch++;
    gate.route.upstreamPort = -1;
    gate.waitingForRoute = false;
    gate.loggedStages = 0;
    gate.routeChanged.notify_all();
    for (int fd : gate.sockets) {
        // Workers retain close ownership; shutdown immediately tears down
        // both legs, including CONNECT/WebSocket/SSE tunnels.
        shutdown(fd, SHUT_RDWR);
    }
    // A handshake already queued in listen() is also part of the old epoch.
    // The listener is nonblocking and its backlog is bounded.
    for (size_t i = 0; gate.listener >= 0 && i < 128; i++) {
        const int pending = accept(gate.listener, nullptr, nullptr);
        if (pending < 0) {
            break;
        }
        close(pending);
    }
}

void *PauseWatchdog(void *)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    while (true) {
        gate.routeChanged.wait(lock, [&] { return gate.pausedProxyPort > 0; });
        while (gate.pausedProxyPort > 0) {
            const int64_t remaining = gate.resumeBy - NowMs();
            if (remaining <= 0) {
                BlockLocked(gate);
                break;
            }
            gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining), [&] {
                return gate.pausedProxyPort <= 0;
            });
        }
    }
}
} // namespace

#ifndef MUSE_OHOS_NETWORK_BINDING
bool testing::ConfigureGateSocketForTest(int fd)
{
    return ConfigureSocket(fd);
}

bool testing::WaitReadableForTest(int fd, int timeoutMs)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    const Route route = gate.route;
    lock.unlock();
    return Wait(fd, POLLIN, route, NowMs() + timeoutMs);
}

void testing::SetDefaultNetworkForTest(int network)
{
    testDefaultNetwork = network;
}

bool testing::SendAllForTest(int fd, const char *bytes, size_t length)
{
    Gate &gate = State();
    Route route;
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        route = gate.route;
        if (!CurrentLocked(gate, route)) {
            return false;
        }
    }
    return SendAll(fd, bytes, length, route);
}
#endif

int EnsureWebEgressGate()
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener >= 0) {
        return gate.port;
    }
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0 || !ConfigureSocket(fd)) {
        if (fd >= 0) {
            close(fd);
        }
        return 0;
    }
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    socklen_t size = sizeof(address);
    if (bind(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0 ||
        listen(fd, 64) != 0 ||
        getsockname(fd, reinterpret_cast<sockaddr *>(&address), &size) != 0) {
        close(fd);
        return 0;
    }
    // The process-wide watchdog can survive an accept-thread creation failure.
    // Start the poller last, with detached state set atomically at creation.
    if (!gate.watchdogStarted) {
        gate.watchdogStarted = StartDetached(PauseWatchdog, nullptr);
    }
    if (!gate.watchdogStarted || !StartDetached(AcceptLoop, nullptr)) {
        close(fd);
        return 0;
    }
    gate.listener = fd;
    gate.port = ntohs(address.sin_port);
    return gate.port;
}

void BlockWebEgressGate(bool handoff)
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (handoff && (gate.route.upstreamPort > 0 || gate.pausedProxyPort > 0)) {
        if (gate.route.upstreamPort > 0) {
            gate.pausedProxyPort = gate.route.upstreamPort;
        }
        gate.resumeBy = NowMs() + HANDOFF_WAIT_MS;
        gate.route.upstreamPort = -1;
        gate.waitingForRoute = true;
        gate.routeChanged.notify_all();
        return;
    }
    BlockLocked(gate);
    gate.waitingForRoute = handoff;
}

bool OpenWebEgressGate(int upstreamPort, int directNetworkId)
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener < 0 || upstreamPort < 0 || upstreamPort > 65535 ||
        upstreamPort == gate.port || (upstreamPort == 0 && directNetworkId <= 0)) {
        BlockLocked(gate);
        return false;
    }
    if (gate.route.upstreamPort != upstreamPort ||
        (upstreamPort == 0 && gate.route.directNetworkId != directNetworkId)) {
        if (!gate.waitingForRoute || (gate.pausedProxyPort > 0 &&
            (gate.pausedProxyPort != upstreamPort || NowMs() >= gate.resumeBy))) {
            BlockLocked(gate);
        }
        gate.pausedProxyPort = -1;
        gate.route.upstreamPort = upstreamPort;
        gate.route.directNetworkId = upstreamPort == 0 ? directNetworkId : 0;
        gate.waitingForRoute = false;
        gate.routeChanged.notify_all();
    }
    return true;
}
} // namespace muse
