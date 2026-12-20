import { describe, expect, it } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import mihomoNative, {
  CoreLoadResult,
  CoreOpResult,
  CoreStatusResult
} from 'libmihomo.so';

// Avoid colliding with the production app's persisted proxy port when the
// ohosTest runner shares the application process namespace.
const MIXED_PORT: number = 30000 + (Date.now() % 18000);
const CONTROLLER_PORT: number = MIXED_PORT + 1;
const LOOPBACK: string = '127.0.0.1';
const FIXTURE_SECRET: string = 'local-fixture-only';
const INVALID_YAML: string = 'proxies: [{invalid]\n';

interface ConnectResult {
  kind: string;
  detail: string;
}

interface FixturePaths {
  root: string;
  valid: string;
  invalid: string;
}

function errorText(error: Object): string {
  return JSON.stringify(error);
}

function writeText(path: string, text: string): void {
  const file: fileIo.File = fileIo.openSync(
    path,
    fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
  );
  try {
    const written: number = fileIo.writeSync(file.fd, text);
    if (written !== text.length) {
      throw new Error('FIXTURE_WRITE_SHORT');
    }
  } finally {
    fileIo.closeSync(file);
  }
}

function createFixture(): FixturePaths {
  const cacheDir: string = abilityDelegatorRegistry.getAbilityDelegator().getAppContext().cacheDir;
  if (cacheDir.length === 0) {
    throw new Error('FIXTURE_CACHE_DIR_EMPTY');
  }
  const root: string = cacheDir + '/native-lifecycle-' + Date.now().toString();
  if (!root.startsWith(cacheDir + '/native-lifecycle-')) {
    throw new Error('FIXTURE_PATH_INVALID');
  }
  if (fileIo.accessSync(root)) {
    throw new Error('FIXTURE_COLLISION');
  }
  fileIo.mkdirSync(root);
  fileIo.mkdirSync(root + '/.config', true);
  fileIo.mkdirSync(root + '/.config/mihomo', true);
  const valid: string = root + '/lifecycle-valid.yaml';
  const invalid: string = root + '/lifecycle-invalid.yaml';
  writeText(valid,
    'mixed-port: ' + MIXED_PORT.toString() + '\n' +
    'allow-lan: false\n' +
    'bind-address: 127.0.0.1\n' +
    'mode: rule\n' +
    'log-level: warning\n' +
    'ipv6: false\n' +
    'external-controller: 127.0.0.1:' + CONTROLLER_PORT.toString() + '\n' +
    'secret: ' + FIXTURE_SECRET + '\n' +
    'geo-auto-update: false\n' +
    'profile:\n' +
    '  store-selected: false\n' +
    '  store-fake-ip: false\n' +
    'dns:\n' +
    '  enable: false\n' +
    'proxies: []\n' +
    'proxy-groups: []\n' +
    'rules:\n' +
    '  - MATCH,REJECT\n'
  );
  // Keep the invalid path absent so coreStart must reject before any listener
  // can be opened; the malformed YAML is retained as an audit constant for
  // callers that want to exercise parser rejection separately.
  return { root: root, valid: valid, invalid: invalid };
}

async function closeServer(server: socket.TCPSocketServer | null): Promise<void> {
  if (server !== null) {
    try {
      await server.close();
    } catch (_) {
      // Best effort release. The owning test reports the first failure.
    }
  }
}

async function closeSocket(client: socket.TCPSocket | null): Promise<void> {
  if (client !== null) {
    try {
      await client.close();
    } catch (_) {
      // Best effort release. The owning test reports the first failure.
    }
  }
}

async function closeUdp(udp: socket.UDPSocket | null): Promise<void> {
  if (udp !== null) {
    try {
      await udp.close();
    } catch (_) {
      // Best effort release. The owning test reports the first failure.
    }
  }
}

