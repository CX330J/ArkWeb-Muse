'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const ts = require(process.argv[2] || process.env.TYPESCRIPT_MODULE ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.resolve(__dirname, '..');
const cpp = path.join(root, 'entry/src/main/cpp');
const source = name => fs.readFileSync(path.join(cpp, name), 'utf8');

test('both declaration paths expose the registered sync and Promise APIs', () => {
  const bridge = source('napi_init.cpp');
  const methods = ['coreStart', 'coreCancelStart', 'coreStop', 'coreStopAsync', 'coreStatus',
    'coreStatusAsync', 'normalizeSubscription', 'normalizeSubscriptionAsync'];
  for (const name of methods) {
    assert.ok(bridge.includes(`{"${name}", nullptr, ${name[0].toUpperCase() + name.slice(1)},`), name);
  }
  const probe = path.join(cpp, 'types/probe.ts');
  const options = { noEmit: true, strict: true, target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS };
  const host = ts.createCompilerHost(options);
  const readFile = host.readFile.bind(host);
  const text = ['libmihomo/index', 'libentry/Index'].map((file, i) => `
    import api${i}, { CoreOpResult as Op${i}, CoreStatusResult as Status${i} } from './${file}';
    const start${i}: Promise<Op${i}> = api${i}.coreStart('file');
    const cancel${i}: Op${i} = api${i}.coreCancelStart();
    const stop${i}: Op${i} = api${i}.coreStop();
    const stopping${i}: Promise<Op${i}> = api${i}.coreStopAsync();
    const status${i}: Status${i} = api${i}.coreStatus();
    const reading${i}: Promise<Status${i}> = api${i}.coreStatusAsync();
    const result${i}: string = api${i}.normalizeSubscription('{}');
    const parsing${i}: Promise<string> = api${i}.normalizeSubscriptionAsync('{}');
  `).join('\n');
  host.readFile = file => path.resolve(file) === probe ? text : readFile(file);
  const program = ts.createProgram([probe], options, host);
  assert.deepEqual(ts.getPreEmitDiagnostics(program).map(d => ts.flattenDiagnosticMessageText(d.messageText, '\n')), []);
});

