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
#include <cctype>
#include <cstdint>
#include <cstring>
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
// Relay workers are I/O-bound and use bounded local buffers. 256 KiB leaves
// headroom for resolver/libc frames while halving worst-case stack reservation
// at MAX_CLIENTS compared with the former 512 KiB worker stack.
constexpr size_t RELAY_THREAD_STACK_BYTES = 256 * 1024;
constexpr size_t RELAY_STACK_PAGE_BYTES = 4096;
constexpr int IO_SLICE_MS = 1000;
constexpr int CONNECT_TIMEOUT_MS = 10000;
#ifndef MUSE_WEB_EGRESS_HANDOFF_WAIT_MS
#define MUSE_WEB_EGRESS_HANDOFF_WAIT_MS 15000
#endif
constexpr int HANDOFF_WAIT_MS = MUSE_WEB_EGRESS_HANDOFF_WAIT_MS;
constexpr int SEND_TIMEOUT_MS = 30000;
constexpr int ACCEPT_BACKOFF_MS = 50;
constexpr size_t RELAY_DRAIN_CHUNKS = 16;
#ifndef MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS
// Keep quiet streams alive while bounding black-holed tunnel resources.
#define MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS 300000
#endif
constexpr int RELAY_IDLE_TIMEOUT_MS = MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS;
static_assert(RELAY_IDLE_TIMEOUT_MS > 0, "relay idle timeout must be positive");
constexpr int CLIENT_DRAIN_TIMEOUT_MS = 1000;

#ifndef MUSE_OHOS_NETWORK_BINDING
std::atomic<int> testDefaultNetwork{1};
std::atomic<bool> testAllowPrivateDestinations{false};
// Counts drain-loop poll() calls that would have received a negative timeout.
// poll(2) treats any negative timeout as an infinite block on Linux.
std::atomic<int> testDrainNegativePollTimeouts{0};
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
#ifdef MUSE_OHOS_NETWORK_BINDING
    int64_t directNetworkCheckedAt = 0;
    int directNetworkCheckedId = 0;
#endif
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

// A worker waits out the paused window, but the window itself is bounded:
// repeated handoffs must never slide `resumeBy` forward.
bool WaitForApproval(Gate &gate, std::unique_lock<std::mutex> &lock, const Route &route, int64_t deadline)
{
    while (gate.waitingForRoute && gate.route.epoch == route.epoch) {
        const int64_t until = gate.resumeBy > 0 ? std::min(deadline, gate.resumeBy) : deadline;
        const int64_t remaining = until - NowMs();
        if (remaining <= 0) {
            break;
        }
        gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining));
    }
    return NowMs() < deadline;
}

// No sends while approval is pending. Only an already proxied route can wait.
bool AwaitRoute(Gate &gate, std::unique_lock<std::mutex> &lock, const Route &route, int64_t deadline = INT64_MAX)
{
    if (route.upstreamPort > 0 && gate.pausedProxyPort == route.upstreamPort) {
        if (!WaitForApproval(gate, lock, route, deadline)) {
            return false;
        }
    }
    return NowMs() < deadline && CurrentLocked(gate, route) &&
        gate.route.upstreamPort == route.upstreamPort;
}

bool Current(const Route &route, int64_t deadline = INT64_MAX)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    return AwaitRoute(gate, lock, route, deadline);
}

enum class IoStage : unsigned {
    DNS, BIND, CONNECT, RECEIVED, HEADER, NETWORK_CHANGED, MULTI_DIAL_MS, SLOW_DNS_MS, CLIENT_LIMIT,
    CLIENT_CONFIG
};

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

void ConfigureDirectUpstreamSocket(int fd)
{
#ifdef SO_KEEPALIVE
    const int keepAlive = 1;
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, sizeof(keepAlive));
#endif
#ifdef TCP_KEEPIDLE
    const int keepIdle = 30;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &keepIdle, sizeof(keepIdle));
#endif
#ifdef TCP_KEEPINTVL
    const int keepInterval = 10;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &keepInterval, sizeof(keepInterval));
#endif
#ifdef TCP_KEEPCNT
    const int keepCount = 3;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &keepCount, sizeof(keepCount));
#endif
#ifdef TCP_USER_TIMEOUT
    const int userTimeout = 30000;
    setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &userTimeout, sizeof(userTimeout));
#endif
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