async function preflightPort(port: number, mixed: boolean): Promise<void> {
  let server: socket.TCPSocketServer | null = null;
  let udp: socket.UDPSocket | null = null;
  try {
    server = socket.constructTCPSocketServerInstance();
    await server.listen({ address: LOOPBACK, family: 1, port: port });
    const actual: socket.NetAddress = await server.getLocalAddress();
    if (actual.port !== port) {
      throw new Error('PORT_REASSIGNED_' + port.toString());
    }
    if (mixed) {
      udp = socket.constructUDPSocketInstance();
      await udp.bind({ address: LOOPBACK, family: 1, port: port });
      const udpActual: socket.NetAddress = await udp.getLocalAddress();
      if (udpActual.port !== port) {
        throw new Error('PORT_REASSIGNED_' + port.toString());
      }
    }
  } catch (error) {
    const detail: string = errorText(error);
    if (detail.indexOf('2301098') >= 0 || detail.indexOf('2303198') >= 0 ||
      detail.indexOf('Address already in use') >= 0) {
      throw new Error('PORT_OCCUPIED_' + port.toString());
    }
    if (detail.indexOf('201') >= 0 || detail.indexOf('2301013') >= 0 ||
      detail.indexOf('Permission denied') >= 0 || detail.indexOf('Insufficient permissions') >= 0) {
      throw new Error('PORT_PERMISSION_' + port.toString());
    }
    throw new Error('PORT_PREFLIGHT_ERROR_' + port.toString() + '_' + detail);
  } finally {
    await closeUdp(udp);
    await closeServer(server);
  }
}

async function connectOnce(port: number): Promise<ConnectResult> {
  const server: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
  try {
    // The emulator's TCPSocket.connect() can resolve before its asynchronous
    // error event, which makes a refused endpoint look connected. A loopback
    // bind is deterministic for this lifecycle check: success means no TCP
    // listener owns the port; address-in-use means the core is listening.
    await server.listen({ address: LOOPBACK, family: 1, port: port });
    const actual: socket.NetAddress = await server.getLocalAddress();
    await server.close();
    if (actual.port !== port) {
      // On the emulator, listen() can fall back to an ephemeral port instead
      // of surfacing EADDRINUSE when the requested port is already owned.
      return { kind: 'connected', detail: 'PORT_REASSIGNED_' + port.toString() };
    }
    return { kind: 'refused', detail: '' };
  } catch (error) {
    const detail: string = errorText(error);
    await closeServer(server);
    if (detail.indexOf('2301098') >= 0 || detail.indexOf('2303198') >= 0 ||
      detail.indexOf('Address already in use') >= 0) {
      return { kind: 'connected', detail: detail };
    }
    if (detail.indexOf('201') >= 0 || detail.indexOf('2301013') >= 0 ||
      detail.indexOf('Permission denied') >= 0 || detail.indexOf('Insufficient permissions') >= 0) {
      return { kind: 'permission', detail: detail };
    }
    return { kind: 'error', detail: detail };
  }
}

async function waitConnect(port: number, expected: string, label: string): Promise<void> {
  for (let attempt: number = 0; attempt < 60; attempt++) {
    const result: ConnectResult = await connectOnce(port);
    if (result.kind === expected) {
      return;
    }
    if (result.kind === 'permission' || result.kind === 'error') {
      throw new Error('PORT_PROBE_' + label + '_' + result.kind + '_' + port.toString() + '_' + result.detail);
    }
    await new Promise<void>((resolve) => {
      setTimeout(resolve, 100);
    });
  }
  throw new Error('PORT_PROBE_TIMEOUT_' + label + '_' + port.toString() + '_' + expected);
}

async function controllerVersion(): Promise<boolean> {
  const client: socket.TCPSocket = socket.constructTCPSocketInstance();
  let response: string = '';
  let settled: boolean = false;
  return await new Promise<boolean>((resolve) => {
    const finish: (value: boolean) => void = (value: boolean): void => {
      if (settled) {
        return;
      }
      settled = true;
      client.off('message');
      client.off('error');
      client.close().catch(() => {});
      resolve(value);
    };
    client.on('message', (value: socket.SocketMessageInfo): void => {
      const bytes: Uint8Array = new Uint8Array(value.message);
      for (let index: number = 0; index < bytes.length; index++) {
        response += String.fromCharCode(bytes[index]);
      }
      if (response.indexOf('200 OK') >= 0 && response.indexOf('\"version\"') >= 0) {
        finish(true);
      } else if (response.indexOf('\r\n\r\n') >= 0 && response.indexOf('200 OK') < 0) {
        finish(false);
      }
    });
    client.on('error', (_error: BusinessError): void => {
      finish(false);
    });
    client.connect({
      address: { address: LOOPBACK, family: 1, port: CONTROLLER_PORT },
      timeout: 1500
    }).then((): Promise<void> => {
      return client.send({
        data: 'GET /version HTTP/1.1\r\nHost: 127.0.0.1\r\n' +
          'Authorization: Bearer ' + FIXTURE_SECRET + '\r\n' +
          'Connection: close\r\n\r\n'
      });
    }).catch((): void => {
      finish(false);
    });
    setTimeout((): void => {
      finish(false);
    }, 2500);
  });
}

