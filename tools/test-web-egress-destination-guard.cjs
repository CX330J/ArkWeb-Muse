'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const cpp = fs.readFileSync(path.join(root, 'entry/src/main/cpp/web_egress_gate.cpp'), 'utf8');
const nativeTest = fs.readFileSync(path.join(__dirname, 'test-web-egress-native.cpp'), 'utf8');
const allowOutbound = cpp.slice(cpp.indexOf('bool AllowOutbound('), cpp.indexOf('bool SendAll('));
const serve = cpp.slice(cpp.indexOf('void Serve('), cpp.indexOf('struct RelayJob'));
const relay = cpp.slice(cpp.indexOf('void Relay('), cpp.indexOf('void DrainClientInput('));

assert.match(cpp, /RELAY_THREAD_STACK_BYTES = 256 \* 1024/);
assert.match(allowOutbound, /CurrentLocked\(gate, route\).*gate\.route\.upstreamPort == route\.upstreamPort/);
assert.match(allowOutbound, /gate\.waitingForRoute[\s\S]*gate\.pausedProxyPort == route\.upstreamPort/);
assert.match(allowOutbound, /gate\.route\.directNetworkId != route\.directNetworkId/);
assert.match(serve, /DirectRequest\(request, headerEnd, host, port, tunnel, forward, forbidden\)/);
assert.match(serve, /HTTP\/1\.1 403 Forbidden/);
assert.ok(serve.indexOf('DirectRequest(') < serve.indexOf('Connect("127.0.0.1", route.upstreamPort'),
  'destination validation precedes proxy forwarding');
assert.match(cpp, /RELAY_DRAIN_CHUNKS = 16/);
assert.match(relay, /remaining <= 0 \? 0/);
assert.match(relay, /poll\(pending, 2, timeout\)[^]*?if \(count == 0\) \{\s*return;/);
assert.match(relay, /AllowOutbound\(route, true\)[^]*?for \(size_t chunk = 0; chunk < RELAY_DRAIN_CHUNKS/);
assert.match(serve, /if \(tunnel\) \{\s*forward = request;/);
assert.match(serve, /ShutdownWrite\(client\);\s*DrainClientInput\(client\);/);
assert.match(cpp, /void DrainClientInput\(int client\)/);
assert.match(cpp, /ConfigureDirectUpstreamSocket\(fd\)/);
assert.match(cpp, /SO_KEEPALIVE/);
assert.match(cpp, /TCP_USER_TIMEOUT/);

for (const host of ['localhost', 'LOCALHOST.', 'a.localhost', '127.0.0.1', '127.1', '0x7f.0.0.1',
  '0177.0.0.1', '2130706433', '10.1.2.3', '100.64.0.1', '100.127.255.254', '172.31.1.1', '0.1.2.3', '192.0.0.1',
  '192.168.1.1', '198.18.0.1', '198.19.255.254', '169.254.1.1', '224.0.0.1', '240.0.0.1', '[::]', '[::1]',
  '[fc00::1]', '[fe80::1]', '[ff02::1]', '[::ffff:127.0.0.1]', '[::ffff:7f00:1]',
  '[0:0:0:0:0:ffff:c0a8:0101]']) {
  assert.ok(nativeTest.includes(`"${host}"`), `native 403 corpus includes ${host}`);
}
for (const host of ['example.com', '8.8.8.8', '192.0.1.1', '[2001:4860:4860::8888]']) {
  assert.ok(nativeTest.includes(`"${host}"`), `native public corpus includes ${host}`);
}
assert.match(nativeTest, /stale direct epoch cannot dial a literal/);
assert.match(nativeTest, /second handoff keeps the protected tunnel paused/);
assert.match(nativeTest, /forbidden destination receives 403 before forwarding to mihomo/);
assert.match(nativeTest, /IPv6 zone identifiers fail closed/);
assert.match(nativeTest, /void TestPlan1DirectDns\(int gate, int port\)/);
assert.match(nativeTest, /direct DNS allow reaches the controlled connect boundary/);
assert.match(nativeTest, /direct DNS floor blocks before connect/);
for (const address of ['198.18.0.8', '198.20.0.1', '100.64.0.1', '10.0.0.1', '172.16.0.1',
  '192.168.1.1', '240.0.0.1', 'fc00::1', '0.0.0.0', '224.0.0.1',
  'fe80::1', 'ff02::1', '::ffff:127.0.0.1',
  '::ffff:0.0.0.1']) {
  assert.ok(nativeTest.includes(address), `Plan-1 DNS matrix includes ${address}`);
}
for (const literal of ['"127.0.0.1"', '"198.18.0.1"', '"10.0.0.1"', '"[::1]"',
  '"169.254.169.254"']) {
  assert.ok(nativeTest.includes(literal), `direct literal block corpus includes ${literal}`);
}
assert.ok(nativeTest.includes('"::"') && nativeTest.includes('"::1"') &&
  nativeTest.includes('"::ffff:169.254.169.254"'),
  'Plan-1 DNS floor corpus includes unspecified, loopback and mapped floor addresses');
assert.match(cpp, /if \(addresses == nullptr\)\s*\{\s*TraceIo\(route, IoStage::DNS, EACCES\);\s*\}/);

console.log('PASS native destination guard, 256 KiB stack, locked route-state checks and regression corpus');