bool ShutdownWrite(int fd)
{
    while (shutdown(fd, SHUT_WR) != 0) {
        if (errno != EINTR) {
            return false;
        }
    }
    return true;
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
                return Current(route, deadline);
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
bool AllowOutbound(const Route &route, bool forceNetworkCheck = false)
{
    (void)forceNetworkCheck;
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        if (route.upstreamPort != 0) {
            if (route.upstreamPort <= 0) {
                return false;
            }
            return (CurrentLocked(gate, route) && gate.route.upstreamPort == route.upstreamPort) ||
                (gate.route.epoch == route.epoch && gate.waitingForRoute &&
                 gate.pausedProxyPort == route.upstreamPort);
        }
        if (!CurrentLocked(gate, route) || gate.route.upstreamPort != 0 ||
            gate.route.directNetworkId != route.directNetworkId) {
            return false;
        }
    }
#ifdef MUSE_OHOS_NETWORK_BINDING
    const int64_t now = NowMs();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        if (!forceNetworkCheck && gate.directNetworkCheckedAt > 0 &&
            now - gate.directNetworkCheckedAt < 50 &&
            gate.directNetworkCheckedId == route.directNetworkId) {
            return true;
        }
    }
    NetConn_NetHandle current{};
    const bool approved = OH_NetConn_GetDefaultNet(&current) == 0 &&
        current.netId > 0 && current.netId == route.directNetworkId;
#else
    // The test seam is atomic and intentionally sampled on every chunk so a
    // simulated network flip cannot be hidden behind the production throttle.
    const int network = testDefaultNetwork.load();
    const bool approved = network > 0 && network == route.directNetworkId;
#endif
    if (approved) {
#ifdef MUSE_OHOS_NETWORK_BINDING
        std::lock_guard<std::mutex> lock(gate.mutex);
        if (CurrentLocked(gate, route) && gate.route.upstreamPort == 0 &&
            gate.route.directNetworkId == route.directNetworkId) {
            gate.directNetworkCheckedAt = NowMs();
            gate.directNetworkCheckedId = route.directNetworkId;
        }
#endif
        return true;
    }
    TraceIo(route, IoStage::NETWORK_CHANGED, ENETDOWN);
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (CurrentLocked(gate, route) && gate.route.upstreamPort == 0 &&
        gate.route.directNetworkId == route.directNetworkId) {
        // A late check for an old route must never cut a newly verified one.
        BlockLocked(gate);
    }
    return false;
}

