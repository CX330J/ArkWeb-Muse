#ifndef MUSE_WEB_EGRESS_GATE_TEST_H
#define MUSE_WEB_EGRESS_GATE_TEST_H

#include <cstddef>

namespace muse {
namespace testing {
void SetDefaultNetworkForTest(int network);
void SetAllowPrivateDestinationsForTest(bool allow);
// Native integration-test seam for the socket configuration shared by every
// accepted client and dialed upstream socket.
bool ConfigureGateSocketForTest(int fd);
void ConfigureDirectUpstreamSocketForTest(int fd);
bool WaitReadableForTest(int fd, int timeoutMs);
bool DirectNetworkIdIsClearForTest();
int ConnectForTest(const char *host, int port, int timeoutMs);
// Exercise the production send loop against constrained test sockets.
bool SendAllForTest(int fd, const char *bytes, size_t length);
// Clamp helper and detector for deadline-derived poll timeouts.
int PollTimeoutClampForTest(int remainingMs, int capMs);
int NegativePollTimeoutsForTest();
void ResetNegativePollTimeoutsForTest();
}
}

#endif