test('literal and DNS paths share the network binding and epoch barrier', () => {
  const gate = source('web_egress_gate.cpp');
  const connect = gate.slice(gate.indexOf('int Connect('), gate.indexOf('bool ReadHeader('));
  assert.match(connect, /inet_pton\(AF_INET,[^]*?return DialAddresses[^]*?inet_pton\(AF_INET6,[^]*?return DialAddresses[^]*?OH_NetConn_GetAddrInfo/);
  assert.match(connect, /OH_NetConn_GetAddrInfo[^]*?Current\(route\) \? DialAddresses[^]*?OH_NetConn_FreeDnsResult[^]*?freeaddrinfo/);
  assert.match(gate, /int DialAddresses[^]*?ConfigureSocket\(fd\)[^]*?OH_NetConn_BindSocket[^]*?CurrentLocked\(gate, route\)[^]*?connect\(fd,/);
});

// Use the SDK's own N-API declarations. The small fake event loop controls
// exactly when each worker runs and when its completion reaches the JS thread.
test('native cancellation, delayed completions, async work and queue failures', () => {
  const sdk = process.env.DEVECO_SDK_HOME || path.join(process.env.LOCALAPPDATA || '', 'Huawei/DevEcoSdkOverlay');
  const include = path.resolve(sdk, 'default/openharmony/native/sysroot/usr/include');
  assert.ok(fs.existsSync(path.join(include, 'napi/native_api.h')), 'set DEVECO_SDK_HOME to the DevEco SDK');
  const windows = process.platform === 'win32';
  const linuxPath = include.replaceAll('\\', '/').replace(/^([A-Z]):/i, (_, drive) => `/mnt/${drive.toLowerCase()}`);
  const script = `set -eu
    binary=$(mktemp /tmp/muse-c19-napi-XXXXXXXX)
    trap 'rm -f -- "$binary"' EXIT
    g++ -std=c++17 -pthread -Wall -Wextra -Werror -Ientry/src/main/cpp -idirafter "$1" \
      '-D__availability__(...)=' -x c++ - -ldl -o "$binary"
    timeout 20 "$binary"`;
  const args = ['-c', script, 'cycle19', linuxPath];
  const result = spawnSync(windows ? 'wsl.exe' : 'bash', windows ? ['--exec', 'bash', ...args] : args,
    { cwd: root, input: harness, encoding: 'utf8', timeout: 90000, windowsHide: true });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stdout + result.stderr);
});

const harness = String.raw`
#include "napi_init.cpp"
#include <atomic>
#include <cassert>
#include <cstring>
#include <deque>
#include <future>
#include <map>
#include <thread>

struct napi_value__ {
    std::string text;
    std::map<std::string, std::string> fields;
    bool resolved = false;
};
struct napi_deferred__ { napi_value promise; };
struct napi_callback_info__ { napi_value arg; };
struct napi_async_work__ {
    napi_async_execute_callback execute;
    napi_async_complete_callback complete;
    void *data;
};
std::deque<napi_value__> values;
std::deque<napi_async_work> queue;
const auto js = std::this_thread::get_id();
bool failQueue = false;
int live = 0;

void napi_module_register(napi_module *) {}
int OH_LOG_Print(LogType, LogLevel, unsigned int, const char *, const char *, ...) { return 0; }
namespace muse {
int EnsureWebEgressGate() { return 0; }
void BlockWebEgressGate(bool) {}
bool OpenWebEgressGate(int, int) { return false; }
}
napi_status napi_define_properties(napi_env, napi_value, size_t, const napi_property_descriptor *) { return napi_ok; }
napi_status napi_get_value_bool(napi_env, napi_value, bool *) { return napi_invalid_arg; }
napi_status napi_get_value_int32(napi_env, napi_value, int32_t *) { return napi_invalid_arg; }
napi_status napi_get_undefined(napi_env, napi_value *) { return napi_ok; }
napi_status napi_throw_error(napi_env, const char *, const char *) { std::abort(); }
napi_status napi_create_object(napi_env, napi_value *out) {
    assert(std::this_thread::get_id() == js);
    *out = &values.emplace_back();
    return napi_ok;
}
napi_status napi_create_int32(napi_env env, int32_t n, napi_value *out) {
    napi_create_object(env, out);
    (*out)->text = std::to_string(n);
    return napi_ok;
}
napi_status napi_get_boolean(napi_env env, bool v, napi_value *out) { return napi_create_int32(env, v, out); }
napi_status napi_create_string_utf8(napi_env env, const char *s, size_t n, napi_value *out) {
    napi_create_object(env, out);
    (*out)->text.assign(s, n);
    return napi_ok;
}
napi_status napi_set_named_property(napi_env, napi_value obj, const char *key, napi_value v) {
    obj->fields[key] = v->text;
    return napi_ok;
}
napi_status napi_get_cb_info(napi_env, napi_callback_info info, size_t *argc, napi_value *argv, napi_value *, void **) {
    *argc = info ? 1 : 0;
    if (info) { argv[0] = info->arg; }
    return napi_ok;
}
napi_status napi_get_value_string_utf8(napi_env, napi_value v, char *buf, size_t n, size_t *length) {
    *length = v->text.size();
    if (buf) {
        assert(n > *length);
        std::memcpy(buf, v->text.c_str(), *length + 1);
    }
    return napi_ok;
}
napi_status napi_create_promise(napi_env env, napi_deferred *deferred, napi_value *out) {
    napi_create_object(env, out);
    *deferred = new napi_deferred__{*out};
    return napi_ok;
}
napi_status napi_resolve_deferred(napi_env, napi_deferred d, napi_value value) {
    assert(std::this_thread::get_id() == js && !d->promise->resolved);
    *d->promise = *value;
    d->promise->resolved = true;
    delete d;
    return napi_ok;
}
napi_status napi_create_async_work(napi_env, napi_value, napi_value, napi_async_execute_callback execute,
    napi_async_complete_callback complete, void *data, napi_async_work *out) {
    *out = new napi_async_work__{execute, complete, data};
    ++live;
    return napi_ok;
}
napi_status napi_queue_async_work(napi_env, napi_async_work work) {
    if (failQueue) { return napi_generic_failure; }
    queue.push_back(work);
    return napi_ok;
}
napi_status napi_delete_async_work(napi_env, napi_async_work work) {
    --live;
    delete work;
    return napi_ok;
}
napi_async_work Take() {
    assert(!queue.empty());
    auto work = queue.front();
    queue.pop_front();
    return work;
}
std::thread Run(napi_async_work work) {
    return std::thread(work->execute, nullptr, work->data);
}
void Finish(napi_async_work work, napi_status status = napi_ok) {
    work->complete(nullptr, status, work->data);
}
void Drain() {
    auto work = Take();
    Run(work).join();
    Finish(work);
}
bool Ok(napi_value v) { return v->fields.at("ok") == "1"; }
int Running(napi_value v) { assert(Ok(v)); return std::stoi(v->fields.at("running")); }

std::promise<void> entered, releaseInit;
std::promise<void> startEntered, releaseStart, stopEntered, releaseStop, readEntered, releaseRead;
std::atomic<int> starts{0}, stops{0}, reads{0}, frees{0};
std::atomic<bool> running{false}, initializing{false};
int Initialize(const char *path) {
    assert(std::this_thread::get_id() != js && !initializing.exchange(true));
    if (std::string(path) == "hung") {
        entered.set_value();
        releaseInit.get_future().wait();
    }
    initializing = false;
    return 0;
}
int main() {
    napi_callback_info__ hung{MakeString(nullptr, "hung")}, next{MakeString(nullptr, "new")};
    assert(!Ok(CoreStopAsync(nullptr, nullptr)));
    g_core.handle = &g_core;
    g_core.version = "fixture";
    g_core.fnInit = Initialize;
    g_core.fnStart = [] { ++starts; running = true; return 0; };
    g_core.fnStop = [] { assert(!initializing); ++stops; running = false; return 0; };
    g_core.fnIsRunning = [] { assert(!initializing); ++reads; return int(running.load()); };
    g_core.fnLastError = [] { assert(!initializing); return strdup(""); };
    g_core.fnNormalize = [](const char *s) { return strdup(s); };
    g_core.fnFree = [](char *s) { ++frees; std::free(s); };

    auto old = CoreStart(nullptr, &hung);
    auto first = Take();
    auto blocked = Run(first);
    entered.get_future().wait();
    assert(!Ok(CoreStart(nullptr, &next)));
    assert(Running(CoreStatus(nullptr, nullptr)) == 0);
    auto status = CoreStatusAsync(nullptr, nullptr);
    Drain();
    assert(status->resolved && Running(status) == 0 && reads == 0);
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && !g_startPending && g_stopRequested);
    assert(Ok(CoreStop(nullptr, nullptr)) && stops == 0);
    auto abandoned = CoreStart(nullptr, &next);
    auto waiting = Take();
    auto waiter = Run(waiting);
    auto stop = CoreStopAsync(nullptr, nullptr);
    assert(stop->resolved && Ok(stop) && !g_startPending);
    waiter.join();
    Finish(waiting);
    assert(abandoned->resolved && !Ok(abandoned) && stops == 0);

    auto replacement = CoreStart(nullptr, &next);
    auto second = Take();
    auto retry = Run(second);
    releaseInit.set_value();
    blocked.join();
    retry.join();
    assert(stops == 1 && starts == 1 && running);
    Finish(first);
    assert(old->resolved && !Ok(old) && g_startPending && stops == 1);
    assert(Running(CoreStatus(nullptr, nullptr)) == 0);
    Finish(second);
    assert(Ok(replacement) && Running(CoreStatus(nullptr, nullptr)) == 1);
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && stops == 1 && running);
    assert(Ok(CoreStop(nullptr, nullptr)) && stops == 2 && !running);

    // Cancel between execute and complete, then deliver the stale callback last.
    auto late = CoreStart(nullptr, &next);
    auto delayed = Take();
    Run(delayed).join();
    assert(running && Ok(CoreCancelStart(nullptr, nullptr)) && stops == 3 && !running);
    auto fresh = CoreStart(nullptr, &next);
    Drain();
    Finish(delayed);
    assert(!Ok(late) && Ok(fresh) && running && stops == 3);

    stop = CoreStopAsync(nullptr, nullptr);
    auto stopping = Take();
    auto restart = CoreStart(nullptr, &next);
    auto after = Take();
    auto queued = Run(after);
    assert(!stop->resolved && Running(CoreStatus(nullptr, nullptr)) == 0);
    Run(stopping).join();
    queued.join();
    Finish(after);
    Finish(stopping);
    assert(Ok(stop) && Ok(restart) && running && stops == 4);
    status = CoreStatusAsync(nullptr, nullptr);
    Drain();
    assert(Running(status) == 1 && status->fields.at("version") == "fixture");
    const int before = frees;
    auto parsed = NormalizeSubscriptionAsync(nullptr, &next);
    assert(!parsed->resolved && frees == before);
    Drain();
    assert(parsed->resolved && parsed->text == NormalizeSubscription(nullptr, &next)->text && frees == before + 2);
    auto invalid = NormalizeSubscriptionAsync(nullptr, nullptr);
    Drain();
    assert(invalid->text == NormalizeSubscription(nullptr, nullptr)->text);

    failQueue = true;
    assert(!Ok(CoreStart(nullptr, &next)) && !g_startPending);
    assert(!Ok(CoreStopAsync(nullptr, nullptr)) && running);
    assert(!Ok(CoreStatusAsync(nullptr, nullptr)));
    assert(NormalizeSubscriptionAsync(nullptr, &next)->text == PARSE_FAILED);
    failQueue = false;
    auto cancelled = CoreStopAsync(nullptr, nullptr);
    Finish(Take(), napi_cancelled);
    assert(!Ok(cancelled) && Running(CoreStatus(nullptr, nullptr)) == 1);
    auto pending = CoreStart(nullptr, &next);
    assert(Ok(CoreStop(nullptr, nullptr)) && !g_startPending);
    Drain();
    assert(!Ok(pending) && !running && stops == 5);

    g_core.fnStart = [] {
        startEntered.set_value();
        releaseStart.get_future().wait();
        running = true;
        return 0;
    };
    auto duringStart = CoreStart(nullptr, &next);
    auto starting = Take();
    auto starter = Run(starting);
    startEntered.get_future().wait();
    assert(Ok(CoreStop(nullptr, nullptr)) && !g_startPending);
    releaseStart.set_value();
    starter.join();
    Finish(starting);
    assert(!Ok(duringStart) && stops == 6 && !running);

    g_core.fnIsRunning = [] {
        if (std::this_thread::get_id() != js) {
            readEntered.set_value();
            releaseRead.get_future().wait();
        }
        return 0;
    };
    auto reading = CoreStatusAsync(nullptr, nullptr);
    auto query = Take();
    auto reader = Run(query);
    readEntered.get_future().wait();
    assert(Running(CoreStatus(nullptr, nullptr)) == 0);
    releaseRead.set_value();
    reader.join();
    Finish(query);
    assert(Running(reading) == 0);

    g_core.fnStop = [] {
        stopEntered.set_value();
        releaseStop.get_future().wait();
        return 0;
    };
    g_core.fnIsRunning = []() -> int { std::abort(); };
    stop = CoreStopAsync(nullptr, nullptr);
    stopping = Take();
    auto stopper = Run(stopping);
    stopEntered.get_future().wait();
    assert(!stop->resolved && Running(CoreStatus(nullptr, nullptr)) == 0);
    status = CoreStatusAsync(nullptr, nullptr);
    Drain();
    assert(Running(status) == 0);
    releaseStop.set_value();
    stopper.join();
    Finish(stopping);
    assert(Ok(stop) && live == 0 && queue.empty());
}
`;