bool SendAll(int fd, const char *bytes, size_t length, const Route &route,
    bool outbound = true, int64_t operationDeadline = INT64_MAX, bool forceNetworkCheck = false)
{
    (void)outbound;
    const int64_t deadline = std::min(operationDeadline, NowMs() + SEND_TIMEOUT_MS);
    size_t sent = 0;
    bool forceCheck = forceNetworkCheck;
    while (sent < length) {
        if (!AllowOutbound(route, forceCheck)) {
            return false;
        }
        forceCheck = false;
        ssize_t count;
        {
            Gate &gate = State();
            std::unique_lock<std::mutex> lock(gate.mutex);
            if (!AwaitRoute(gate, lock, route, deadline)) {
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
            forceCheck = true;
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

int DialAddresses(const addrinfo *addresses, const Route &route, int64_t operationDeadline)
{
    const int64_t deadline = std::min(operationDeadline, NowMs() + CONNECT_TIMEOUT_MS);
    DialOrder order(addresses);
    PendingDials pending;
    int64_t launchAt = 0;
    while ((order.next || pending.count > 0) && Current(route, deadline) && NowMs() < deadline) {
        if (order.next && (pending.count == 0 || NowMs() >= launchAt)) {
            // Do not throw away a slow first attempt just to start a second.
            // If both stall, retire only the oldest after allowing a SYN retry.
            if (pending.count == 2) {
                TraceIo(route, IoStage::MULTI_DIAL_MS, DIAL_ROTATE_MS);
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
            if (route.upstreamPort == 0) {
                ConfigureDirectUpstreamSocket(fd);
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
            if (!AllowOutbound(route, true)) {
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
                return AllowOutbound(route, true) && Current(route, deadline) && NowMs() < deadline ?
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
                return AllowOutbound(route, true) && Current(route, deadline) && NowMs() < deadline ?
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

bool ForbiddenDestination(std::string host);

bool IsCoreForbiddenDirectDnsIpv4(uint32_t ip)
{
    const uint32_t a = ip >> 24;
    const uint32_t b = (ip >> 16) & 0xffU;
    // Block only local-attack/non-routable floor (0/8, loopback 127/8 protecting
    // localhost control/proxy ports, link-local/metadata 169.254/16, multicast 224/4).
    // Allow RFC1918, CGNAT, 198.18/15, 198.20/15, 240/4, etc. so custom router/VPN
    // fake-IP ranges work for all users without false-positive outages.
    return a == 0 || a == 127 || (a == 169 && b == 254) || (a >= 224 && a <= 239);
}

uint32_t ReadIpv4(const unsigned char *bytes)
{
    return (static_cast<uint32_t>(bytes[0]) << 24) |
        (static_cast<uint32_t>(bytes[1]) << 16) |
        (static_cast<uint32_t>(bytes[2]) << 8) | bytes[3];
}

bool IsForbiddenEmbeddedDirectDnsIpv4(uint32_t ip)
{
    return IsCoreForbiddenDirectDnsIpv4(ip);
}

bool IsAllowedDirectDnsSockaddr(const sockaddr *address, socklen_t length)
{
    if (address == nullptr) {
        return false;
    }
    if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) {
        const auto *v4 = reinterpret_cast<const sockaddr_in *>(address);
        return !IsCoreForbiddenDirectDnsIpv4(ntohl(v4->sin_addr.s_addr));
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6)) {
        const auto *v6 = reinterpret_cast<const sockaddr_in6 *>(address);
        const uint8_t *b = v6->sin6_addr.s6_addr;
        const bool allZero12 = std::all_of(b, b + 12, [](uint8_t x) { return x == 0; });
        const bool unspecifiedOrLoopback = allZero12 &&
            b[12] == 0 && b[13] == 0 && b[14] == 0 && (b[15] == 0 || b[15] == 1);
        const bool compat = allZero12;
        const bool mapped = std::all_of(b, b + 10, [](uint8_t x) { return x == 0; }) &&
            b[10] == 0xff && b[11] == 0xff;
        const bool nat64 = b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b;
        const bool sixToFour = b[0] == 0x20 && b[1] == 0x02;
        const bool teredo = b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00;
        if (mapped || compat || nat64) {
            const uint32_t ip = ReadIpv4(b + 12);
            return !IsForbiddenEmbeddedDirectDnsIpv4(ip);
        }
        if (sixToFour) {
            return !IsForbiddenEmbeddedDirectDnsIpv4(ReadIpv4(b + 2));
        }
        if (teredo) {
            const uint32_t server = ReadIpv4(b + 4);
            const uint32_t client = ~ReadIpv4(b + 12);
            return !IsForbiddenEmbeddedDirectDnsIpv4(server) &&
                !IsForbiddenEmbeddedDirectDnsIpv4(client);
        }
        const bool linkLocal = b[0] == 0xfe && (b[1] & 0xc0) == 0x80;
        const bool multicast = b[0] == 0xff;
        return !unspecifiedOrLoopback && !linkLocal && !multicast;
    }
    return false;
}

bool NonPublicSockaddr(const sockaddr *address, socklen_t length, bool allowCustomFakeIp = false)
{
#ifndef MUSE_OHOS_NETWORK_BINDING
    if (testAllowPrivateDestinations.load()) {
        return false;
    }
#endif
    if (allowCustomFakeIp) {
        return !IsAllowedDirectDnsSockaddr(address, length);
    }
    char text[INET6_ADDRSTRLEN]{};
    if (address == nullptr) {
        return true;
    }
    if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) {
        const auto *v4 = reinterpret_cast<const sockaddr_in *>(address);
        if (inet_ntop(AF_INET, &v4->sin_addr, text, sizeof(text)) == nullptr) return true;
    } else if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6)) {
        const auto *v6 = reinterpret_cast<const sockaddr_in6 *>(address);
        if (inet_ntop(AF_INET6, &v6->sin6_addr, text, sizeof(text)) == nullptr) return true;
    } else {
        return true;
    }
    return ForbiddenDestination(text);
}

int Connect(const std::string &host, int port, const Route &route, int64_t operationDeadline)
{
    if (!Current(route, operationDeadline) || !AllowOutbound(route, true)) {
        return -1;
    }
    // Stack-owned literals bypass both resolvers and still use the same
    // network binding, epoch barrier and socket configuration as DNS results.
    addrinfo literal{};
    literal.ai_socktype = SOCK_STREAM;
    sockaddr_in v4{};
    sockaddr_in6 v6{};
    const bool internalProxy = route.upstreamPort > 0 && host == "127.0.0.1" && port == route.upstreamPort;
    if (inet_pton(AF_INET, host.c_str(), &v4.sin_addr) == 1) {
        if (!internalProxy && ForbiddenDestination(host)) return -1;
        v4.sin_family = AF_INET;
        v4.sin_port = htons(port);
        literal.ai_family = AF_INET;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v4);
        literal.ai_addrlen = sizeof(v4);
        return DialAddresses(&literal, route, operationDeadline);
    }
    if (inet_pton(AF_INET6, host.c_str(), &v6.sin6_addr) == 1) {
        if (!internalProxy && ForbiddenDestination(host)) return -1;
        v6.sin6_family = AF_INET6;
        v6.sin6_port = htons(port);
        literal.ai_family = AF_INET6;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v6);
        literal.ai_addrlen = sizeof(v6);
        return DialAddresses(&literal, route, operationDeadline);
    }

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICSERV;
    addrinfo *addresses = nullptr;
    const std::string service = std::to_string(port);
    int resolved = -1;
    const int64_t dnsStarted = NowMs();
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
    const int64_t dnsElapsed = NowMs() - dnsStarted;
    if (dnsElapsed >= 250) {
        TraceIo(route, IoStage::SLOW_DNS_MS, static_cast<int>(std::min<int64_t>(dnsElapsed, INT_MAX)));
    }
    addrinfo *resolvedAddresses = addresses;
    auto freeResolved = [&]() {
#ifdef MUSE_OHOS_NETWORK_BINDING
        if (route.upstreamPort == 0) {
            OH_NetConn_FreeDnsResult(resolvedAddresses);
        } else {
            freeaddrinfo(resolvedAddresses);
        }
#else
        freeaddrinfo(resolvedAddresses);
#endif
    };
    int connected = -1;
    try {
        std::vector<addrinfo> filtered;
        size_t candidateCount = 0;
        for (addrinfo *candidate = resolvedAddresses; candidate != nullptr;
            candidate = candidate->ai_next) {
            ++candidateCount;
        }
        filtered.reserve(candidateCount);
        const bool allowCustomFakeIp = route.upstreamPort == 0;
        for (addrinfo *candidate = resolvedAddresses; candidate != nullptr; candidate = candidate->ai_next) {
            if (candidate->ai_addr == nullptr || NonPublicSockaddr(candidate->ai_addr, candidate->ai_addrlen, allowCustomFakeIp)) {
                continue;
            }
            filtered.push_back(*candidate);
        }
        for (size_t i = 0; i < filtered.size(); ++i) {
            filtered[i].ai_next = i + 1 < filtered.size() ? &filtered[i + 1] : nullptr;
        }
        addresses = filtered.empty() ? nullptr : &filtered[0];
        if (addresses == nullptr) {
            TraceIo(route, IoStage::DNS, EACCES);
        }
        connected = addresses != nullptr && Current(route, operationDeadline) && NowMs() < operationDeadline ?
            DialAddresses(addresses, route, operationDeadline) : -1;
    } catch (const std::bad_alloc &) {
        TraceIo(route, IoStage::DNS, ENOMEM);
        freeResolved();
        return -1;
    }
    freeResolved();
    return connected;
}

bool ReadHeader(int client, std::string &request, size_t &headerEnd, const Route &route,
    int64_t operationDeadline)
{
    char bytes[4096];
    while (request.size() < MAX_HEADER && Wait(client, POLLIN, route, operationDeadline)) {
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

std::string Lower(std::string text);

bool PrivateIpv4(const in_addr &address)
{
    const uint32_t value = ntohl(address.s_addr);
    const uint32_t a = value >> 24;
    const uint32_t b = (value >> 16) & 0xff;
    const uint32_t c = (value >> 8) & 0xff;
    return a == 0 || a == 10 || (a == 100 && b >= 64 && b <= 127) || a == 127 ||
        (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 0 && c == 0) || (a == 192 && b == 168) ||
        (a == 198 && (b == 18 || b == 19)) || a >= 224;
}

bool NumericIpv4Variant(const std::string &host)
{
    bool digit = false;
    for (unsigned char ch : host) {
        if (ch >= '0' && ch <= '9') { digit = true; continue; }
        if ((ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F') || ch == 'x' || ch == 'X' || ch == '.') continue;
        return false;
    }
    if (!digit) return false;
    size_t start = 0;
    while (start <= host.size()) {
        const size_t end = host.find('.', start);
        const std::string part = host.substr(start, end == std::string::npos ? end : end - start);
        if (part.empty()) return false;
        const bool hex = part.size() > 2 && part[0] == '0' && (part[1] == 'x' || part[1] == 'X');
        if (hex) {
            if (part.find_first_not_of("0123456789abcdefABCDEF", 2) != std::string::npos) return false;
        } else if (part.find_first_not_of("0123456789") != std::string::npos) {
            return false;
        }
        if (end == std::string::npos) break;
        start = end + 1;
    }
    return true;
}

bool ForbiddenDestination(std::string host)
{
    while (!host.empty() && host.back() == '.') host.pop_back();
    const std::string lower = Lower(host);
    if (lower == "localhost" || (lower.size() >= 10 && lower.compare(lower.size() - 10, 10, ".localhost") == 0)) return true;
    in_addr v4{};
    if (inet_pton(AF_INET, host.c_str(), &v4) == 1) return PrivateIpv4(v4);
    if (NumericIpv4Variant(host)) return true;
    if (host.find('%') != std::string::npos) return true;
    in6_addr v6{};
    if (inet_pton(AF_INET6, host.c_str(), &v6) != 1) return false;
    const unsigned char *bytes = v6.s6_addr;
    const bool zero = std::all_of(bytes, bytes + 16, [](unsigned char byte) { return byte == 0; });
    const bool compat = std::all_of(bytes, bytes + 12, [](unsigned char byte) { return byte == 0; });
    const bool translated = std::all_of(bytes, bytes + 10, [](unsigned char byte) { return byte == 0; }) &&
        bytes[10] == 0xff && bytes[11] == 0xff;
    const bool nat64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b;
    const bool sixToFour = bytes[0] == 0x20 && bytes[1] == 0x02;
    const bool teredo = bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00;
    const bool documentation = bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8;
    const bool discard = bytes[0] == 0x01 && bytes[1] == 0x00 &&
        std::all_of(bytes + 2, bytes + 8, [](unsigned char byte) { return byte == 0; });
    const auto embeddedPrivate = [&](uint32_t ip) {
        in_addr embedded{};
        embedded.s_addr = htonl(ip);
        return PrivateIpv4(embedded);
    };
    if (zero || (std::all_of(bytes, bytes + 15, [](unsigned char byte) { return byte == 0; }) && bytes[15] == 1) ||
        (bytes[0] & 0xfe) == 0xfc || (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) || bytes[0] == 0xff ||
        documentation || discard) return true;
    if (compat || translated || nat64) {
        return embeddedPrivate(ReadIpv4(bytes + 12));
    }
    if (sixToFour) {
        return embeddedPrivate(ReadIpv4(bytes + 2));
    }
    if (teredo) {
        return embeddedPrivate(ReadIpv4(bytes + 4)) || embeddedPrivate(~ReadIpv4(bytes + 12));
    }
    return false;
}

enum class AuthorityResult { OK, MALFORMED, FORBIDDEN };

AuthorityResult ParseAuthority(const std::string &authority, int defaultPort, std::string &host, int &port)
{
    if (authority.empty() || authority.size() > 1024) {
        return AuthorityResult::MALFORMED;
    }
    std::string portText;
    if (authority[0] == '[') {
        const size_t end = authority.find(']');
        if (end == std::string::npos) {
            return AuthorityResult::MALFORMED;
        }
        host = authority.substr(1, end - 1);
        if (end + 1 < authority.size()) {
            if (authority[end + 1] != ':') {
                return AuthorityResult::MALFORMED;
            }
            portText = authority.substr(end + 2);
            if (portText.empty()) {
                return AuthorityResult::MALFORMED;
            }
        }
    } else {
        const size_t colon = authority.find(':');
        host = authority.substr(0, colon);
        if (colon != std::string::npos) {
            portText = authority.substr(colon + 1);
            if (portText.empty()) {
                return AuthorityResult::MALFORMED;
            }
        }
    }
    if (host.empty() || host.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:") != std::string::npos ||
        (authority[0] != '[' && host.find(':') != std::string::npos)) {
        return AuthorityResult::MALFORMED;
    }
    port = defaultPort;
    if (!portText.empty()) {
        if (portText.size() > 5 || portText.find_first_not_of("0123456789") != std::string::npos) {
            return AuthorityResult::MALFORMED;
        }
        port = 0;
        for (char digit : portText) {
            port = port * 10 + (digit - '0');
        }
    }
    if (port <= 0 || port > 65535) return AuthorityResult::MALFORMED;
    return ForbiddenDestination(host) ? AuthorityResult::FORBIDDEN : AuthorityResult::OK;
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

bool ValidHeaderName(std::string_view name)
{
    if (name.empty()) {
        return false;
    }
    static constexpr char punctuation[] = "!#$%&'*+-.^_`|~";
    for (const unsigned char ch : name) {
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
              (ch >= '0' && ch <= '9') ||
              (ch != 0 && std::strchr(punctuation, ch) != nullptr))) {
            return false;
        }
    }
    return true;
}

bool ValidHeaderValue(std::string_view value)
{
    for (const unsigned char ch : value) {
        if ((ch < 0x20 && ch != '\t') || ch == 0x7f) {
            return false;
        }
    }
    return true;
}

bool ValidHeaderBlock(const std::string &request, size_t lineEnd, size_t headerEnd)
{
    bool sawHost = false;
    size_t start = lineEnd + 2;
    while (start < headerEnd - 2) {
        const size_t end = request.find("\r\n", start);
        if (end == std::string::npos) {
            return false;
        }
        const std::string_view line(request.data() + start, end - start);
        const size_t colon = line.find(':');
        if (colon == std::string_view::npos ||
            !ValidHeaderName(line.substr(0, colon)) ||
            !ValidHeaderValue(line.substr(colon + 1))) {
            return false;
        }
        if (Lower(std::string(line.substr(0, colon))) == "host") {
            if (sawHost) {
                return false;
            }
            sawHost = true;
        }
        start = end + 2;
    }
    return start == headerEnd - 2;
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
    int &port, bool &tunnel, std::string &forward, bool &forbidden)
{
    const size_t lineEnd = request.find("\r\n");
    const size_t space = request.find(' ');
    const size_t version = request.find(' ', space == std::string::npos ? 0 : space + 1);
    if (space == std::string::npos || version == std::string::npos || version >= lineEnd ||
        lineEnd == std::string::npos || space > 32 ||
        request.substr(version + 1, lineEnd - version - 1) != "HTTP/1.1" ||
        headerEnd > request.size() || headerEnd < lineEnd + 4 ||
        !ValidHeaderBlock(request, lineEnd, headerEnd)) {
        return false;
    }
    const std::string method = request.substr(0, space);
    const std::string target = request.substr(space + 1, version - space - 1);
    tunnel = method == "CONNECT";
    auto parse = [&](const std::string &authority, int defaultPort) {
        const AuthorityResult result = ParseAuthority(authority, defaultPort, host, port);
        forbidden = result == AuthorityResult::FORBIDDEN;
        return result == AuthorityResult::OK;
    };
    if (tunnel) {
        return parse(target, 443);
    }
    static const std::unordered_set<std::string> methods{
        "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"
    };
    if (methods.find(method) == methods.end()) {
        return false;
    }
    const std::string lowerTarget = Lower(target);
    const bool wsTarget = lowerTarget.compare(0, 5, "ws://") == 0;
    if (!wsTarget && lowerTarget.compare(0, 7, "http://") != 0) {
        return false;
    }
    const size_t authorityStart = wsTarget ? 5 : 7;
    const size_t pathStart = target.find_first_of("/?", authorityStart);
    const std::string authority = target.substr(authorityStart,
        pathStart == std::string::npos ? std::string::npos : pathStart - authorityStart);
    if (!parse(authority, 80)) {
        return false;
    }
    std::string resource = pathStart == std::string::npos ? "/" : target.substr(pathStart);
    if (!resource.empty() && resource[0] == '?') {
        resource = "/" + resource;
    }
    forward = method + " " + resource + " HTTP/1.1\r\n";
    bool connectionUpgrade = false;
    bool websocketUpgrade = false;
    bool sawHost = false;
    std::string hostHeader;
    size_t start = lineEnd + 2;
    while (start < headerEnd - 2) {
        const size_t end = request.find("\r\n", start);
        if (end == std::string::npos) {
            return false;
        }
        const std::string line = request.substr(start, end - start);
        const size_t colon = line.find(':');
        if (colon == std::string::npos || !ValidHeaderName(std::string_view(line).substr(0, colon)) ||
            !ValidHeaderValue(std::string_view(line).substr(colon + 1))) {
            return false;
        }
        const std::string name = Lower(line.substr(0, colon));
        if (name == "host") {
            if (sawHost) {
                return false;
            }
            sawHost = true;
            hostHeader = line.substr(colon + 1);
            while (!hostHeader.empty() && (hostHeader.front() == ' ' || hostHeader.front() == '\t')) hostHeader.erase(0, 1);
            while (!hostHeader.empty() && (hostHeader.back() == ' ' || hostHeader.back() == '\t')) hostHeader.pop_back();
            forward += line + "\r\n";
        } else if (name == "connection") {
            connectionUpgrade |= HasHeaderToken(Lower(line.substr(colon + 1)), "upgrade");
        } else if (name == "upgrade") {
            websocketUpgrade |= HasHeaderToken(Lower(line.substr(colon + 1)), "websocket");
        } else if (name != "proxy-connection" && name != "proxy-authorization") {
            forward += line + "\r\n";
        }
        start = end + 2;
    }
    if (connectionUpgrade && websocketUpgrade && method != "GET") {
        return false;
    }
    if (!sawHost || Lower(hostHeader) != Lower(authority)) {
        return false;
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
        const int timeout = remaining <= 0 ? 0 :
            static_cast<int>(remaining < INT_MAX ? remaining : INT_MAX);
        const int count = poll(pending, 2, timeout);
        if (count < 0) {
            if (errno == EINTR) {
                pending[0].revents = 0;
                pending[1].revents = 0;
                continue;
            }
            return;
        }
        if (count == 0) {
            return;
        }
        if (!AllowOutbound(route, true)) {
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
            for (size_t chunk = 0; chunk < RELAY_DRAIN_CHUNKS; chunk++) {
                const ssize_t bytes = recv(pending[i].fd, buffer, sizeof(buffer), 0);
                if (bytes < 0 && errno == EINTR) {
                    continue;
                }
                const bool wouldBlock = bytes < 0 && (errno == EAGAIN || errno == EWOULDBLOCK);
                if (wouldBlock) {
                    if ((events & POLLHUP) != 0) {
                        pending[i].fd = -1;
                        const int peer = sockets[1 - i];
                        Gate &gate = State();
                        std::unique_lock<std::mutex> lock(gate.mutex);
                        if (!AwaitRoute(gate, lock, route) || !ShutdownWrite(peer)) {
                            return;
                        }
                    }
                    break;
                }
                if (bytes == 0) {
                    pending[i].fd = -1;
                    const int peer = sockets[1 - i];
                    Gate &gate = State();
                    std::unique_lock<std::mutex> lock(gate.mutex);
                    if (!AwaitRoute(gate, lock, route) || !ShutdownWrite(peer)) {
                        return;
                    }
                    break;
                }
                const int peer = sockets[1 - i];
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
}

// Convert remaining time before a deadline into a bounded poll(2) timeout.
// A negative timeout means "block forever" on Linux, so an expired or stale
// deadline must clamp to zero instead of underflowing.
int PollTimeoutMs(int64_t remaining, int capMs)
{
    if (remaining <= 0) {
        return 0;
    }
    const int64_t bounded = std::min<int64_t>(remaining, capMs);
    return bounded > INT_MAX ? INT_MAX : static_cast<int>(bounded);
}

int DrainPoll(pollfd *pending, int timeout)
{
#ifndef MUSE_OHOS_NETWORK_BINDING
    if (timeout < 0) {
        testDrainNegativePollTimeouts.fetch_add(1);
    }
#endif
    return poll(pending, 1, timeout);
}

void DrainClientInput(int client)
{
    char buffer[16384];
    const int64_t deadline = NowMs() + CLIENT_DRAIN_TIMEOUT_MS;
    while (true) {
        // Sample the monotonic clock once per iteration: the deadline check and
        // the poll timeout must derive from the same sample so the timeout can
        // never go negative between two reads.
        const int64_t now = NowMs();
        if (now >= deadline) {
            return;
        }
        pollfd pending{client, POLLIN, 0};
        const int timeout = PollTimeoutMs(deadline - now, IO_SLICE_MS);
        const int count = DrainPoll(&pending, timeout);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            return;
        }
        if (count == 0 || (pending.revents & (POLLERR | POLLNVAL)) != 0) {
            return;
        }
        if ((pending.revents & (POLLIN | POLLHUP)) == 0) {
            return;
        }
        const ssize_t bytes = recv(client, buffer, sizeof(buffer), 0);
        if (bytes > 0) {
            continue;
        }
        if (bytes == 0 || errno != EINTR) {
            return;
        }
    }
}

void Serve(int client, Route route)
{
    int upstream = -1;
    int64_t operationDeadline = NowMs() + CONNECT_TIMEOUT_MS;
    // Only sockets accepted AFTER the synchronous cut may wait. No DNS,
    // connect, read or write occurs until the same epoch gets a route.
    if (route.upstreamPort < 0) {
        Gate &gate = State();
        std::unique_lock<std::mutex> lock(gate.mutex);
        const int64_t approvalDeadline = gate.resumeBy > 0 ? gate.resumeBy : operationDeadline;
        WaitForApproval(gate, lock, route, approvalDeadline);
        if (NowMs() < approvalDeadline && CurrentLocked(gate, route)) {
            route = gate.route;
            operationDeadline = NowMs() + CONNECT_TIMEOUT_MS;
        }
    }
    std::string request;
    size_t headerEnd = 0;
    if (route.upstreamPort >= 0 && ReadHeader(client, request, headerEnd, route, operationDeadline)) {
        std::string host;
        std::string forward;
        int port = 0;
        bool tunnel = false;
        bool forbidden = false;
        const bool validRequest = DirectRequest(request, headerEnd, host, port, tunnel, forward, forbidden);
        if (forbidden) {
            const std::string response = "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
            SendAll(client, response.data(), response.size(), route, false, operationDeadline, true);
        } else if (validRequest && route.upstreamPort > 0) {
            upstream = Connect("127.0.0.1", route.upstreamPort, route, operationDeadline);
            if (tunnel) {
                forward = request;
            }
        } else if (validRequest) {
            upstream = Connect(host, port, route, operationDeadline);
            if (upstream >= 0 && tunnel) {
                const std::string established = "HTTP/1.1 200 Connection Established\r\n\r\n";
                if (!SendAll(client, established.data(), established.size(), route,
                    false, operationDeadline, true)) {
                    CloseSocket(upstream);
                    upstream = -1;
                }
                forward = request.substr(headerEnd);
            }
        } else if (!validRequest) {
            TraceIo(route, IoStage::HEADER, EPROTO);
        }
        if (upstream >= 0 && SendAll(upstream, forward.data(), forward.size(), route,
            true, operationDeadline, true)) {
            Relay(client, upstream, route);
            ShutdownWrite(client);
            DrainClientInput(client);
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
        int client;
        bool reserved = false;
        int acceptError = 0;
        {
            std::lock_guard<std::mutex> lock(gate.mutex);
            client = accept(listener, nullptr, nullptr);
            if (client < 0) {
                acceptError = errno;
            } else if ((gate.route.upstreamPort >= 0 || gate.waitingForRoute) &&
                gate.clients < MAX_CLIENTS) {
                route = gate.route;
                gate.sockets.insert(client);
                gate.clients++;
                reserved = true;
            } else if (gate.clients >= MAX_CLIENTS) {
                route = gate.route;
                acceptError = EUSERS;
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
        if (!reserved) {
            close(client);
            if (acceptError == EUSERS) {
                TraceIo(route, IoStage::CLIENT_LIMIT, static_cast<int>(MAX_CLIENTS));
            }
            continue;
        }
        if (!ConfigureSocket(client)) {
            const int configureError = errno == 0 ? EIO : errno;
            {
                std::lock_guard<std::mutex> lock(gate.mutex);
                gate.sockets.erase(client);
                gate.clients--;
            }
            close(client);
            TraceIo(route, IoStage::CLIENT_CONFIG, configureError);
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
    gate.route.directNetworkId = 0;
#ifdef MUSE_OHOS_NETWORK_BINDING
    gate.directNetworkCheckedAt = 0;
    gate.directNetworkCheckedId = 0;
#endif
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
        gate.routeChanged.wait(lock, [&] { return gate.waitingForRoute && gate.resumeBy > 0; });
        while (gate.waitingForRoute && gate.resumeBy > 0) {
            const int64_t remaining = gate.resumeBy - NowMs();
            if (remaining <= 0) {
                BlockLocked(gate);
                break;
            }
            gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining), [&] {
                return !gate.waitingForRoute || gate.resumeBy <= 0;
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

void testing::ConfigureDirectUpstreamSocketForTest(int fd)
{
    ConfigureDirectUpstreamSocket(fd);
}

bool testing::WaitReadableForTest(int fd, int timeoutMs)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    const Route route = gate.route;
    lock.unlock();
    return Wait(fd, POLLIN, route, NowMs() + timeoutMs);
}

bool testing::DirectNetworkIdIsClearForTest()
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    return gate.route.directNetworkId == 0;
}

int testing::ConnectForTest(const char *host, int port, int timeoutMs)
{
    Gate &gate = State();
    Route route;
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        route = gate.route;
        if (!CurrentLocked(gate, route)) {
            return -1;
        }
    }
    return Connect(host, port, route, NowMs() + std::max(timeoutMs, 0));
}

void testing::SetDefaultNetworkForTest(int network)
{
    testDefaultNetwork = network;
}

void testing::SetAllowPrivateDestinationsForTest(bool allow)
{
    testAllowPrivateDestinations = allow;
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

int testing::PollTimeoutClampForTest(int remainingMs, int capMs)
{
    return PollTimeoutMs(remainingMs, capMs);
}

int testing::NegativePollTimeoutsForTest()
{
    return testDrainNegativePollTimeouts.load();
}

void testing::ResetNegativePollTimeoutsForTest()
{
    testDrainNegativePollTimeouts.store(0);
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
    const int64_t now = NowMs();
    if (handoff && gate.pausedProxyPort > 0) {
        // Re-entrant handoff during an existing paused proxy window. The
        // 15 s pause is a one-shot, fail-closed budget: never slide the
        // original deadline forward. Once it has elapsed, hard-block now so
        // repeated gate refreshes cannot extend the old-route window.
        if (gate.resumeBy <= 0 || now >= gate.resumeBy) {
            BlockLocked(gate);
            return;
        }
        gate.route.upstreamPort = -1;
        gate.waitingForRoute = true;
        gate.routeChanged.notify_all();
        return;
    }
    if (handoff && gate.route.upstreamPort > 0) {
        gate.pausedProxyPort = gate.route.upstreamPort;
        gate.resumeBy = now + HANDOFF_WAIT_MS;
        gate.route.upstreamPort = -1;
        gate.waitingForRoute = true;
        gate.routeChanged.notify_all();
        return;
    }
    if (handoff && gate.waitingForRoute && gate.pausedProxyPort <= 0) {
        // Keep the one-shot 15 s pause deadline self-enforcing on the direct
        // route wait path too: never slide resumeBy forward; once elapsed,
        // hard-block immediately so repeated calls cannot extend the wait.
        if (gate.resumeBy <= 0 || now >= gate.resumeBy) {
            BlockLocked(gate);
            return;
        }
        gate.routeChanged.notify_all();
        return;
    }
    BlockLocked(gate);
    gate.waitingForRoute = handoff;
    if (handoff) {
        gate.resumeBy = NowMs() + HANDOFF_WAIT_MS;
        gate.routeChanged.notify_all();
    }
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
        if (!gate.waitingForRoute || gate.resumeBy <= 0 || NowMs() >= gate.resumeBy ||
            (gate.pausedProxyPort > 0 && gate.pausedProxyPort != upstreamPort)) {
            BlockLocked(gate);
        }
        gate.pausedProxyPort = -1;
        gate.route.upstreamPort = upstreamPort;
        gate.route.directNetworkId = upstreamPort == 0 ? directNetworkId : 0;
#ifdef MUSE_OHOS_NETWORK_BINDING
        gate.directNetworkCheckedAt = 0;
        gate.directNetworkCheckedId = 0;
#endif
        gate.waitingForRoute = false;
        gate.resumeBy = 0;
        gate.routeChanged.notify_all();
    }
    return true;
}
} // namespace muse
