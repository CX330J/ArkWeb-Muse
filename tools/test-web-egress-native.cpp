// Loopback-only integration tests. No account, internet or proxy credentials.
#include "web_egress_gate.h"
#include "web_egress_gate_test.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <atomic>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <iostream>
#include <string>
#include <thread>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {
std::atomic<int> resolverCalls{0};
std::mutex plan1DnsMutex;
std::unordered_map<std::string, std::string> plan1DnsAnswers;
std::string plan1LastResolvedName;
std::string plan1LastResolvedAddress;
int plan1LastResolveCode = EAI_FAIL;
std::atomic<bool> plan1ConnectCapture{false};
std::atomic<int> plan1ConnectAttempts{0};
std::mutex plan1ConnectMutex;
std::string plan1LastConnectAddress;
int ResolveCandidates(const char *host, const char *service, const addrinfo *hints, addrinfo **addresses);
#ifndef MUSE_WEB_EGRESS_HANDOFF_WAIT_MS
#define MUSE_WEB_EGRESS_HANDOFF_WAIT_MS 15000
#endif
constexpr int HANDOFF_WAIT_MS = MUSE_WEB_EGRESS_HANDOFF_WAIT_MS;
constexpr int HANDOFF_PROBE_MS = std::max(1, std::min(100, HANDOFF_WAIT_MS / 4));
}

// Interpose only in this test executable. Never contact an external resolver.
extern "C" int getaddrinfo(const char *host, const char *service, const addrinfo *hints, addrinfo **out)
{
    ++resolverCalls;
    const std::string name(host);
    std::string plan1Address;
    {
        std::lock_guard<std::mutex> lock(plan1DnsMutex);
        const auto it = plan1DnsAnswers.find(name);
        if (it != plan1DnsAnswers.end()) {
            plan1Address = it->second;
        }
    }
    if (!plan1Address.empty()) {
        const auto resolve = reinterpret_cast<decltype(&getaddrinfo)>(dlsym(RTLD_NEXT, "getaddrinfo"));
        const int result = resolve ? resolve(plan1Address.c_str(), service, hints, out) : EAI_FAIL;
        {
            std::lock_guard<std::mutex> lock(plan1DnsMutex);
            plan1LastResolvedName = name;
            plan1LastResolvedAddress = plan1Address;
            plan1LastResolveCode = result;
        }
        return result;
    }
    if (name != "fixture.test" && name != "stale.test" && name != "move.test" &&
        name != "evil.test" && name != "evil-v4.test" && name != "evil-v6.test") {
        return ResolveCandidates(host, service, hints, out);
    }
    const auto resolve = reinterpret_cast<decltype(&getaddrinfo)>(dlsym(RTLD_NEXT, "getaddrinfo"));
    if (!resolve) {
        return EAI_FAIL;
    }
    const char *mapped = name == "evil-v6.test" ? "::1" :
        (name == "evil-v4.test" ? "10.0.0.1" : "127.0.0.1");
    const int result = resolve(mapped, service, hints, out);
    if (name == "move.test") {
        muse::testing::SetDefaultNetworkForTest(2);
    }
    if (name == "stale.test") {
        muse::BlockWebEgressGate();
    }
    return result;
}

// Plan-1 test addresses are documentation/private ranges that must never be
// contacted from the host. Record the exact destination at connect(2), then
// fail locally to prove policy accepted the DNS result up to the dial boundary.
extern "C" int connect(int fd, const sockaddr *address, socklen_t length)
{
    if (plan1ConnectCapture.load() && address != nullptr) {
        char text[INET6_ADDRSTRLEN]{};
        const void *binaryAddress = nullptr;
        if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) {
            binaryAddress = &reinterpret_cast<const sockaddr_in *>(address)->sin_addr;
        } else if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6)) {
            binaryAddress = &reinterpret_cast<const sockaddr_in6 *>(address)->sin6_addr;
        }
        const bool loopback = (address->sa_family == AF_INET &&
            (ntohl(reinterpret_cast<const sockaddr_in *>(address)->sin_addr.s_addr) >> 24) == 127) ||
            (address->sa_family == AF_INET6 && IN6_IS_ADDR_LOOPBACK(
                &reinterpret_cast<const sockaddr_in6 *>(address)->sin6_addr));
        if (!loopback && binaryAddress != nullptr && inet_ntop(address->sa_family, binaryAddress, text, sizeof(text)) != nullptr) {
            std::lock_guard<std::mutex> lock(plan1ConnectMutex);
            plan1LastConnectAddress = text;
            ++plan1ConnectAttempts;
            errno = ECONNREFUSED;
            return -1;
        }
    }
    const auto realConnect = reinterpret_cast<decltype(&connect)>(dlsym(RTLD_NEXT, "connect"));
    if (realConnect == nullptr) {
        errno = ENOSYS;
        return -1;
    }
    return realConnect(fd, address, length);
}

// Optional WSL fault injection: -DMUSE_TEST_LISTENER_FAULTS
// -Wl,--wrap=pthread_create,--wrap=poll,--wrap=accept. No hooks in the app.
#if defined(MUSE_WEB_EGRESS_TEST_FAULTS) && !defined(MUSE_TEST_LISTENER_FAULTS)
#define MUSE_TEST_LISTENER_FAULTS
#endif
#ifdef MUSE_TEST_LISTENER_FAULTS
namespace {
std::atomic<int> failStartAt{0};
std::atomic<int> threadStarts{0};
std::atomic<int> listenerFault{0};
std::atomic<int> resourceFaults{0};
std::atomic<bool> pauseNextListenerAccept{false};
std::atomic<bool> listenerAcceptPaused{false};
std::atomic<bool> resumeListenerAccept{false};
thread_local bool isListener = false;
thread_local bool interruptWait = false;
thread_local int retryTimeout = -1;
}

extern "C" int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
extern "C" int __wrap_pthread_create(pthread_t *id, const pthread_attr_t *attr,
    void *(*entry)(void *), void *arg)
{
    if (failStartAt > 0 && --failStartAt == 0) {
        return EAGAIN;
    }
    ++threadStarts;
    return __real_pthread_create(id, attr, entry, arg);
}

extern "C" int __real_poll(pollfd *, nfds_t, int);
extern "C" int __wrap_poll(pollfd *fds, nfds_t count, int timeout)
{
    if (interruptWait) {
        interruptWait = false;
        usleep(25000);
        retryTimeout = 0;
        errno = EINTR;
        return -1;
    }
    if (retryTimeout == 0) {
        retryTimeout = timeout;
    }
    const int result = __real_poll(fds, count, timeout);
    if (count == 1 && timeout == -1 && result > 0) {
        isListener = true;
        const int fault = listenerFault.exchange(0);
        if (fault == POLLNVAL) {
            close(fds[0].fd);
        }
        if (fault != 0) {
            fds[0].revents = static_cast<short>(fault);
        }
    }
    return result;
}

extern "C" int __real_accept(int, sockaddr *, socklen_t *);
extern "C" int __wrap_accept(int fd, sockaddr *addr, socklen_t *length)
{
    if (isListener && pauseNextListenerAccept.exchange(false)) {
        listenerAcceptPaused = true;
        while (!resumeListenerAccept.load()) {
            usleep(1000);
        }
    }
    if (isListener && resourceFaults > 0) {
        const int errors[] = {EMFILE, ENFILE, ENOBUFS};
        errno = errors[--resourceFaults];
        return -1;
    }
    return __real_accept(fd, addr, length);
}
#endif