async function waitRunning(expected: number): Promise<void> {
  for (let attempt: number = 0; attempt < 60; attempt++) {
    const status: CoreStatusResult = await mihomoNative.coreStatusAsync();
    if (status.ok && status.running !== undefined && status.running === expected) {
      return;
    }
    if (!status.ok && status.busy !== true) {
      throw new Error('STATUS_ERROR_' + (status.error ?? 'unknown'));
    }
    await new Promise<void>((resolve) => {
      setTimeout(resolve, 100);
    });
  }
  throw new Error('STATUS_TIMEOUT_' + expected.toString());
}

function assertLoad(load: CoreLoadResult): void {
  expect(load.ok).assertTrue();
  expect(load.note === undefined).assertTrue();
  expect(load.path.length > 0).assertTrue();
  expect(load.version.length > 0).assertTrue();
}

function assertOperation(operation: CoreOpResult): void {
  expect(operation.ok).assertTrue();
  expect(operation.ret === undefined || operation.ret === 0).assertTrue();
}

export default function nativeCoreLifecycleTest(): void {
  describe('nativeCoreLifecycle', () => {
    it('isolatedStartStopRestartWithRealLoopbackProbes', 0, async () => {
      let fixture: FixturePaths | null = null;
      let ownCoreLoaded: boolean = false;
      try {
        await preflightPort(MIXED_PORT, true);
        await preflightPort(CONTROLLER_PORT, false);
        fixture = createFixture();
        const appContext = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
        const load: CoreLoadResult = await mihomoNative.loadCoreAsync(
          appContext.bundleCodeDir,
          fixture.root
        );
        if (load.note === 'already_loaded') {
          throw new Error('RUNNER_PRELOADED_CORE');
        }
        assertLoad(load);
        ownCoreLoaded = true;
        // The application ability can auto-start its persisted proxy while
        // the test runner is mounting. Give that startup a chance to settle,
        // then take exclusive lifecycle ownership for this test.
        await new Promise<void>((resolve) => {
          setTimeout(resolve, 5000);
        });
        const inheritedStop: CoreOpResult = await mihomoNative.coreStopAsync();
        assertOperation(inheritedStop);
        await waitRunning(0);
        await new Promise<void>((resolve) => {
          setTimeout(resolve, 500);
        });
        await preflightPort(MIXED_PORT, true);
        await preflightPort(CONTROLLER_PORT, false);

        const invalid: CoreOpResult = await mihomoNative.coreStart(fixture.invalid);
        expect(invalid.ok).assertFalse();
        expect((invalid.lastError ?? invalid.error ?? '').length > 0).assertTrue();
        await waitRunning(0);
        await waitConnect(MIXED_PORT, 'refused', 'invalid-mixed');
        await waitConnect(CONTROLLER_PORT, 'refused', 'invalid-controller');

        const started: CoreOpResult = await mihomoNative.coreStart(fixture.valid);
        assertOperation(started);
        await waitRunning(1);
        await waitConnect(MIXED_PORT, 'connected', 'started-mixed');
        await waitConnect(CONTROLLER_PORT, 'connected', 'started-controller');
        expect(await controllerVersion()).assertTrue();

        const repeated: CoreOpResult = await mihomoNative.coreStart(fixture.valid);
        assertOperation(repeated);
        await waitRunning(1);

        const stopped: CoreOpResult = await mihomoNative.coreStopAsync();
        assertOperation(stopped);
        await waitRunning(0);
        await waitConnect(MIXED_PORT, 'refused', 'stopped-mixed');
        await waitConnect(CONTROLLER_PORT, 'refused', 'stopped-controller');

        const stoppedAgain: CoreOpResult = await mihomoNative.coreStopAsync();
        assertOperation(stoppedAgain);
        await waitConnect(MIXED_PORT, 'refused', 'stopped-again-mixed');
        await waitConnect(CONTROLLER_PORT, 'refused', 'stopped-again-controller');

        const restarted: CoreOpResult = await mihomoNative.coreStart(fixture.valid);
        assertOperation(restarted);
        await waitRunning(1);
        await waitConnect(MIXED_PORT, 'connected', 'restarted-mixed');
        expect(await controllerVersion()).assertTrue();
      } finally {
        if (ownCoreLoaded) {
          try {
            const finalStop: CoreOpResult = await mihomoNative.coreStopAsync();
            expect(finalStop.ok).assertTrue();
          } catch (_) {
            // Preserve the original failure while still attempting own-core cleanup.
          }
        }
        if (fixture !== null) {
          // Keep the unique fixture for post-run audit; it is private app cache data.
          expect(fixture.root.length > 0).assertTrue();
        }
      }
    });
  });
}
