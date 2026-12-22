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
  assert.match(connect, /inet_pton\(AF_INET,[^]*?return DialAddresses\(&literal, route, operationDeadline\)[^]*?inet_pton\(AF_INET6,[^]*?return DialAddresses\(&literal, route, operationDeadline\)[^]*?OH_NetConn_GetAddrInfo/);
  assert.match(connect, /OH_NetConn_GetAddrInfo[^]*?Current\(route, operationDeadline\)[^]*?\?\s*\n?\s*DialAddresses\(addresses, route, operationDeadline\)[^]*?freeResolved\(\)/);
  assert.match(connect, /auto freeResolved = \[&\]\(\)[^]*?OH_NetConn_FreeDnsResult[^]*?freeaddrinfo/);
  assert.match(gate, /const bool compat = allZero12/);
  assert.match(gate, /const bool nat64 = b\[0\] == 0x00 && b\[1\] == 0x64 && b\[2\] == 0xff && b\[3\] == 0x9b/);
  assert.match(gate, /const bool sixToFour = b\[0\] == 0x20 && b\[1\] == 0x02/);
  assert.match(gate, /const bool teredo = b\[0\] == 0x20 && b\[1\] == 0x01 && b\[2\] == 0x00 && b\[3\] == 0x00/);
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
    g++ -std=c++17 -O2 -pthread -Wall -Wextra -Werror -Ientry/src/main/cpp -idirafter "$1" \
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
#include <cstdio>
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
struct napi_threadsafe_function__ {
    napi_threadsafe_function_call_js callback;
    void *context;
};
std::deque<napi_value__> values;
std::deque<napi_async_work> queue;
const auto js = std::this_thread::get_id();
bool failQueue = false;
bool failCreate = false;
int live = 0;
int promises = 0;
int stringCopies = 0;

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
        ++stringCopies;
        assert(n > *length);
        std::memcpy(buf, v->text.c_str(), *length + 1);
    }
    return napi_ok;
}
napi_status napi_create_promise(napi_env env, napi_deferred *deferred, napi_value *out) {
    napi_create_object(env, out);
    *deferred = new napi_deferred__{*out};
    ++promises;
    return napi_ok;
}
napi_status napi_resolve_deferred(napi_env, napi_deferred d, napi_value value) {
    assert(std::this_thread::get_id() == js && !d->promise->resolved);
    *d->promise = *value;
    d->promise->resolved = true;
    --promises;
    delete d;
    return napi_ok;
}
napi_status napi_create_async_work(napi_env, napi_value, napi_value, napi_async_execute_callback execute,
    napi_async_complete_callback complete, void *data, napi_async_work *out) {
    if (failCreate) { return napi_generic_failure; }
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
napi_status napi_create_threadsafe_function(napi_env, napi_value, napi_value, napi_value,
    size_t, size_t, void *, napi_finalize, void *context,
    napi_threadsafe_function_call_js callback, napi_threadsafe_function *out) {
    *out = new napi_threadsafe_function__{callback, context};
    return napi_ok;
}
napi_status napi_call_threadsafe_function(napi_threadsafe_function fn, void *data,
    napi_threadsafe_function_call_mode) {
    fn->callback(reinterpret_cast<napi_env>(1), nullptr, fn->context, data);
    return napi_ok;
}
napi_status napi_release_threadsafe_function(napi_threadsafe_function fn,
    napi_threadsafe_function_release_mode) {
    delete fn;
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
int Running(napi_value v) {
    assert(Ok(v) && v->fields.count("busy") == 0);
    return std::stoi(v->fields.at("running"));
}
void Busy(napi_value v) {
    assert(!Ok(v) && v->fields.at("busy") == "1");
    assert(v->fields.count("running") == 0 && !v->fields.at("error").empty());
}
void BusyBoth() {
    Busy(CoreStatus(nullptr, nullptr));
    auto status = CoreStatusAsync(nullptr, nullptr);
    assert(!status->resolved);
    Drain();
    assert(status->resolved);
    Busy(status);
}
void State(int expected) {
    assert(!g_stopRequested && !g_startPending && g_stopQueuedCount == 0);
    assert(g_operation == KernelOp::IDLE);
    assert(Running(CoreStatus(nullptr, nullptr)) == expected);
    auto status = CoreStatusAsync(nullptr, nullptr);
    Drain();
    assert(status->resolved && Running(status) == expected);
    assert(status->fields.at("version") == "fixture");
}
struct Pause {
    std::promise<void> entered, released;
    void Block() { entered.set_value(); released.get_future().wait(); }
    void Wait() {
        assert(entered.get_future().wait_for(std::chrono::seconds(2)) == std::future_status::ready);
    }
    void Release() { released.set_value(); }
};
std::atomic<Pause *> initPause{nullptr}, startPause{nullptr}, stopPause{nullptr}, readPause{nullptr};
std::atomic<int> inits{0}, starts{0}, stops{0}, reads{0}, frees{0}, normalizes{0};
std::atomic<int> lifecycleCalls{0}, statusReaders{0};
std::atomic<bool> running{false};
struct LifecycleCall {
    LifecycleCall() {
        assert(std::this_thread::get_id() != js);
        assert(lifecycleCalls.fetch_add(1) == 0 && statusReaders == 0);
    }
    ~LifecycleCall() { assert(lifecycleCalls.fetch_sub(1) == 1); }
};
int Initialize(const char *) {
    LifecycleCall call;
    ++inits;
    if (auto pause = initPause.load()) { pause->Block(); }
    return 0;
}
int main() {
    napi_callback_info__ next{MakeString(nullptr, "new")};
    auto unloaded = CoreStopAsync(nullptr, nullptr);
    assert(unloaded->resolved && Ok(unloaded) && Ok(CoreStop(nullptr, nullptr)));
    g_core.handle = &g_core;
    g_core.version = "fixture";
    g_core.fnInit = Initialize;
    g_core.fnStart = [] {
        LifecycleCall call;
        ++starts;
        if (auto pause = startPause.load()) { pause->Block(); }
        running = true;
        return 0;
    };
    g_core.fnStop = [] {
        LifecycleCall call;
        ++stops;
        if (auto pause = stopPause.load()) { pause->Block(); }
        running = false;
        return 0;
    };
    g_core.fnIsRunning = [] {
        ++statusReaders;
        assert(lifecycleCalls == 0);
        ++reads;
        if (std::this_thread::get_id() != js) {
            if (auto pause = readPause.load()) { pause->Block(); }
        }
        --statusReaders;
        return int(running.load());
    };
    g_core.fnLastError = [] { assert(lifecycleCalls == 0); return strdup(""); };
    g_core.fnNormalize = [](const char *s) { ++normalizes; return strdup(s); };
    g_core.fnFree = [](char *s) { ++frees; std::free(s); };

    // The cap is in UTF-8 bytes; invalid input never reaches either Go entry.
    std::string output;
    const std::string maxInput(MAX_NAPI_STRING_BYTES, 'x');
    assert(GetStringArg(nullptr, MakeString(nullptr, maxInput), output) && output == maxInput);
    const int copied = stringCopies;
    auto oversized = MakeString(nullptr, maxInput + "x");
    assert(!GetStringArg(nullptr, oversized, output) && stringCopies == copied);
    const std::string utf8 = "\xe4\xb8\xad\xe6\x96\x87";
    assert(GetStringArg(nullptr, MakeString(nullptr, utf8), output) && output == utf8);
    for (const auto &input : {std::string(), std::string("\0head", 5),
        std::string("middle\0tail", 11), std::string("end\0", 4), maxInput + "x"}) {
        napi_callback_info__ invalid{MakeString(nullptr, input)};
        assert(!GetStringArg(nullptr, invalid.arg, output));
        auto rejected = CoreStart(nullptr, &invalid);
        assert(rejected->resolved && !Ok(rejected) && !g_startPending && queue.empty());
        auto sync = NormalizeSubscription(nullptr, &invalid);
        auto async = NormalizeSubscriptionAsync(nullptr, &invalid);
        Drain();
        assert(async->resolved && async->text == sync->text && normalizes == 0 && inits == 0);
    }
    State(0);
    std::puts("PASS UTF-8 bounds and embedded NUL rejection");

    Pause init;
    initPause = &init;
    auto old = CoreStart(nullptr, &next);
    auto first = Take();
    auto blocked = Run(first);
    init.Wait();
    assert(!Ok(CoreStart(nullptr, &next)));
    const int beforeReads = reads;
    BusyBoth();
    assert(reads == beforeReads);
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && !g_startPending && g_stopRequested);
    // Sync stop only reserves work. A second async stop joins that same work.
    assert(Ok(CoreStop(nullptr, nullptr)) && stops == 0);
    auto stopping = Take();
    auto stop = CoreStopAsync(nullptr, nullptr);
    assert(!stop->resolved && queue.empty() && !Ok(CoreStart(nullptr, &next)));
    init.Release();
    blocked.join();
    initPause = nullptr;
    assert(stops == 1 && starts == 0 && !running);
    Pause teardown;
    stopPause = &teardown;
    auto stopper = Run(stopping);
    teardown.Wait();
    auto joined = CoreStopAsync(nullptr, nullptr);
    assert(Ok(CoreStop(nullptr, nullptr)) && !stop->resolved && !joined->resolved && queue.empty());
    BusyBoth();
    teardown.Release();
    stopper.join();
    stopPause = nullptr;
    assert(!stop->resolved && !joined->resolved);
    Finish(stopping);
    assert(stop->resolved && joined->resolved && Ok(stop) && Ok(joined));
    State(0);
    auto replacement = CoreStart(nullptr, &next);
    auto second = Take();
    Run(second).join();
    Finish(first);
    assert(old->resolved && !Ok(old) && g_startPending && running);
    BusyBoth();
    Finish(second);
    assert(Ok(replacement));
    State(1);
    const int beforeStop = stops;
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && stops == beforeStop && running);
    assert(Ok(CoreStop(nullptr, nullptr)) && stops == beforeStop && running);
    Drain();
    State(0);
    std::puts("PASS busy status, off-thread sync stop and in-flight async stop joins");

    // Both cancellation-only paths must clear the stop flag without a restart.
    auto pending = CoreStart(nullptr, &next);
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && !g_startPending && !g_stopRequested);
    Drain();
    assert(pending->resolved && !Ok(pending));
    State(0);
    Pause cancelledInit;
    initPause = &cancelledInit;
    auto interrupted = CoreStart(nullptr, &next);
    auto initializing = Take();
    auto initializer = Run(initializing);
    cancelledInit.Wait();
    assert(Ok(CoreCancelStart(nullptr, nullptr)) && g_stopRequested);
    BusyBoth();
    cancelledInit.Release();
    initializer.join();
    initPause = nullptr;
    Finish(initializing);
    assert(interrupted->resolved && !Ok(interrupted));
    State(0);

    // Cancel between execute and complete, then deliver the stale callback last.
    auto late = CoreStart(nullptr, &next);
    auto delayed = Take();
    Run(delayed).join();
    const int beforeCancel = stops;
    assert(running && Ok(CoreCancelStart(nullptr, nullptr)) && stops == beforeCancel);
    Drain();
    State(0);
    auto fresh = CoreStart(nullptr, &next);
    Drain();
    const int afterCancel = stops;
    Finish(delayed);
    assert(late->resolved && !Ok(late) && Ok(fresh) && running && stops == afterCancel);
    State(1);
    stop = CoreStopAsync(nullptr, nullptr);
    Drain();
    assert(Ok(stop));
    State(0);
    std::puts("PASS cancelled queued/active starts recover and stale completion preserves replacement");

    Pause startingPause;
    startPause = &startingPause;
    auto duringStart = CoreStart(nullptr, &next);
    auto starting = Take();
    auto starter = Run(starting);
    startingPause.Wait();
    assert(Ok(CoreStop(nullptr, nullptr)) && !g_startPending);
    stopping = Take();
    stop = CoreStopAsync(nullptr, nullptr);
    BusyBoth();
    assert(!stop->resolved);
    startingPause.Release();
    starter.join();
    startPause = nullptr;
    Finish(starting);
    assert(duringStart->resolved && !Ok(duringStart));
    Run(stopping).join();
    assert(!stop->resolved);
    Finish(stopping);
    assert(Ok(stop));
    State(0);

    // A replacement cannot consume a worker forever behind an abandoned init.
    Pause hung;
    initPause = &hung;
    auto abandoned = CoreStart(nullptr, &next);
    first = Take();
    blocked = Run(first);
    hung.Wait();
    assert(Ok(CoreCancelStart(nullptr, nullptr)));
    auto timed = CoreStart(nullptr, &next);
    second = Take();
    const auto began = std::chrono::steady_clock::now();
    Run(second).join();
    const auto elapsed = std::chrono::steady_clock::now() - began;
    assert(elapsed < std::chrono::seconds(3));
    Finish(second);
    assert(timed->resolved && !Ok(timed) && timed->fields.at("lastError").find("timed out") != std::string::npos);
    BusyBoth();
    hung.Release();
    blocked.join();
    initPause = nullptr;
    Finish(first);
    assert(abandoned->resolved && !Ok(abandoned));
    State(0);
    std::puts("PASS interrupted start/stop recovery and bounded replacement wait");

    // A failed completion queues cleanup instead of calling Go on the JS thread.
    auto failed = CoreStart(nullptr, &next);
    first = Take();
    Run(first).join();
    const int beforeCleanup = stops;
    Finish(first, napi_cancelled);
    assert(!failed->resolved && stops == beforeCleanup);
    second = Take();
    BusyBoth();
    Run(second).join();
    Finish(second);
    assert(failed->resolved && !Ok(failed));
    State(0);
    // Cancellation of the cleanup work must also release lifecycle ownership.
    failed = CoreStart(nullptr, &next);
    first = Take();
    Run(first).join();
    Finish(first, napi_cancelled);
    Finish(Take(), napi_cancelled);
    assert(failed->resolved && !Ok(failed));
    State(1);
    failed = CoreStart(nullptr, &next);
    first = Take();
    Run(first).join();
    Finish(first, napi_cancelled);
    auto cleanup = Take();
    stop = CoreStopAsync(nullptr, nullptr);
    stopping = Take();
    stopper = Run(stopping);
    BusyBoth();
    assert(!stop->resolved);
    Finish(cleanup, napi_cancelled);
    assert(failed->resolved && !Ok(failed));
    stopper.join();
    assert(!stop->resolved);
    Finish(stopping);
    assert(stop->resolved && Ok(stop));
    State(0);

    // Slow readers hold the kernel reader lock, but never the admission mutex.
    Pause readingPause;
    readPause = &readingPause;
    auto reading = CoreStatusAsync(nullptr, nullptr);
    auto query = Take();
    auto reader = Run(query);
    readingPause.Wait();
    assert(Running(CoreStatus(nullptr, nullptr)) == 0);
    auto whileReading = CoreStart(nullptr, &next);
    starting = Take();
    starter = Run(starting);
    const auto limit = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    for (;;) {
        {
            std::lock_guard<std::mutex> lock(g_opMutex);
            if (g_operation == KernelOp::STARTING) { break; }
        }
        assert(std::chrono::steady_clock::now() < limit);
        std::this_thread::yield();
    }
    Busy(CoreStatus(nullptr, nullptr));
    assert(Ok(CoreCancelStart(nullptr, nullptr)));
    readingPause.Release();
    reader.join();
    readPause = nullptr;
    Finish(query);
    assert(reading->resolved && Running(reading) == 0);
    starter.join();
    Finish(starting);
    assert(whileReading->resolved && !Ok(whileReading));
    State(0);
    std::puts("PASS completion cleanup and reader/lifecycle synchronization");

    const int before = frees;
    auto parsed = NormalizeSubscriptionAsync(nullptr, &next);
    assert(!parsed->resolved && frees == before);
    Drain();
    assert(parsed->resolved && parsed->text == NormalizeSubscription(nullptr, &next)->text && frees == before + 2);
    auto invalid = NormalizeSubscriptionAsync(nullptr, nullptr);
    Drain();
    assert(invalid->text == NormalizeSubscription(nullptr, nullptr)->text);

    auto active = CoreStart(nullptr, &next);
    Drain();
    assert(Ok(active));
    for (bool queueFailure : {true, false}) {
        failQueue = queueFailure;
        failCreate = !queueFailure;
        assert(!Ok(CoreStart(nullptr, &next)) && !g_startPending);
        assert(!Ok(CoreStop(nullptr, nullptr)) && running);
        assert(!Ok(CoreStopAsync(nullptr, nullptr)) && running);
        assert(!Ok(CoreStatusAsync(nullptr, nullptr)));
        assert(NormalizeSubscriptionAsync(nullptr, &next)->text == PARSE_FAILED);
        failQueue = failCreate = false;
        State(1);
    }
    auto cancelled = CoreStopAsync(nullptr, nullptr);
    stopping = Take();
    joined = CoreStopAsync(nullptr, nullptr);
    assert(!cancelled->resolved && !joined->resolved);
    Finish(stopping, napi_cancelled);
    assert(cancelled->resolved && !Ok(cancelled) && joined->resolved && !Ok(joined));
    State(1);
    pending = CoreStart(nullptr, &next);
    assert(Ok(CoreStop(nullptr, nullptr)) && !g_startPending);
    Drain();
    Drain();
    assert(pending->resolved && !Ok(pending));
    State(0);
    assert(live == 0 && promises == 0 && queue.empty());
    std::puts("PASS async normalization, create/queue failure and cancelled stop recovery");
}
`;