namespace {
void Require(bool condition, const char *name)
{
    if (!condition) {
        std::cerr << "FAIL " << name << std::endl;
        std::exit(1);
    }
    std::cout << "PASS " << name << std::endl;
}

void SetTimeouts(int fd)
{
    timeval timeout{2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

int Dial(int port)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    SetTimeouts(fd);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

std::string Read(int fd)
{
    char buffer[4096];
    const ssize_t length = recv(fd, buffer, sizeof(buffer), 0);
    return length > 0 ? std::string(buffer, static_cast<size_t>(length)) : "";
}

bool Send(int fd, const std::string &text)
{
    return send(fd, text.data(), text.size(), MSG_NOSIGNAL) == static_cast<ssize_t>(text.size());
}

bool SendAll(int fd, const char *data, size_t length)
{
    size_t sent = 0;
    while (sent < length) {
        const ssize_t count = send(fd, data + sent, length - sent, MSG_NOSIGNAL);
        if (count > 0) {
            sent += static_cast<size_t>(count);
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

std::string GateResponse(int gate, const std::string &authority)
{
    const int client = Dial(gate);
    if (client < 0) return {};
    const std::string request = "GET http://" + authority + "/ HTTP/1.1\r\nHost: " + authority + "\r\nConnection: close\r\n\r\n";
    Send(client, request);
    const std::string response = Read(client);
    close(client);
    return response;
}

bool ReceiveExact(int fd, char *data, size_t length)
{
    size_t received = 0;
    while (received < length) {
        const ssize_t count = recv(fd, data + received, length - received, 0);
        if (count > 0) {
            received += static_cast<size_t>(count);
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

bool ReceiveMatches(int fd, const std::string &expected)
{
    std::string actual(expected.size(), '\0');
    return ReceiveExact(fd, actual.data(), actual.size()) && actual == expected;
}

bool AtEof(int fd)
{
    char byte;
    return recv(fd, &byte, 1, 0) == 0;
}

bool AtClosed(int fd)
{
    char byte;
    ssize_t count;
    do {
        count = recv(fd, &byte, 1, 0);
    } while (count < 0 && errno == EINTR);
    // Closing with unread request bytes can deliver RST instead of FIN.
    return count == 0 || (count < 0 && errno == ECONNRESET);
}

int Listen(int &port)
{
    const int listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t size = sizeof(addr);
    Require(bind(listener, reinterpret_cast<sockaddr *>(&addr), size) == 0 &&
        listen(listener, 32) == 0 &&
        getsockname(listener, reinterpret_cast<sockaddr *>(&addr), &size) == 0,
        "fixture listener");
    port = ntohs(addr.sin_port);
    return listener;
}

int AcceptPeer(int listener)
{
    pollfd pending{listener, POLLIN, 0};
    const int peer = poll(&pending, 1, 2000) > 0 ? accept(listener, nullptr, nullptr) : -1;
    Require(peer >= 0, "origin received a connection");
    SetTimeouts(peer);
    return peer;
}

struct FixtureServer {
    int port = 0;
    std::atomic<int> accepted{0};
    std::atomic<size_t> payloadBytes{0};
    std::atomic<bool> releaseReset{false};
    std::atomic<bool> resetIssued{false};
    mutable std::mutex requestMutex;
    std::string lastRequest;
    void ClearLastRequest()
    {
        std::lock_guard<std::mutex> lock(requestMutex);
        lastRequest.clear();
    }
    std::string LastRequest() const
    {
        std::lock_guard<std::mutex> lock(requestMutex);
        return lastRequest;
    }
    // Lives until test process exits, like the production gate owner.
    explicit FixtureServer(bool proxy, bool resetAfterHandshake = false)
    {
        const int listener = Listen(port);
        std::thread([this, listener, proxy, resetAfterHandshake]() {
            while (true) {
                const int client = accept(listener, nullptr, nullptr);
                if (client < 0) {
                    continue;
                }
                accepted++;
                std::thread([this, client, proxy, resetAfterHandshake]() {
                    if (proxy) {
                        std::string header;
                        while (header.find("\r\n\r\n") == std::string::npos) {
                            const std::string part = Read(client);
                            if (part.empty()) {
                                close(client);
                                return;
                            }
                            header += part;
                        }
                        {
                            std::lock_guard<std::mutex> lock(requestMutex);
                            lastRequest = header;
                        }
                        if (!Send(client, "HTTP/1.1 200 Connection Established\r\n\r\n")) {
                            close(client);
                            return;
                        }
                        if (resetAfterHandshake) {
                            const int receiveBuffer = 4096;
                            setsockopt(client, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                                sizeof(receiveBuffer));
                            while (!releaseReset.load()) {
                                usleep(1000);
                            }
                            linger reset{1, 0};
                            resetIssued = setsockopt(client, SOL_SOCKET, SO_LINGER, &reset,
                                sizeof(reset)) == 0;
                            close(client);
                            return;
                        }
                    }
                    while (true) {
                        const std::string part = Read(client);
                        payloadBytes += part.size();
                        if (part.empty() || !Send(client, part)) {
                            break;
                        }
                    }
                    close(client);
                }).detach();
            }
        }).detach();
    }
};

void TestProxyHeaders(int gate, FixtureServer &proxy)
{
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(proxy.port, 0), "open proxy for rewritten HTTP forwarding");
    proxy.ClearLastRequest();
    const int client = Dial(gate);
    const std::string request =
        "GET http://example.com:80/stream?q=1 HTTP/1.1\r\n"
        "Host: example.com:80\r\n"
        "Proxy-Connection: keep-alive\r\n"
        "Proxy-Authorization: test-only\r\n"
        "Connection: keep-alive\r\n\r\n";
    Require(client >= 0 && Send(client, request), "submit plain HTTP request through proxy");
    Require(Read(client).find("HTTP/1.1 200 Connection Established") == 0,
        "proxy responds to the rewritten plain HTTP request");
    close(client);
    std::string forwarded;
    for (int attempt = 0; attempt < 100 && forwarded.empty(); attempt++) {
        forwarded = proxy.LastRequest();
        if (forwarded.empty()) {
            usleep(5000);
        }
    }
    Require(forwarded.find("GET /stream?q=1 HTTP/1.1\r\n") == 0 &&
        forwarded.find("Host: example.com:80\r\n") != std::string::npos &&
        forwarded.find("Connection: close\r\n") != std::string::npos &&
        forwarded.find("http://example.com:80") == std::string::npos &&
        forwarded.find("Proxy-Connection:") == std::string::npos &&
        forwarded.find("Proxy-Authorization:") == std::string::npos,
        "proxy rewrites plain HTTP and strips raw proxy headers");
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct route after proxy header test");
}

int Tunnel(int gate, const std::string &authority)
{
    const int client = Dial(gate);
    if (client < 0) {
        return -1;
    }
    const std::string request = "CONNECT " + authority + " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n";
    if (!Send(client, request) || Read(client).find("200 Connection Established") == std::string::npos) {
        close(client);
        return -1;
    }
    return client;
}

int plan1Failures = 0;

void RequirePlan1(bool condition, const std::string &name)
{
    if (!condition) {
        ++plan1Failures;
        std::cerr << "FAIL " << name << std::endl;
    } else {
        std::cout << "PASS " << name << std::endl;
    }
}

std::string NormalizedAddress(int family, const std::string &address)
{
    unsigned char binary[sizeof(in6_addr)]{};
    char text[INET6_ADDRSTRLEN]{};
    const int parsed = inet_pton(family, address.c_str(), binary);
    return parsed == 1 && inet_ntop(family, binary, text, sizeof(text)) != nullptr ? text : std::string();
}

void TestPlan1DirectDns(int gate, int port)
{
    const std::vector<std::pair<std::string, std::string>> allowed = {
        {"198.18.0.8", "198.18.0.8"}, {"198.20.0.1", "198.20.0.1"},
        {"100.64.0.1", "100.64.0.1"}, {"10.0.0.1", "10.0.0.1"},
        {"172.16.0.1", "172.16.0.1"}, {"192.168.1.1", "192.168.1.1"},
        {"240.0.0.1", "240.0.0.1"},
        {"fc00::1", "fc00::1"},
        {"::ffff:198.18.0.8", "::ffff:198.18.0.8"}
    };
    const std::vector<std::string> blocked = {
        "0.0.0.0", "127.0.0.1", "127.0.0.2", "169.254.169.254",
        "224.0.0.1", "::", "::1", "fe80::1", "ff02::1",
        "::ffff:127.0.0.1", "::ffff:169.254.169.254", "::ffff:0.0.0.1"
    };
    {
        std::lock_guard<std::mutex> lock(plan1DnsMutex);
        plan1DnsAnswers.clear();
        for (size_t i = 0; i < allowed.size(); ++i) {
            plan1DnsAnswers.emplace("plan1-allow-" + std::to_string(i) + ".test", allowed[i].second);
        }
        for (size_t i = 0; i < blocked.size(); ++i) {
            plan1DnsAnswers.emplace("plan1-block-" + std::to_string(i) + ".test", blocked[i]);
        }
    }

    plan1ConnectAttempts = 0;
    {
        std::lock_guard<std::mutex> lock(plan1ConnectMutex);
        plan1LastConnectAddress.clear();
    }
    plan1ConnectCapture = true;
    for (size_t i = 0; i < allowed.size(); ++i) {
        const int before = plan1ConnectAttempts.load();
        const int family = allowed[i].second.find(':') == std::string::npos ? AF_INET : AF_INET6;
        const std::string expected = NormalizedAddress(family, allowed[i].second);
        RequirePlan1(Tunnel(gate, "plan1-allow-" + std::to_string(i) + ".test:" + std::to_string(port)) < 0 &&
            plan1ConnectAttempts == before + 1,
            "direct DNS allow reaches the controlled connect boundary for " + allowed[i].second);
        std::lock_guard<std::mutex> lock(plan1ConnectMutex);
        RequirePlan1(plan1LastConnectAddress == expected,
            "direct DNS allow preserves the resolved destination " + allowed[i].second);
        std::lock_guard<std::mutex> dnsLock(plan1DnsMutex);
        RequirePlan1(plan1LastResolvedName == "plan1-allow-" + std::to_string(i) + ".test" &&
            plan1LastResolvedAddress == allowed[i].second && plan1LastResolveCode == 0,
            "direct DNS allow fixture resolves to " + allowed[i].second);
    }
    for (size_t i = 0; i < blocked.size(); ++i) {
        const int before = plan1ConnectAttempts.load();
        const int resolvedBefore = resolverCalls.load();
        const int client = Tunnel(gate, "plan1-block-" + std::to_string(i) + ".test:" + std::to_string(port));
        if (client >= 0) close(client);
        RequirePlan1(client < 0 && plan1ConnectAttempts == before && resolverCalls == resolvedBefore + 1,
            "direct DNS floor blocks before connect " + blocked[i]);
        std::lock_guard<std::mutex> lock(plan1DnsMutex);
        RequirePlan1(plan1LastResolvedName == "plan1-block-" + std::to_string(i) + ".test" &&
            plan1LastResolvedAddress == blocked[i] && plan1LastResolveCode == 0,
            "direct DNS floor fixture resolves to " + blocked[i]);
    }
    plan1ConnectCapture = false;
    Require(plan1Failures == 0, "Plan-1 direct DNS matrix passes without external dialing");
}

void TestAddresses(int gate)
{
    const int before = resolverCalls;
    for (int family : {AF_INET, AF_INET6}) {
        const int listener = socket(family, SOCK_STREAM, 0);
        sockaddr_in v4{};
        v4.sin_family = AF_INET;
        v4.sin_addr.s_addr = htonl(INADDR_LOOPBACK + 1);
        sockaddr_in6 v6{};
        v6.sin6_family = AF_INET6;
        v6.sin6_addr = in6addr_loopback;
        const bool ipv6 = family == AF_INET6;
        sockaddr *address = ipv6 ? reinterpret_cast<sockaddr *>(&v6) : reinterpret_cast<sockaddr *>(&v4);
        socklen_t length = ipv6 ? sizeof(v6) : sizeof(v4);
        Require(listener >= 0 && bind(listener, address, length) == 0 && listen(listener, 1) == 0 &&
            getsockname(listener, address, &length) == 0, "numeric loopback fixture");
        const int port = ntohs(ipv6 ? v6.sin6_port : v4.sin_port);
        const int client = Tunnel(gate, (ipv6 ? "[::1]:" : "127.0.0.2:") + std::to_string(port));
        pollfd pending{listener, POLLIN, 0};
        Require(client < 0 && poll(&pending, 1, 100) == 0 && resolverCalls == before,
            ipv6 ? "IPv6 loopback destination is rejected before dialing" : "IPv4 loopback destination is rejected before dialing");
        close(listener);
    }

    int port;
    const int listener = Listen(port);
    const int client = Tunnel(gate, "fixture.test:" + std::to_string(port));
    const int origin = AcceptPeer(listener);
    Require(client >= 0 && resolverCalls == before + 1, "hostname uses the resolver");
    close(client);
    close(origin);
    pollfd pending{listener, POLLIN, 0};
    Require(Tunnel(gate, "stale.test:" + std::to_string(port)) < 0 && resolverCalls == before + 2 &&
        poll(&pending, 1, 100) == 0, "route change during DNS prevents a stale dial");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after stale DNS");
    muse::testing::SetDefaultNetworkForTest(0);
    Require(Tunnel(gate, "fixture.test:" + std::to_string(port)) < 0 && resolverCalls == before + 2,
        "unknown default blocked before DNS");
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for resolver race");
    Require(Tunnel(gate, "move.test:" + std::to_string(port)) < 0 && resolverCalls == before + 3 &&
        poll(&pending, 1, 100) == 0, "changed default during DNS prevents connect");
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after resolver race");
    close(listener);
}

// An unaccepted, full loopback listen queue leaves new SYNs pending, with
// no external DNS or traffic. Bind a second address without listening to
// distinguish an immediate refusal from a stalled first address.
int LocalSocket(const char *address, int port)
{
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (fd < 0 || inet_pton(AF_INET, address, &addr.sin_addr) != 1 ||
        bind(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        if (fd >= 0) { close(fd); }
        return -1;
    }
    return fd;
}

int CountDescriptors()
{
    DIR *directory = opendir("/proc/self/fd");
    if (!directory) { return -1; }
    int count = 0;
    while (readdir(directory)) { ++count; }
    closedir(directory);
    return count;
}

bool WaitForDescriptors(int baseline)
{
    for (int i = 0; i < 200; ++i) {
        if (CountDescriptors() == baseline) { return true; }
        usleep(5000);
    }
    return false;
}

std::atomic<int> dialLookups{0};

int ResolveCandidates(const char *host, const char *service, const addrinfo *hints, addrinfo **addresses)
{
    const auto resolve = reinterpret_cast<decltype(&getaddrinfo)>(dlsym(RTLD_NEXT, "getaddrinfo"));
    if (!resolve) { return EAI_FAIL; }
    const std::string name(host);
    const char *slow = "127.0.0.2";
    const char *closed = "127.0.0.3";
    const char *fast = "127.0.0.1";
    std::vector<const char *> order;
    if (name == "single.invalid") { order = {fast}; }
    else if (name == "race.invalid") { order = {slow, fast}; }
    else if (name == "rotate.invalid") { order = {slow, slow, fast}; }
    else if (name == "dual.invalid") { order = {slow, slow, "::1"}; }
    else if (name == "refused.invalid") { order = {closed, fast}; }
    else if (name == "fail.invalid") { order = {closed, closed}; }
    else if (name == "stall.invalid") { order = {slow, slow}; }
    else if (name == "first.invalid") { order = {fast, fast}; }
    else { return EAI_NONAME; }
    addrinfo local = *hints;
    local.ai_family = AF_UNSPEC;
    local.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
    *addresses = nullptr;
    addrinfo **tail = addresses;
    for (const char *address : order) {
        const int code = resolve(address, service, &local, tail);
        if (code != 0) {
            if (*addresses) { freeaddrinfo(*addresses); }
            *addresses = nullptr;
            return code;
        }
        while (*tail) { tail = &(*tail)->ai_next; }
    }
    ++dialLookups;
    return 0;
}

void CheckDialRace(int gate, FixtureServer &echo)
{
    // Existing fixtures may still be finishing their last half-close.
    muse::BlockWebEgressGate();
    usleep(80000);
    const int baseline = CountDescriptors();
    Require(baseline > 0 && muse::OpenWebEgressGate(0, 1), "DIAL clean descriptor baseline and approved route");
    const int slow = LocalSocket("127.0.0.2", echo.port);
    const int refused = LocalSocket("127.0.0.3", echo.port);
    Require(slow >= 0 && refused >= 0 && listen(slow, 0) == 0, "DIAL loopback-only secondary addresses");
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(echo.port);
    inet_pton(AF_INET, "127.0.0.2", &addr.sin_addr);
    std::vector<int> fillers;
    bool stalled = false;
    for (int i = 0; i < 5 && !stalled; ++i) {
        const int fd = socket(AF_INET, SOCK_STREAM, 0);
        fillers.push_back(fd);
        if (fd < 0 || !muse::testing::ConfigureGateSocketForTest(fd)) { break; }
        if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0) { continue; }
        if (errno != EINPROGRESS) { break; }
        pollfd pending{fd, POLLOUT, 0};
        stalled = poll(&pending, 1, 100) == 0;
    }
    Require(stalled, "DIAL first loopback address reproducibly stalls instead of refusing");
    const auto deadlineStart = std::chrono::steady_clock::now();
    Require(muse::testing::ConnectForTest("127.0.0.2", echo.port, 75) < 0 &&
        std::chrono::steady_clock::now() - deadlineStart < std::chrono::milliseconds(500),
        "operation deadline bounds a stalled first address");
    const int acceptedBeforeExpiredWinner = echo.accepted.load();
    Require(muse::testing::ConnectForTest("127.0.0.1", echo.port, 0) < 0 &&
        echo.accepted == acceptedBeforeExpiredWinner,
        "expired operation deadline rejects an immediately reachable winner");
    const std::string suffix = ":" + std::to_string(echo.port);
    const auto millis = []() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    };
    for (const char *name : {"single.invalid", "first.invalid", "refused.invalid"}) {
        const int before = echo.accepted.load();
        const auto start = millis();
        const int client = Tunnel(gate, name + suffix);
        Require(client >= 0 && Send(client, "one") && Read(client) == "one" &&
            echo.accepted == before + 1 && millis() - start < 1000, "DIAL one winner after success or refusal");
        close(client);
    }
    const int before = echo.accepted.load();
    const size_t payloadBefore = echo.payloadBytes.load();
    int clients[3]{};
    const auto start = millis();
    const std::string request = "CONNECT race.invalid" + suffix + " HTTP/1.1\r\n\r\npayload";
    for (int &client : clients) {
        client = Dial(gate);
        Require(client >= 0 && Send(client, request), "DIAL simultaneous cold CONNECT with buffered payload");
    }
    const std::string expected = "HTTP/1.1 200 Connection Established\r\n\r\npayload";
    for (int client : clients) {
        std::string reply(expected.size(), '\0');
        Require(ReceiveExact(client, reply.data(), reply.size()) && reply == expected,
            "DIAL stalled first address cannot starve the reachable second address");
        close(client);
    }
    const auto elapsed = millis() - start;
    std::cout << "DIAL three parallel CONNECTs completed in " << elapsed << " ms\n";
    Require(elapsed >= 180 && elapsed < 1800 && echo.accepted == before + 3 &&
        echo.payloadBytes == payloadBefore + 21, "DIAL staggered fallback sends each buffered payload exactly once");

    const int rotated = Tunnel(gate, "rotate.invalid" + suffix);
    Require(rotated >= 0 && Send(rotated, "third") && Read(rotated) == "third",
        "DIAL two stalled candidates do not starve a third");
    close(rotated);
    const int v6 = socket(AF_INET6, SOCK_STREAM, 0);
    sockaddr_in6 loop6{};
    loop6.sin6_family = AF_INET6;
    loop6.sin6_addr = in6addr_loopback;
    loop6.sin6_port = htons(echo.port);
    Require(v6 >= 0 && bind(v6, reinterpret_cast<sockaddr *>(&loop6), sizeof(loop6)) == 0 &&
        listen(v6, 2) == 0, "DIAL IPv6 alternate on the same service port");
    const auto dualStart = millis();
    const int dual = Tunnel(gate, "dual.invalid" + suffix);
    const int dualPeer = AcceptPeer(v6);
    Require(dual >= 0 && millis() - dualStart < 1200 && Send(dual, "dual") && ReceiveMatches(dualPeer, "dual"),
        "DIAL IPv6 is tried before a second stalled IPv4 address");
    close(dualPeer);
    close(dual);
    close(v6);

    int resetPort;
    const int cut = Listen(resetPort);
    const int once = Tunnel(gate, "first.invalid:" + std::to_string(resetPort));
    const int oncePeer = AcceptPeer(cut);
    Require(once >= 0 && Send(once, "sent once") && ReceiveMatches(oncePeer, "sent once"),
        "DIAL selected tunnel accepted application bytes");
    linger reset{1, 0};
    Require(setsockopt(oncePeer, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) == 0,
        "DIAL prepare upstream reset after CONNECT 200");
    close(oncePeer);
    pollfd replay{cut, POLLIN, 0};
    Require(AtEof(once) && poll(&replay, 1, 350) == 0,
        "DIAL no reconnection or replay after the selected peer resets");
    close(once);
    close(cut);

    const int successful = echo.accepted.load();
    Require(Tunnel(gate, "fail.invalid" + suffix) < 0 && echo.accepted == successful,
        "DIAL all addresses refused without any alternate route");
    for (bool changeNetwork : {false, true}) {
        const int lookups = dialLookups.load();
        const int client = Dial(gate);
        Require(client >= 0 && Send(client, request), "DIAL start protected cancellation");
        for (int i = 0; i < 200 && dialLookups == lookups; ++i) { usleep(1000); }
        Require(dialLookups > lookups, "DIAL cancellation follows resolution");
        usleep(40000);
        if (changeNetwork) {
            muse::testing::SetDefaultNetworkForTest(2);
        } else {
            muse::BlockWebEgressGate();
            Require(muse::OpenWebEgressGate(0, 1), "DIAL immediate same-network reopen creates a new epoch");
        }
        pollfd recheck{client, POLLIN, 0};
        Require(poll(&recheck, 1, 1400) > 0 && Read(client).empty() && echo.accepted == successful,
            changeNetwork ? "DIAL changed default rejects all backup dials" :
            "DIAL revoked epoch never launches the next dial or sends CONNECT 200");
        close(client);
        muse::testing::SetDefaultNetworkForTest(1);
        Require(muse::OpenWebEgressGate(0, 1), "DIAL restore approved route after cancellation");
    }
    const int blocked = Dial(gate);
    Require(blocked >= 0 && Send(blocked, "CONNECT stall.invalid" + suffix + " HTTP/1.1\r\n\r\n"),
        "DIAL stage two pending connects");
    usleep(380000);
    muse::BlockWebEgressGate();
    Require(Read(blocked).empty() && echo.accepted == successful, "DIAL cancellation closes both pending sockets");
    close(blocked);
    for (int fd : fillers) { close(fd); }
    close(refused);
    close(slow);
    Require(WaitForDescriptors(baseline), "DIAL no descriptor leak after success, failure, cancellation and network change");
    Require(muse::OpenWebEgressGate(0, 1), "DIAL restore approved route after the race fixtures");
}

void TestWaitDeadline()
{
    int pair[2];
    Require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "deadline test sockets");
#ifdef MUSE_TEST_LISTENER_FAULTS
    interruptWait = true;
#endif
    const auto began = std::chrono::steady_clock::now();
    const bool ready = muse::testing::WaitReadableForTest(pair[0], 100);
    const auto elapsed = std::chrono::steady_clock::now() - began;
    Require(!ready && elapsed >= std::chrono::milliseconds(90) && elapsed < std::chrono::milliseconds(500),
        "Wait limits poll to the remaining sub-second deadline");
#ifdef MUSE_TEST_LISTENER_FAULTS
    Require(!interruptWait && retryTimeout > 0 && retryTimeout <= 80, "EINTR recomputes the remaining deadline");
#endif
    Require(Send(pair[1], "x") && !muse::testing::WaitReadableForTest(pair[0], 0) &&
        muse::testing::WaitReadableForTest(pair[0], 100), "expired deadline and readable descriptor");
    close(pair[0]);
    close(pair[1]);
    Require(muse::testing::PollTimeoutClampForTest(-25, 1000) == 0 &&
        muse::testing::PollTimeoutClampForTest(0, 1000) == 0 &&
        muse::testing::PollTimeoutClampForTest(250, 1000) == 250 &&
        muse::testing::PollTimeoutClampForTest(2500, 1000) == 1000,
        "deadline-derived poll timeouts clamp to a non-negative bounded slice");
}

#ifdef MUSE_TEST_LISTENER_FAULTS
void TestAcceptAcrossImmediateReopen(int gate, const std::string &authority)
{
    pauseNextListenerAccept = true;
    const int pending = Dial(gate);
    Require(pending >= 0, "stage listener request before route publication");
    for (int i = 0; i < 2000 && !listenerAcceptPaused.load(); i++) {
        usleep(1000);
    }
    Require(listenerAcceptPaused.load(), "pause listener accept at the route barrier");

    std::atomic<bool> routePublished{false};
    std::thread publisher([&] {
        muse::BlockWebEgressGate();
        routePublished = muse::OpenWebEgressGate(0, 1);
    });
    for (int i = 0; i < 100 && !routePublished.load(); i++) {
        usleep(1000);
    }

    int reopened = -1;
    const bool publicationWonAccept = routePublished.load();
    if (publicationWonAccept) {
        reopened = Dial(gate);
        Require(reopened >= 0 && Send(reopened,
            "CONNECT " + authority + " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n"),
            "dial immediately after reopen while listener accept is paused");
    }

    resumeListenerAccept = true;
    publisher.join();
    Require(routePublished.load(), "route publisher completes after listener acceptance");
    close(pending);
    if (!publicationWonAccept) {
        reopened = Dial(gate);
        Require(reopened >= 0 && Send(reopened,
            "CONNECT " + authority + " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n"),
            "dial immediately after route publication");
    }
    Require(reopened >= 0 && Read(reopened).find("200 Connection Established") != std::string::npos &&
        Send(reopened, "accept-after-open") && Read(reopened) == "accept-after-open",
        "listener accepts a post-open tunnel on the published route");
    close(reopened);
}
#endif

void TestHalfClose(int gate)
{
    int port;
    const int listener = Listen(port);
    const std::string authority = "fixture.test:" + std::to_string(port);
    const std::string request(65539, 'q');
    const std::string response(131079, 'r');
    int client = Tunnel(gate, authority);
    int origin = AcceptPeer(listener);
    Require(SendAll(client, request.data(), request.size()) && shutdown(client, SHUT_WR) == 0 &&
        ReceiveMatches(origin, request) && AtEof(origin), "client FIN follows all queued request bytes");
    // A server may only start its reply after it has consumed the entire request.
    Require(SendAll(origin, response.data(), response.size()) && shutdown(origin, SHUT_WR) == 0 &&
        ReceiveMatches(client, response) && AtEof(client), "client FIN preserves the complete delayed reply");
    close(client);
    close(origin);

    client = Tunnel(gate, authority);
    origin = AcceptPeer(listener);
    Require(Send(origin, "ready") && shutdown(origin, SHUT_WR) == 0 &&
        ReceiveMatches(client, "ready") && AtEof(client), "upstream FIN reaches client");
    Require(SendAll(client, request.data(), request.size()) && shutdown(client, SHUT_WR) == 0 &&
        ReceiveMatches(origin, request) && AtEof(origin), "upstream FIN preserves the reverse stream");
    close(client);
    close(origin);

    client = Tunnel(gate, authority);
    origin = AcceptPeer(listener);
    Require(shutdown(client, SHUT_WR) == 0 && AtEof(origin), "stage a half-closed stream");
    muse::BlockWebEgressGate();
    Send(origin, "blocked");
    Require(AtEof(client), "barrier terminates a half-closed stream without forwarding more bytes");
    close(client);
    close(origin);
    close(listener);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after half-close barrier");
}

void TestDirectHeaders(int gate)
{
    int port;
    const int listener = Listen(port);
    const std::string authority = "fixture.test:" + std::to_string(port);
    const std::string host = "Host: " + authority + "\r\n";
    const std::string proxyHeaders = "Proxy-Connection: keep-alive\r\nProxy-Authorization: test-only\r\n";
    const std::string wsHeaders = "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: chat\r\n";
    const std::string upgrade = "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
    for (const char *scheme : {"http://", "ws://", "WS://"}) {
        const int client = Dial(gate);
        Require(Send(client, std::string("GET ") + scheme + authority + "/stream?x=1 HTTP/1.1\r\n" +
            host + proxyHeaders + "Connection: keep-alive\r\ncOnNeCtIoN: keep-alive,\tuPgRaDe \r\n"
            "UPGRADE: WebSocket\r\nUpgrade: websocket\r\n" + wsHeaders + "\r\n"),
            "submit direct WebSocket handshake");
        const int origin = AcceptPeer(listener);
        Require(ReceiveMatches(origin, "GET /stream?x=1 HTTP/1.1\r\n" + host + wsHeaders + upgrade),
            "direct mode preserves a single WebSocket upgrade without proxy headers");
        const std::string reply = "HTTP/1.1 101 Switching Protocols\r\n" + upgrade;
        Require(Send(origin, reply) && ReceiveMatches(client, reply) &&
            Send(client, "client-data") && ReceiveMatches(origin, "client-data") &&
            Send(origin, "server-data") && ReceiveMatches(client, "server-data"),
            "101 switches to a bidirectional stream");
        close(client);
        close(origin);
    }
    for (const char *headers : {"Connection: keep-alive\r\n",
        "Connection: no-upgrade\r\nUpgrade: websocket\r\n",
        "Connection: Upgrade\r\nUpgrade: websocket-other\r\n"}) {
        const int client = Dial(gate);
        Require(Send(client, "GET http://" + authority + "?q HTTP/1.1\r\n" + host + proxyHeaders +
            headers + "Content-Length: 4\r\n\r\nbody"), "submit ordinary direct HTTP");
        const int origin = AcceptPeer(listener);
        Require(ReceiveMatches(origin, "GET /?q HTTP/1.1\r\n" + host +
            "Content-Length: 4\r\nConnection: close\r\n\r\nbody"),
            "ordinary HTTP keeps body, forces close and rejects partial upgrade tokens");
        close(client);
        close(origin);
    }
    const int invalid = Dial(gate);
    pollfd pending{listener, POLLIN, 0};
    Require(Send(invalid, "GET ws://" + authority + "/ HTTP/1.1\r\n" + host + "\r\n") &&
        AtEof(invalid) && poll(&pending, 1, 0) == 0, "ws target without upgrade never dials the origin");
    close(invalid);
    for (const std::string &badHeader : {
        std::string("Bad Header: value\r\n"),
        std::string("Bad\0Name: value\r\n", sizeof("Bad\0Name: value\r\n") - 1),
        std::string("X-Test: bad\x01value\r\n", sizeof("X-Test: bad\x01value\r\n") - 1),
        std::string("Host: duplicate\r\n")}) {
        const int rejected = Dial(gate);
        const std::string request = "GET http://" + authority +
            "/ HTTP/1.1\r\n" + host + badHeader + "\r\n";
        Require(Send(rejected, request) && AtEof(rejected) && poll(&pending, 1, 0) == 0,
            "malformed header name, CTL value or duplicate Host is rejected before dialing");
        close(rejected);
    }
    close(listener);
}

void TestNoPortHandoffDeadline(int gate, const std::string &authority)
{
    muse::BlockWebEgressGate(true);
    const int waiting = Dial(gate);
    const std::string handshake = "CONNECT " + authority + " HTTP/1.1\r\n\r\n";
    Require(waiting >= 0 && Send(waiting, handshake), "no-port handoff accepts a waiting client");
    pollfd pending{waiting, POLLIN, 0};
    const int quietMs = std::max(1, std::min(100, HANDOFF_WAIT_MS / 4));
    Require(poll(&pending, 1, quietMs) == 0, "no-port handoff holds requests before approval");
    const int expiryMs = HANDOFF_WAIT_MS + std::max(500, HANDOFF_WAIT_MS / 2);
    Require(poll(&pending, 1, expiryMs) > 0 && AtClosed(waiting),
        "no-port handoff closes waiting requests at its bounded deadline");
    Require(muse::OpenWebEgressGate(0, 1) && AtClosed(waiting),
        "a new approved route opens without reviving expired waiting clients");
    close(waiting);
}

// A proxy handoff pause that outlives HANDOFF_WAIT_MS must expire through the
// watchdog (fail-closed), keep the old CONNECT dead across the reopen and
// admit only a fresh CONNECT on the replacement route. The drain loop must
// never hand poll(2) a negative timeout while these tunnels tear down.
void TestWatchdogExpiryReopen(int gate, FixtureServer &proxy, const std::string &authority)
{
    muse::testing::ResetNegativePollTimeoutsForTest();
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(proxy.port, 0), "watchdog expiry fixture opens verified proxy");
    const int proxyBefore = proxy.accepted.load();
    muse::BlockWebEgressGate(true);
    const int waiting = Dial(gate);
    const std::string handshake = "CONNECT " + authority + " HTTP/1.1\r\n\r\n";
    Require(waiting >= 0 && Send(waiting, handshake), "watchdog expiry fixture queues a CONNECT during pause");
    pollfd pending{waiting, POLLIN, 0};
    const int quietMs = std::max(1, std::min(100, HANDOFF_WAIT_MS / 4));
    Require(poll(&pending, 1, quietMs) == 0, "watchdog expiry fixture holds the CONNECT before deadline");
    const int expiryMs = HANDOFF_WAIT_MS + std::max(500, HANDOFF_WAIT_MS / 10);
    Require(poll(&pending, 1, expiryMs) > 0 && AtClosed(waiting),
        "watchdog expiry closes the old CONNECT without dialing an origin");
    Require(proxy.accepted.load() == proxyBefore, "expired handoff never reaches the proxy");
    Require(muse::OpenWebEgressGate(proxy.port, 0), "reopen after watchdog expiry publishes a new route");
    Require(AtClosed(waiting), "old CONNECT stays closed after post-watchdog reopen");
    const int fresh = Tunnel(gate, authority);
    Require(fresh >= 0 && proxy.accepted.load() == proxyBefore + 1,
        "new CONNECT succeeds on the replacement route after watchdog expiry");
    if (fresh >= 0) {
        close(fresh);
    }
    close(waiting);
    Require(muse::testing::NegativePollTimeoutsForTest() == 0,
        "drain poll never receives a negative timeout across watchdog expiry and reopen");
}

// A repeated handoff during an existing paused proxy window must never slide
// the original 15 s hard-stop forward. Re-arming it would extend the paused
// old-route window indefinitely.
void TestHandoffReArmNeverExtendsDeadline(int gate, FixtureServer &proxy, const std::string &authority)
{
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(proxy.port, 0), "re-arm fixture opens a verified proxy");
    const int proxyBefore = proxy.accepted.load();
    muse::BlockWebEgressGate(true);
    const int waiting = Dial(gate);
    const std::string handshake = "CONNECT " + authority + " HTTP/1.1\r\n\r\n";
    Require(waiting >= 0 && Send(waiting, handshake), "re-arm fixture queues a CONNECT during pause");
    pollfd pending{waiting, POLLIN, 0};
    const int quietMs = std::max(1, std::min(100, HANDOFF_WAIT_MS / 4));
    Require(poll(&pending, 1, quietMs) == 0, "re-arm fixture holds the CONNECT before deadline");
    // Cross roughly half of the ORIGINAL window, then repeat the handoff.
    usleep(static_cast<useconds_t>(HANDOFF_WAIT_MS / 2) * 1000);
    muse::BlockWebEgressGate(true);
    Require(poll(&pending, 1, HANDOFF_PROBE_MS) == 0,
        "repeated handoff still holds the tunnel before the original deadline");
    // Only the REMAINING half (plus margin) may elapse. If the repeat had slid
    // the deadline forward, the tunnel would still be open here.
    const int remainingMs = HANDOFF_WAIT_MS / 2 + std::max(500, HANDOFF_WAIT_MS / 10);
    Require(poll(&pending, 1, remainingMs) > 0 && AtClosed(waiting),
        "repeated handoff never extends the original 15 s hard-stop");
    Require(proxy.accepted.load() == proxyBefore, "bounded re-arm never reaches the proxy");
    Require(muse::OpenWebEgressGate(proxy.port, 0), "reopen after bounded re-arm publishes a new route");
    close(waiting);
}

#ifdef MUSE_TEST_LISTENER_FAULTS
void TestListenerFaults()
{
    failStartAt = 1;
    Require(muse::EnsureWebEgressGate() == 0 && threadStarts == 0, "watchdog failure starts no poller");
    failStartAt = 2;
    Require(muse::EnsureWebEgressGate() == 0 && threadStarts == 1, "poller startup failure leaves only watchdog");
    int gate = muse::EnsureWebEgressGate();
    Require(gate > 0 && threadStarts == 2, "retry reuses watchdog and starts one poller");
    int port;
    const int listener = Listen(port);
    const std::string authority = "fixture.test:" + std::to_string(port);
    for (int fault : {POLLERR, POLLNVAL}) {
        Require(muse::OpenWebEgressGate(0, 1), "open direct for injected listener fault");
        resourceFaults = 3;
        const auto start = std::chrono::steady_clock::now();
        const int client = Tunnel(gate, authority);
        Require(client >= 0 && resourceFaults == 0 &&
            std::chrono::steady_clock::now() - start >= std::chrono::milliseconds(120),
            "EMFILE, ENFILE and ENOBUFS back off before accepting the queued request");
        const int origin = AcceptPeer(listener);
        listenerFault = fault;
        const int trigger = Dial(gate);
        Require(AtEof(client) && AtEof(origin) && listenerFault == 0,
            "fatal listener poll event terminates active streams");
        if (trigger >= 0) {
            close(trigger);
        }
        close(client);
        close(origin);
        gate = muse::EnsureWebEgressGate();
        Require(gate > 0 && Tunnel(gate, authority) < 0, "replacement listener starts blocked");
    }
    close(listener);
}
#endif
}

int main()
{
#ifdef MUSE_TEST_LISTENER_FAULTS
    TestListenerFaults();
#endif
    const int optionProbe = socket(AF_INET, SOCK_STREAM, 0);
    Require(optionProbe >= 0 && muse::testing::ConfigureGateSocketForTest(optionProbe),
        "shared gate socket configuration succeeds");
    int noDelay = 0;
    socklen_t noDelaySize = sizeof(noDelay);
    const int statusFlags = fcntl(optionProbe, F_GETFL, 0);
    const int descriptorFlags = fcntl(optionProbe, F_GETFD, 0);
    Require(getsockopt(optionProbe, IPPROTO_TCP, TCP_NODELAY, &noDelay, &noDelaySize) == 0 &&
        noDelay == 1 && (statusFlags & O_NONBLOCK) != 0 &&
        (descriptorFlags & FD_CLOEXEC) != 0,
        "gate sockets enable TCP_NODELAY and nonblocking close-on-exec");
#ifdef SO_KEEPALIVE
    int keepAlive = -1;
    socklen_t keepAliveSize = sizeof(keepAlive);
    Require(getsockopt(optionProbe, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, &keepAliveSize) == 0 &&
        keepAlive == 0, "proxy/listener socket configuration does not enable direct keepalive");
#endif
    close(optionProbe);

    const int directOptionProbe = socket(AF_INET, SOCK_STREAM, 0);
    Require(directOptionProbe >= 0 && muse::testing::ConfigureGateSocketForTest(directOptionProbe),
        "direct upstream socket base configuration succeeds");
    muse::testing::ConfigureDirectUpstreamSocketForTest(directOptionProbe);
#ifdef SO_KEEPALIVE
    keepAlive = 0;
    keepAliveSize = sizeof(keepAlive);
    Require(getsockopt(directOptionProbe, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, &keepAliveSize) == 0 &&
        keepAlive == 1, "direct upstream enables TCP keepalive");
#endif
#ifdef TCP_KEEPIDLE
    int keepIdle = 0;
    socklen_t keepIdleSize = sizeof(keepIdle);
    Require(getsockopt(directOptionProbe, IPPROTO_TCP, TCP_KEEPIDLE, &keepIdle, &keepIdleSize) == 0 &&
        keepIdle == 30, "direct upstream keepalive idle is bounded to 30 seconds");
#endif
#ifdef TCP_KEEPINTVL
    int keepInterval = 0;
    socklen_t keepIntervalSize = sizeof(keepInterval);
    Require(getsockopt(directOptionProbe, IPPROTO_TCP, TCP_KEEPINTVL, &keepInterval,
        &keepIntervalSize) == 0 && keepInterval == 10,
        "direct upstream keepalive interval is bounded to 10 seconds");
#endif
#ifdef TCP_KEEPCNT
    int keepCount = 0;
    socklen_t keepCountSize = sizeof(keepCount);
    Require(getsockopt(directOptionProbe, IPPROTO_TCP, TCP_KEEPCNT, &keepCount, &keepCountSize) == 0 &&
        keepCount == 3, "direct upstream keepalive probe count is bounded to three");
#endif
#ifdef TCP_USER_TIMEOUT
    int userTimeout = 0;
    socklen_t userTimeoutSize = sizeof(userTimeout);
    Require(getsockopt(directOptionProbe, IPPROTO_TCP, TCP_USER_TIMEOUT, &userTimeout,
        &userTimeoutSize) == 0 && userTimeout == 30000,
        "direct upstream TCP user timeout is bounded to 30 seconds");
#endif
    close(directOptionProbe);

    FixtureServer *echo = new FixtureServer(false);
    FixtureServer *proxy = new FixtureServer(true);
    muse::testing::SetAllowPrivateDestinationsForTest(true);
    const int gate = muse::EnsureWebEgressGate();
    Require(gate > 0, "gate starts on loopback");
    const std::string authority = "fixture.test:" + std::to_string(echo->port);
    Require(Tunnel(gate, authority) < 0 && echo->accepted == 0, "starts blocked");
    Require(!muse::OpenWebEgressGate(0, 0), "unknown direct network fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "open intentional direct");
    for (const std::string host : {"localhost", "LOCALHOST.", "a.localhost", "127.0.0.1", "127.1",
        "0x7f.0.0.1", "0177.0.0.1", "2130706433", "10.0.0.1", "10.1.2.3", "100.64.0.1", "172.31.1.1",
        "0.1.2.3", "100.127.255.254", "169.254.169.254",
        "169.254.1.1", "192.0.0.1", "192.168.1.1",
        "198.18.0.1", "198.19.255.254", "224.0.0.1", "240.0.0.1",
        "[::]", "[::1]", "[fc00::1]", "[fe80::1]", "[ff02::1]", "[::ffff:127.0.0.1]",
        "[::ffff:7f00:1]", "[0:0:0:0:0:ffff:c0a8:0101]"}) {
        const std::string response = GateResponse(gate, host);
        Require(response.find("HTTP/1.1 403 Forbidden") == 0, "private literal destination receives 403");
    }
    Require(GateResponse(gate, "example.com").find("HTTP/1.1 403 Forbidden") != 0,
        "public DNS destination is not rejected by the private-address filter");
    Require(GateResponse(gate, "8.8.8.8").find("HTTP/1.1 403 Forbidden") != 0,
        "public IPv4 destination is not rejected by the private-address filter");
    Require(GateResponse(gate, "192.0.1.1").find("HTTP/1.1 403 Forbidden") != 0,
        "192.0.0.0/24 rule does not expand into neighboring public addresses");
    Require(GateResponse(gate, "[2001:4860:4860::8888]").find("HTTP/1.1 403 Forbidden") != 0,
        "public IPv6 destination is not rejected by the private-address filter");
    Require(GateResponse(gate, "[fe80::1%25eth0]").empty(), "IPv6 zone identifiers fail closed");
    muse::testing::SetAllowPrivateDestinationsForTest(false);
    plan1ConnectCapture = true;
    for (const std::string host : {"evil.test", "evil-v4.test", "evil-v6.test"}) {
        const std::string response = GateResponse(gate, host + ":" + std::to_string(echo->port));
        Require(response.empty() || response.find("HTTP/1.1 403 Forbidden") == 0,
            "resolved private destination fails closed");
    }
    plan1ConnectCapture = false;
    TestPlan1DirectDns(gate, echo->port);
    muse::testing::SetAllowPrivateDestinationsForTest(true);
    Require(muse::OpenWebEgressGate(proxy->port, 0), "open verified proxy for destination validation");
    const int proxyAcceptedBefore = proxy->accepted.load();
    Require(GateResponse(gate, "127.0.0.1").find("HTTP/1.1 403 Forbidden") == 0 &&
        proxy->accepted.load() == proxyAcceptedBefore,
        "forbidden destination receives 403 before forwarding to mihomo");
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct route after proxy destination validation");
    TestProxyHeaders(gate, *proxy);
#ifdef MUSE_TEST_LISTENER_FAULTS
    TestAcceptAcrossImmediateReopen(gate, authority);
#endif
    for (int cycle = 0; cycle < 24; cycle++) {
        muse::BlockWebEgressGate();
        Require(muse::OpenWebEgressGate(0, 1), "immediate reopen publishes the next route");
        const int reopened = Tunnel(gate, authority);
        const std::string payload = "post-open-" + std::to_string(cycle);
        Require(reopened >= 0 && Send(reopened, payload) && Read(reopened) == payload,
            "immediate post-open tunnel survives repeated route publication");
        close(reopened);
    }
    muse::BlockWebEgressGate();
    Require(muse::testing::DirectNetworkIdIsClearForTest(),
        "blocking clears the stale direct-network identity");
    Require(muse::OpenWebEgressGate(0, 1), "reopen direct after reset assertion");
    // Simulate an OS route change before delivery of any ArkTS callback.
    const int direct = Tunnel(gate, authority);
    Require(direct >= 0 && Send(direct, "before") && Read(direct) == "before",
        "direct fixture established on the prior network");
    const int acceptedBefore = echo->accepted.load();
    const size_t bytesBefore = echo->payloadBytes.load();
    muse::testing::SetDefaultNetworkForTest(2);
    Send(direct, "forbidden");
    Require(Read(direct).empty(), "changed default closes an existing direct uplink");
    close(direct);
    Require(echo->payloadBytes.load() == bytesBefore, "no outbound payload reaches the stale upstream");
    Require(Tunnel(gate, authority) < 0 && echo->accepted.load() == acceptedBefore,
        "stale direct epoch cannot dial a literal");
    Require(muse::OpenWebEgressGate(0, 1), "inject delayed approval for the obsolete direct route");
    Require(Tunnel(gate, authority) < 0 && echo->accepted.load() == acceptedBefore,
        "delayed ArkTS approval cannot bypass the native network check");
    muse::testing::SetDefaultNetworkForTest(0);
    Require(muse::OpenWebEgressGate(0, 1) && Tunnel(gate, authority) < 0 &&
        echo->accepted.load() == acceptedBefore, "unknown default rejects direct dials");
    Require(muse::testing::DirectNetworkIdIsClearForTest(),
        "network mismatch block clears direct-network identity");
    Require(muse::OpenWebEgressGate(proxy->port, 0), "verified proxy remains local during native network checks");
    const int verifiedProxy = Tunnel(gate, authority);
    Require(verifiedProxy >= 0 && Send(verifiedProxy, "proxy") && Read(verifiedProxy) == "proxy" &&
        echo->accepted.load() == acceptedBefore, "native network rejection cannot fall back from proxy to direct");
    close(verifiedProxy);
    muse::testing::SetDefaultNetworkForTest(1);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after native network checks");
    int pushPort;
    const int pushListener = Listen(pushPort);
    const int inbound = Tunnel(gate, "fixture.test:" + std::to_string(pushPort));
    const int pushPeer = AcceptPeer(pushListener);
    Require(inbound >= 0, "direct inbound fixture establishes");
    muse::testing::SetDefaultNetworkForTest(2);
    Require(Send(pushPeer, "inbound-forbidden"), "stage stale direct inbound bytes");
    pollfd inboundReady{inbound, POLLIN, 0};
    char inboundByte = 0;
    Require(poll(&inboundReady, 1, 1000) > 0 &&
        recv(inbound, &inboundByte, sizeof(inboundByte), 0) == 0,
        "default-network change blocks direct inbound relay before delivery");
    Require(muse::testing::DirectNetworkIdIsClearForTest(),
        "inbound network mismatch blocks and clears direct-network identity");
    close(inbound);
    close(pushPeer);
    close(pushListener);
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after inbound mismatch");
    TestAddresses(gate);
    CheckDialRace(gate, *echo);
    TestWaitDeadline();
    TestHalfClose(gate);
    TestDirectHeaders(gate);
    TestNoPortHandoffDeadline(gate, authority);
    TestWatchdogExpiryReopen(gate, *proxy, authority);
    TestHandoffReArmNeverExtendsDeadline(gate, *proxy, authority);
    int constrained[2] = {-1, -1};
    Require(socketpair(AF_UNIX, SOCK_STREAM, 0, constrained) == 0,
        "create constrained send-loop test sockets");
    const int smallSendBuffer = 4096;
    const int senderFlags = fcntl(constrained[0], F_GETFL, 0);
    Require(setsockopt(constrained[0], SOL_SOCKET, SO_SNDBUF, &smallSendBuffer,
        sizeof(smallSendBuffer)) == 0 && senderFlags >= 0 &&
        fcntl(constrained[0], F_SETFL, senderFlags | O_NONBLOCK) == 0,
        "constrain nonblocking sender buffer");
    std::string pressuredPayload(2 * 1024 * 1024, 'p');
    std::string pressuredReceived(pressuredPayload.size(), '\0');
    std::thread pressuredReader([&] {
        size_t received = 0;
        while (received < pressuredReceived.size()) {
            const size_t chunk = std::min<size_t>(16384, pressuredReceived.size() - received);
            if (!ReceiveExact(constrained[1], pressuredReceived.data() + received, chunk)) {
                return;
            }
            received += chunk;
            usleep(500);
        }
    });
    const bool pressuredSent = muse::testing::SendAllForTest(constrained[0],
        pressuredPayload.data(), pressuredPayload.size());
    pressuredReader.join();
    close(constrained[0]);
    close(constrained[1]);
    Require(pressuredSent && pressuredReceived == pressuredPayload,
        "production send loop completes a large write through constrained socket backpressure");
    int client = Tunnel(gate, authority);
    Require(client >= 0 && Send(client, "direct") && Read(client) == "direct", "direct CONNECT relay");
    close(client);
    client = Tunnel(gate, authority);
    std::string payload(4 * 1024 * 1024, 'x');
    std::string received(payload.size(), '\0');
    std::atomic<bool> payloadSent{false};
    std::thread sender([&] {
        payloadSent = SendAll(client, payload.data(), payload.size());
    });
    const bool payloadReceived = ReceiveExact(client, received.data(), received.size());
    if (!payloadReceived) {
        shutdown(client, SHUT_RDWR);
    }
    sender.join();
    Require(payloadReceived && payloadSent.load() && received == payload,
        "large stream survives partial socket writes without truncation");
    close(client);
    client = Tunnel(gate, authority);
    Require(client >= 0, "reopen direct tunnel for handoff verification");
    muse::BlockWebEgressGate(true);
    Require(Read(client).empty(), "handoff cuts the previously established stream");
    close(client);
    const int waiting = Dial(gate);
    const std::string handshake = "CONNECT " + authority + " HTTP/1.1\r\n\r\n";
    const int oldOriginCount = echo->accepted;
    Require(waiting >= 0 && Send(waiting, handshake), "new request admitted locally");
    pollfd held{waiting, POLLIN, 0};
    Require(poll(&held, 1, HANDOFF_PROBE_MS) == 0 && echo->accepted == oldOriginCount,
        "pending handoff neither fails the browser request nor dials an origin");
    const int oldProxyCount = proxy->accepted;
    const int beforeProxyDns = resolverCalls;
    Require(muse::OpenWebEgressGate(proxy->port, 0), "release held request on verified proxy");
    Require(Read(waiting).find("200 Connection Established") != std::string::npos &&
        proxy->accepted == oldProxyCount + 1 && echo->accepted == oldOriginCount,
        "held CONNECT uses only the replacement route");
    Require(resolverCalls == beforeProxyDns, "127.0.0.1 proxy upstream bypasses DNS");
    muse::BlockWebEgressGate(true);
    Require(Send(waiting, "hold"), "queue data on a protected tunnel");
    Require(poll(&held, 1, HANDOFF_PROBE_MS) == 0, "no forwarding while revalidation is pending");
    muse::BlockWebEgressGate(true);
    Require(poll(&held, 1, HANDOFF_PROBE_MS) == 0,
        "second handoff keeps the protected tunnel paused");
    Require(muse::OpenWebEgressGate(proxy->port, 0) && Read(waiting) == "hold" &&
        proxy->accepted == oldProxyCount + 1, "same approved proxy resumes original tunnel after two pauses");
    const std::string wsFrame = "GET /stream HTTP/1.1\r\nUpgrade: websocket\r\n\r\n";
    muse::BlockWebEgressGate(true);
    Require(Send(waiting, wsFrame), "queue SSE/WebSocket stream data during leaf switch");
    Require(poll(&held, 1, HANDOFF_PROBE_MS) == 0,
        "leaf switch pauses new ingress without closing active SSE/WebSocket stream");
    Require(muse::OpenWebEgressGate(proxy->port, 0) && Read(waiting) == wsFrame &&
        proxy->accepted == oldProxyCount + 1,
        "leaf switch resumes the same established proxied stream without reconnecting");
    muse::BlockWebEgressGate(true);
    Require(muse::OpenWebEgressGate(0, 1) && Read(waiting).empty(), "a direct route cannot inherit a proxy stream");
    close(waiting);
    muse::BlockWebEgressGate(true);
    const int canceled = Dial(gate);
    Require(canceled >= 0 && Send(canceled, handshake), "stage request during second handoff");
    muse::BlockWebEgressGate();
    Require(Read(canceled).empty(), "terminal failure cancels held requests");
    close(canceled);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after failed handoff");
    client = Tunnel(gate, authority);
    Require(muse::OpenWebEgressGate(0, 1) && Send(client, "stable") && Read(client) == "stable",
        "same-route publications preserve stream");
    muse::BlockWebEgressGate();
    Require(Read(client).empty(), "barrier shuts down active client");
    close(client);
    const int before = echo->accepted;
    Require(Tunnel(gate, authority) < 0 && echo->accepted == before, "blocked route never dials origin");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for stale handshake");
    client = Dial(gate);
    Require(client >= 0 && Send(client, "CON"), "partial request admitted");
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(proxy->port, 1), "open new verified upstream");
    Send(client, "NECT " + authority + " HTTP/1.1\r\n\r\n");
    Require(Read(client).empty(), "old partial request cannot cross route epoch");
    close(client);
    client = Tunnel(gate, "must-not-resolve.invalid:443");
    Require(client >= 0 && Send(client, "upstream") && Read(client) == "upstream",
        "proxy mode forwards CONNECT without origin DNS");
    muse::BlockWebEgressGate();
    Require(Read(client).empty(), "barrier shuts down proxy tunnel");
    close(client);
    Require(!muse::OpenWebEgressGate(gate, 1) && Tunnel(gate, authority) < 0,
        "self-routing fails closed");
    Require(!muse::OpenWebEgressGate(-1, 1) && !muse::OpenWebEgressGate(65536, 1),
        "invalid upstream fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct");
    Require(Tunnel(gate, "127.0.0.1:bad") < 0 && Tunnel(gate, "user@127.0.0.1:443") < 0,
        "malformed authority rejected");

    FixtureServer *resetProxy = new FixtureServer(true, true);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(resetProxy->port, 0), "open reset-test proxy");
    const int resetClient = Tunnel(gate, "reset-target.invalid:443");
    Require(resetClient >= 0, "reset-test proxy establishes a tunnel before closing");
    std::string resetPayload(8 * 1024 * 1024, 'r');
    std::thread resetSender([&] { SendAll(resetClient, resetPayload.data(), resetPayload.size()); });
    usleep(100000);
    resetProxy->releaseReset = true;
    resetSender.join();
    pollfd resetPoll{resetClient, POLLIN, 0};
    const int resetResult = poll(&resetPoll, 1, 5000);
    char resetByte = 0;
    const ssize_t resetRead = resetResult > 0 ? recv(resetClient, &resetByte, sizeof(resetByte), 0) : -1;
    const int resetError = resetRead < 0 ? errno : 0;
    const bool resetClosed = resetRead == 0 || (resetRead < 0 && resetError == ECONNRESET);
    if (!resetClosed || resetResult <= 0 || !resetProxy->resetIssued.load()) {
        std::cout << "reset probe: issued=" << resetProxy->resetIssued.load() << " poll=" << resetResult
                  << " events=" << resetPoll.revents << " read=" << resetRead << " errno=" << resetError << std::endl;
    }
    Require(resetProxy->resetIssued.load() && resetResult > 0 && resetClosed,
        "upstream peer reset is observed as a closed relay client socket");
    close(resetClient);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct route after upstream reset");
    client = Tunnel(gate, authority);
    Require(client >= 0 && Send(client, "alive") && Read(client) == "alive",
        "upstream reset does not SIGPIPE the native process");
    close(client);

    // Bounded-stack relay workers: all 64 concurrent tunnels must run
    // independently, the cap must reject overflow, and capacity must recover.
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for concurrency");
    usleep(100000);
    std::vector<int> clients;
    clients.reserve(64);
    for (int i = 0; i < 64; i++) {
        const int tunnel = Tunnel(gate, authority);
        if (tunnel < 0) {
            break;
        }
        clients.push_back(tunnel);
    }
    Require(clients.size() == 64, "64 concurrent relay threads admitted");
    bool independent = true;
    for (size_t i = 0; i < clients.size(); i++) {
        const std::string payload = "tunnel-" + std::to_string(i);
        if (!Send(clients[i], payload) || Read(clients[i]) != payload) {
            independent = false;
            break;
        }
    }
    Require(independent, "64 concurrent tunnels relay independently");
    const int overflow = Dial(gate);
    if (overflow >= 0) {
        Send(overflow, handshake);
        Require(Read(overflow).empty(), "client cap rejects overflow tunnel");
        close(overflow);
    } else {
        Require(false, "client cap rejects overflow tunnel");
    }
    for (int fd : clients) {
        close(fd);
    }
    bool recovered = false;
    for (int attempt = 0; attempt < 40 && !recovered; attempt++) {
        usleep(25000);
        const int probe = Tunnel(gate, authority);
        if (probe >= 0) {
            recovered = true;
            close(probe);
        }
    }
    Require(recovered, "relay capacity recovers after concurrent tunnels close");

#ifdef MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for idle timeout check");
    const int idle = Tunnel(gate, authority);
    Require(idle >= 0, "idle timeout test tunnel opens");
    pollfd idlePoll{idle, POLLIN, 0};
    const int idleResult = poll(&idlePoll, 1, MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS + 3000);
    char eofByte = 0;
    Require(idleResult > 0 && recv(idle, &eofByte, sizeof(eofByte), 0) == 0,
        "inactive relay tunnel closes at its configured idle deadline");
    close(idle);
#endif

    std::cout << "Native loopback gate tests passed." << std::endl;
    return 0;
}
