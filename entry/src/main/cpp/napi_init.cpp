/*
 * Mihomo kernel NAPI bridge layer.
 *
 * ===========================================================================
 * Kernel provenance & design notes
 * ===========================================================================
 *
 * The kernel libmihomo_core.so is our own cross-compiled stock mihomo
 * (not a third-party TUN/VPN build). Goal: proxy only this application -
 * local SOCKS5/HTTP mixed inbound + ArkWeb applyProxyOverride - so no VPN
 * permission, no TUN, no global traffic takeover.
 *
 * Build (see tools/mihomo/build-ohos.ps1):
 *   Huawei ohos Go toolchain go1.24.5.ohosv1r1 (official Go does not support openharmony)
 *   GOOS=openharmony GOARCH=arm64 CGO_ENABLED=1
 *   Entry point tools/mihomo/cshared_main.go exports the Mihomo* functions.
 *
 * Key check: the produced TLS relocation must be R_AARCH64_TLSDESC
 * (older toolchains emit IE-TLS which the OHOS musl loader rejects on dlopen).
 *
 * ===========================================================================
 * Runtime loading conventions
 * ===========================================================================
 * 1) dlopen with the BARE library name (never an absolute path): OHOS
 *    dynamic-linker namespace isolation rejects bundle-internal .so paths
 *    with "check ns accessible failed".
 * 2) All symbols are dlsym-bound at runtime; the kernel is NOT linked at
 *    compile time - the app starts even if the kernel is missing.
 * 3) Every export returns structured results with readable error strings,
 *    so failures never vanish silently.
 *
 * ===========================================================================
 * Threading model (iter38b)
 * ===========================================================================
 * `loadCore` is the legacy SYNCHRONOUS entry point: it configures
 * SAFE_PATHS/HOME and performs dlopen/dlsym/MihomoVersion on the calling JS
 * thread. `loadCoreAsync` configures the environment on the JS thread, then
 * runs dlopen/dlsym/MihomoVersion on a libuv worker and resolves on JS.
 *
 * Shared state:
 *   - g_loadMutex: one load path at a time (sync + async); one-time environment
 *     setup happens on JS and dlopen/dlsym/version run under it;
 *   - g_coreMutex: guards the CoreHandle (library handle, bound symbols,
 *     libPath, loadError); every reader copies a snapshot under it and then
 *     releases the lock before calling into the kernel;
 *   - g_opMutex: protects admission, generation and lifecycle ownership.
 *     It is never held across init/start/stop. Only start workers may wait
 *     for a previous owner to finish cleaning up the singleton kernel.
 *   - g_kernelMutex: excludes status reads during kernel lifecycle calls.
 * The handle is never cleared after a successful load, so a snapshot taken
 * while it is non-null stays valid for the process lifetime.
 */

#include <string>
#include <dlfcn.h>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <shared_mutex>
#include <utility>
#include <vector>
#include "web_egress_gate.h"

#include "napi/native_api.h"
#include <hilog/log.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "ArkWebMuseMihomo"

// Kernel C ABI (mirrors cshared_main.go exports)
using FnInit = int (*)(const char *configPath);
using FnNoArgInt = int (*)();
using FnStr = char *(*)();
using FnFree = void (*)(char *);
using FnNormalize = char *(*)(const char *);

namespace {

struct CoreHandle {
    void *handle = nullptr;
    FnInit fnInit = nullptr;
    FnNoArgInt fnStart = nullptr;
    FnNoArgInt fnStop = nullptr;
    FnNoArgInt fnIsRunning = nullptr;
    FnStr fnVersion = nullptr;
    FnStr fnLastError = nullptr;
    FnFree fnFree = nullptr;
    FnNormalize fnNormalize = nullptr;
    std::string loadError;
    std::string libPath;
    std::string version;
};

CoreHandle g_core;
/** Serializes load paths (sync + async): environment setup/dlopen/dlsym/version. */
std::mutex g_loadMutex;
/** SAFE_PATHS/HOME are configured once on the JS thread before async load. */
bool g_environmentConfigured = false;
/** Guards g_core: handle, bound symbols, libPath, loadError. */
std::mutex g_coreMutex;
enum class KernelOp { IDLE, STARTING, STOPPING };
std::mutex g_opMutex;
std::condition_variable g_opChanged;
KernelOp g_operation = KernelOp::IDLE;
uint64_t g_startGeneration = 0;
bool g_startPending = false;
bool g_stopRequested = false;
bool g_startEntered = false;
unsigned g_stopQueuedCount = 0;
struct StopWaiter {
    napi_threadsafe_function dispatch = nullptr;
    napi_deferred deferred = nullptr;
};
std::vector<StopWaiter> g_stopWaiters;
std::shared_timed_mutex g_kernelMutex;

/** Consistent copy of the bound kernel symbols (taken under g_coreMutex). */
struct CoreSnapshot {
    void *handle = nullptr;
    FnInit fnInit = nullptr;
    FnNoArgInt fnStart = nullptr;
    FnNoArgInt fnStop = nullptr;
    FnNoArgInt fnIsRunning = nullptr;
    FnStr fnVersion = nullptr;
    FnStr fnLastError = nullptr;
    FnFree fnFree = nullptr;
    FnNormalize fnNormalize = nullptr;
    std::string libPath;
    std::string version;
};

CoreSnapshot SnapshotCore() {
    std::lock_guard<std::mutex> lock(g_coreMutex);
    CoreSnapshot snapshot;
    snapshot.handle = g_core.handle;
    snapshot.fnInit = g_core.fnInit;
    snapshot.fnStart = g_core.fnStart;
    snapshot.fnStop = g_core.fnStop;
    snapshot.fnIsRunning = g_core.fnIsRunning;
    snapshot.fnVersion = g_core.fnVersion;
    snapshot.fnLastError = g_core.fnLastError;
    snapshot.fnFree = g_core.fnFree;
    snapshot.fnNormalize = g_core.fnNormalize;
    snapshot.libPath = g_core.libPath;
    snapshot.version = g_core.version;
    return snapshot;
}

constexpr size_t MAX_NAPI_STRING_BYTES = 8 * 1024 * 1024;

bool GetStringArg(napi_env env, napi_value value, std::string &out) {
    out.clear();
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok ||
        len == 0 || len > MAX_NAPI_STRING_BYTES) {
        return false;
    }
    out.resize(len + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &copied) != napi_ok ||
        copied != len) {
        out.clear();
        return false;
    }
    if (copied == 0 || copied > MAX_NAPI_STRING_BYTES ||
        std::memchr(out.data(), '\0', copied) != nullptr) {
        out.clear();
        return false;
    }
    out.resize(copied);
    return true;
}

napi_value MakeString(napi_env env, const std::string &s) {
    napi_value v = nullptr;
    if (napi_create_string_utf8(env, s.c_str(), s.size(), &v) != napi_ok) {
        return nullptr;
    }
    return v;
}

struct ResultBuilder {
    napi_env env;
    napi_value obj = nullptr;
    bool ok = true;
    explicit ResultBuilder(napi_env e) : env(e) {
        ok = napi_create_object(env, &obj) == napi_ok;
    }
    void SetBool(const char *k, bool v) {
        if (!ok) return;
        napi_value n = nullptr;
        ok = napi_get_boolean(env, v, &n) == napi_ok &&
            napi_set_named_property(env, obj, k, n) == napi_ok;
    }
    void SetInt(const char *k, int32_t v) {
        if (!ok) return;
        napi_value n = nullptr;
        ok = napi_create_int32(env, v, &n) == napi_ok &&
            napi_set_named_property(env, obj, k, n) == napi_ok;
    }
    void SetStr(const char *k, const std::string &v) {
        if (!ok) return;
        napi_value n = MakeString(env, v);
        ok = n != nullptr && napi_set_named_property(env, obj, k, n) == napi_ok;
    }
    napi_value Value() const { return ok ? obj : nullptr; }
};

bool ResolveDeferred(napi_env env, napi_deferred deferred, napi_value value)
{
    if (deferred == nullptr || value == nullptr) {
        return false;
    }
    return napi_resolve_deferred(env, deferred, value) == napi_ok;
}

void DeleteAsyncWork(napi_env env, napi_async_work work)
{
    if (work != nullptr && napi_delete_async_work(env, work) != napi_ok) {
        OH_LOG_WARN(LOG_APP, "failed to delete native async work");
    }
}

/**
 * Read a kernel-returned string and free it immediately.
 * The kernel returns a freshly allocated CString on every call
 * (see cshared_main.go C.CString); skipping the free leaks memory,
 * so this helper always takes ownership.
 */
std::string TakeString(FnStr fn, FnFree freeFn) {
    if (fn == nullptr) {
        return std::string();
    }
    char *p = fn();
    if (p == nullptr) {
        return std::string();
    }
    std::string s(p);
    if (freeFn != nullptr) {
        freeFn(p);
    }
    return s;
}

/** Plain-data outcome of one load attempt (safe to hand to a worker thread). */
struct LoadOutcome {
    bool ok = false;
    bool alreadyLoaded = false;
    std::string path;
    std::string version;
    std::string error;
    int symbols = 0;
};

bool PrepareCoreEnvironment(const std::string &safeDir, std::string &error) {
    std::lock_guard<std::mutex> loadLock(g_loadMutex);
    if (g_environmentConfigured) {
        return true;
    }
    if (safeDir.empty()) {
        // Keep the legacy no-safeDir behavior, but do not let a worker thread
        // mutate the process environment later in the load path.
        OH_LOG_WARN(LOG_APP, "LoadCore missing safeDir, rule-set path validation may fail");
        return true;
    }
    if (setenv("SAFE_PATHS", safeDir.c_str(), 1) != 0) {
        error = "failed to set SAFE_PATHS";
        return false;
    }
    if (setenv("HOME", safeDir.c_str(), 1) != 0) {
        error = "failed to set HOME";
        return false;
    }
    g_environmentConfigured = true;
    OH_LOG_INFO(LOG_APP, "pre-dlopen SAFE_PATHS=%{public}s", safeDir.c_str());
    return true;
}

/**
 * Load the kernel. Runs on the caller's thread; `loadCoreAsync` invokes the
 * exact same function from a libuv worker thread, so NOTHING here may touch
 * a napi_env / napi_value.
 *
 * ===========================================================================
 * SAFE_PATHS must be set BEFORE dlopen (hard-won lesson)
 * ===========================================================================
 * In mihomo's constant/path.go, safePaths is read once during package init:
 *
 *     var defaultPath = initDefaultPath()
 *     func initDefaultPath() *path {
 *         for _, safePath := range filepath.SplitList(os.Getenv("SAFE_PATHS")) { ... }
 *     }
 *
 * Go package-level variable initialization and init() all run at dlopen
 * time. Calling setenv later (e.g. inside MihomoInit) is too late - the
 * kernel has already read an empty value and validation fails with
 * "path is not subpath of home directory or SAFE_PATHS".
 *
 * Conclusion: setenv MUST happen before dlopen. That is why this function
 * resolves the app directory first and loads afterwards.
 */
void PerformLoad(const std::string &bundleCodeDir, const std::string &safeDir,
                 LoadOutcome &out) {
    (void)bundleCodeDir;
    // One loader at a time: two concurrent loads would both dlopen and race
    // on the single CoreHandle.
    std::lock_guard<std::mutex> loadLock(g_loadMutex);
    FnStr existingVersion = nullptr;
    FnFree existingFree = nullptr;
    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        if (g_core.handle != nullptr) {
            out.ok = true;
            out.alreadyLoaded = true;
            out.path = g_core.libPath;
            existingVersion = g_core.fnVersion;
            existingFree = g_core.fnFree;
        }
    }
    if (out.alreadyLoaded) {
        // Repeated calls return the first result without re-dlopening.
        out.version = TakeString(existingVersion, existingFree);
        return;
    }

    // SAFE_PATHS/HOME are prepared once by the JS-thread entry point before
    // this worker is queued. No worker-thread setenv/unsetenv is permitted.
    (void)safeDir;

    // Bare library name load is the normal path. Test modules can run in a
    // separate linker namespace, though, where the sibling HAP library is not
    // on the bare-name search path. In that case use the caller-provided
    // bundleCodeDir as a bounded fallback. The production path remains the
    // bare name and never depends on a guessed absolute location.
    const char *libName = "libmihomo_core.so";
    std::vector<std::string> loadCandidates;
    loadCandidates.emplace_back(libName);
    if (!bundleCodeDir.empty()) {
        loadCandidates.emplace_back(bundleCodeDir + "/libs/arm64-v8a/libmihomo_core.so");
        loadCandidates.emplace_back(bundleCodeDir + "/libs/x86_64/libmihomo_core.so");
        loadCandidates.emplace_back(bundleCodeDir + "/libmihomo_core.so");
    }
    const auto began = std::chrono::steady_clock::now();

    void *h = nullptr;
    std::string loadedPath;
    std::string lastDlopenError;
    for (const std::string &candidate : loadCandidates) {
        dlerror();
        h = dlopen(candidate.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (h != nullptr) {
            loadedPath = candidate;
            break;
        }
        const char *candidateError = dlerror();
        lastDlopenError = candidateError ? std::string(candidateError)
                                         : std::string("dlopen returned nullptr");
    }
    if (h == nullptr) {
        out.path = libName;
        out.error = lastDlopenError.empty() ? std::string("dlopen returned nullptr")
                                            : lastDlopenError;
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        OH_LOG_ERROR(LOG_APP, "dlopen(%{public}s) failed: %{public}s", libName,
                     out.error.c_str());
        return;
    }

    // Bind every symbol into LOCALS first: the global handle is published in
    // one step below, so a concurrent reader can never observe a half-bound
    // CoreHandle.
    FnInit fnInit = reinterpret_cast<FnInit>(dlsym(h, "MihomoInit"));
    FnNoArgInt fnStart = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStart"));
    FnNoArgInt fnStop = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStop"));
    FnNoArgInt fnIsRunning = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoIsRunning"));
    FnStr fnVersion = reinterpret_cast<FnStr>(dlsym(h, "MihomoVersion"));
    FnStr fnLastError = reinterpret_cast<FnStr>(dlsym(h, "MihomoLastError"));
    FnFree fnFree = reinterpret_cast<FnFree>(dlsym(h, "MihomoFree"));
    FnNormalize fnNormalize = reinterpret_cast<FnNormalize>(dlsym(h, "MihomoNormalizeSubscription"));

    bool hasCore = (fnInit != nullptr) && (fnStart != nullptr) && (fnStop != nullptr);
    int symbols = (fnInit ? 1 : 0) + (fnStart ? 1 : 0) + (fnStop ? 1 : 0) +
                  (fnIsRunning ? 1 : 0) + (fnVersion ? 1 : 0) +
                  (fnLastError ? 1 : 0) + (fnFree ? 1 : 0);

    std::string version = TakeString(fnVersion, fnFree);
    if (!hasCore) {
        // [KEY] Roll the failed load back completely. Leaving the handle set
        // made every RETRY return {ok:true, note:"already_loaded"} even
        // though the kernel symbols were never bound.
        dlclose(h);
        out.path = libName;
        out.version = version;
        out.symbols = symbols;
        out.error = "dlopen ok but missing key symbols MihomoInit/MihomoStart/MihomoStop";
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        OH_LOG_ERROR(LOG_APP, "dlopen ok but kernel symbols missing path=%{public}s",
                     loadedPath.c_str());
        return;
    }

    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        g_core.handle = h;
        g_core.fnInit = fnInit;
        g_core.fnStart = fnStart;
        g_core.fnStop = fnStop;
        g_core.fnIsRunning = fnIsRunning;
        g_core.fnVersion = fnVersion;
        g_core.fnLastError = fnLastError;
        g_core.fnFree = fnFree;
        g_core.fnNormalize = fnNormalize;
        g_core.libPath = loadedPath;
        g_core.version = version;
        g_core.loadError.clear();
    }

    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP,
                "dlopen ok path=%{public}s version=%{public}s hasCore=%{public}d "
                "symbols=%{public}d durationMs=%{public}lld",
                 loadedPath.c_str(), version.c_str(), static_cast<int>(hasCore), symbols,
                static_cast<long long>(elapsed));

    out.ok = true;
    out.path = loadedPath;
    out.version = version;
    out.symbols = symbols;
}

/** Serialize one LoadOutcome into the structured NAPI result object. */
napi_value BuildLoadResult(napi_env env, const LoadOutcome &out) {
    ResultBuilder r(env);
    r.SetBool("ok", out.ok);
    r.SetStr("path", out.path);
    r.SetStr("version", out.version);
    if (out.alreadyLoaded) {
        r.SetStr("note", std::string("already_loaded"));
    } else {
        r.SetInt("symbols", out.symbols);
    }
    if (!out.ok) {
        r.SetStr("error", out.error);
    }
    return r.Value();
}

/** JS THREAD: synchronous load (legacy entry point, kept for tests). */
napi_value LoadCore(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }

    ResultBuilder r(env);
    std::string dir;
    if (argc < 1 || !GetStringArg(env, args[0], dir)) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("missing bundleCodeDir argument"));
        return r.Value();
    }
    // args[1] is the app private directory (filesDir); absent is tolerated
    // for parity with the historical signature, but logged as a warning by
    // PerformLoad.
    std::string safeDir;
    if (argc >= 2) {
        GetStringArg(env, args[1], safeDir);
    }

    LoadOutcome out;
    if (!PrepareCoreEnvironment(safeDir, out.error)) {
        return BuildLoadResult(env, out);
    }
    PerformLoad(dir, safeDir, out);
    return BuildLoadResult(env, out);
}

struct LoadWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string bundleCodeDir;
    std::string safeDir;
    LoadOutcome outcome;
};

// Runs on a libuv worker thread. No NAPI values may be accessed here.
void ExecuteLoad(napi_env, void *data) {
    auto *load = static_cast<LoadWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    PerformLoad(load->bundleCodeDir, load->safeDir, load->outcome);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP,
                "loadCoreAsync worker ok=%{public}d already=%{public}d durationMs=%{public}lld",
                static_cast<int>(load->outcome.ok),
                static_cast<int>(load->outcome.alreadyLoaded),
                static_cast<long long>(elapsed));
}

// Runs on the JS thread once the worker finished (success OR error path).
void CompleteLoad(napi_env env, napi_status status, void *data) {
    std::unique_ptr<LoadWork> load(static_cast<LoadWork *>(data));
    if (status != napi_ok) {
        load->outcome.ok = false;
        load->outcome.alreadyLoaded = false;
        load->outcome.error = "core load task did not complete";
    }
    napi_value result = BuildLoadResult(env, load->outcome);
    if (load->deferred != nullptr) {
        ResolveDeferred(env, load->deferred, result);
    }
    // Zero leaks on BOTH paths: every queued async work is deleted here.
    if (load->work != nullptr) {
        DeleteAsyncWork(env, load->work);
        load->work = nullptr;
    }
}

/**
 * JS-THREAD ENTRY: asynchronous single-flight-friendly load.
 *
 * SAFE_PATHS/HOME are prepared on the JS thread before ExecuteLoad is queued.
 * dlopen/dlsym/MihomoVersion execute on a libuv worker, so the ArkUI main JS
 * thread is never blocked by the 68 MB kernel load. An already-loaded kernel
 * resolves immediately on JS without touching dlopen again.
 */
napi_value LoadCoreAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }

    auto load = std::make_unique<LoadWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &load->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create core load promise");
        return nullptr;
    }

    std::string dir;
    if (argc == 0 || !GetStringArg(env, args[0], dir)) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", std::string("missing bundleCodeDir argument"));
        ResolveDeferred(env, load->deferred, result.Value());
        return promise;
    }
    std::string safeDir;
    if (argc >= 2) {
        GetStringArg(env, args[1], safeDir);
    }

    std::string environmentError;
    if (!PrepareCoreEnvironment(safeDir, environmentError)) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", environmentError);
        ResolveDeferred(env, load->deferred, result.Value());
        return promise;
    }

    // Fast path: already loaded -> resolve immediately, never re-dlopen.
    bool alreadyLoaded = false;
    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        alreadyLoaded = g_core.handle != nullptr;
    }
    if (alreadyLoaded) {
        LoadOutcome loaded;
        PerformLoad(dir, safeDir, loaded);
        ResolveDeferred(env, load->deferred, BuildLoadResult(env, loaded));
        return promise;
    }

    load->bundleCodeDir = dir;
    load->safeDir = safeDir;
    napi_value resource = MakeString(env, "MihomoCoreLoad");
    napi_status queued = napi_create_async_work(env, nullptr, resource,
        ExecuteLoad, CompleteLoad, load.get(), &load->work);
    if (queued == napi_ok) {
        queued = napi_queue_async_work(env, load->work);
    }
    if (queued == napi_ok) {
        load.release();
        return promise;
    }
    if (load->work != nullptr) {
        DeleteAsyncWork(env, load->work);
        load->work = nullptr;
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", std::string("failed to schedule core load task"));
    ResolveDeferred(env, load->deferred, result.Value());
    return promise;
}

struct StartWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    uint64_t generation = 0;
    /** Bound symbols captured on the JS thread when the work was queued. */
    CoreSnapshot core;
    std::string configPath;
    std::string error;
    int ret = -1;
    bool waitTimedOut = false;
};

// All *Locked helpers run under g_opMutex. A later start resets the stop
// flag, so the flag alone can never identify an abandoned worker.
bool CurrentStartLocked(uint64_t generation) {
    return g_startPending && !g_stopRequested && generation == g_startGeneration;
}

bool CurrentStart(uint64_t generation) {
    std::lock_guard<std::mutex> lock(g_opMutex);
    return CurrentStartLocked(generation);
}

bool AdmitStart(StartWork &startup) {
    std::lock_guard<std::mutex> lock(g_opMutex);
    if (g_startPending || g_stopQueuedCount > 0 || g_operation == KernelOp::STOPPING) {
        return false;
    }
    startup.generation = ++g_startGeneration;
    g_startPending = true;
    g_startEntered = false;
    g_stopRequested = false;
    return true;
}

void AbandonStartLocked() {
    if (g_startPending) {
        g_stopRequested = true;
        g_startPending = false;
        g_opChanged.notify_all();
    }
}

void ReleaseOperationLocked() {
    g_operation = KernelOp::IDLE;
    if (!g_startPending && g_stopQueuedCount == 0) {
        g_stopRequested = false;
    }
    g_opChanged.notify_all();
}

int PerformStop(const CoreSnapshot &core) {
    int ret;
    {
        std::lock_guard<std::shared_timed_mutex> kernelLock(g_kernelMutex);
        ret = core.fnStop();
    }
    OH_LOG_INFO(LOG_APP, "MihomoStop ret=%{public}d", ret);
    return ret;
}

// This callback runs on a worker thread. No NAPI values may be accessed here.
void ExecuteStart(napi_env, void *data) {
    auto *startup = static_cast<StartWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    const uint64_t generation = startup->generation;
    {
        std::unique_lock<std::mutex> lock(g_opMutex);
        const bool ready = g_opChanged.wait_for(lock, std::chrono::milliseconds(1000), [generation] {
            return g_operation == KernelOp::IDLE || !CurrentStartLocked(generation);
        });
        if (!ready) {
            if (CurrentStartLocked(generation)) {
                g_startPending = false;
                startup->waitTimedOut = true;
                startup->error = "kernel startup wait timed out";
                if (g_stopQueuedCount == 0) {
                    g_stopRequested = false;
                }
                g_opChanged.notify_all();
            }
            return;
        }
        if (!CurrentStartLocked(generation)) {
            return;
        }
        g_operation = KernelOp::STARTING;
        g_startEntered = true;
    }
    std::unique_lock<std::shared_timed_mutex> kernelLock(g_kernelMutex);
    if (CurrentStart(generation)) {
        startup->ret = startup->core.fnInit(startup->configPath.c_str());
        if (startup->ret == 0 && CurrentStart(generation)) {
            startup->ret = startup->core.fnStart();
        }
        if (CurrentStart(generation)) {
            startup->error = TakeString(startup->core.fnLastError, startup->core.fnFree);
        }
    }
    // Hand off cleanup atomically. While STARTING, only this worker can
    // stop the kernel. Once IDLE, a cancellation owns the stop instead.
    std::unique_lock<std::mutex> lock(g_opMutex);
    if (!CurrentStartLocked(generation)) {
        lock.unlock();
        startup->core.fnStop();
        startup->ret = -1;
        startup->error = "proxy startup cancelled";
        lock.lock();
    }
    kernelLock.unlock();
    ReleaseOperationLocked();
    lock.unlock();
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP, "Mihomo startup worker ret=%{public}d durationMs=%{public}lld",
                startup->ret, static_cast<long long>(elapsed));
}

void ResolveStart(napi_env env, StartWork &startup) {
    ResultBuilder result(env);
    result.SetBool("ok", startup.ret == 0);
    result.SetInt("ret", startup.ret);
    result.SetStr("lastError", startup.error);
    ResolveDeferred(env, startup.deferred, result.Value());
}

void ExecuteStartCleanup(napi_env, void *data) {
    auto *startup = static_cast<StartWork *>(data);
    PerformStop(startup->core);
}

void CompleteStartCleanup(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StartWork> startup(static_cast<StartWork *>(data));
    if (status != napi_ok) {
        startup->error = "proxy startup cleanup task did not complete";
    }
    // Retain cleanup ownership until completion, including work cancelled
    // before Execute. No later lifecycle owner can be released by this callback.
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        ReleaseOperationLocked();
    }
    ResolveStart(env, *startup);
    if (startup->work != nullptr) {
        DeleteAsyncWork(env, startup->work);
    }
}

void CompleteStart(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StartWork> startup(static_cast<StartWork *>(data));
    bool cleanup = false;
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (!CurrentStartLocked(startup->generation)) {
            // A cancellation/timeout already invalidated this generation.
            if (!startup->waitTimedOut) {
                startup->ret = -1;
                startup->error = "proxy startup cancelled";
            }
            if (startup->generation == g_startGeneration && !g_startPending &&
                g_operation == KernelOp::IDLE && g_stopQueuedCount == 0) {
                g_stopRequested = false;
            }
        } else {
            g_startPending = false;
            if (status != napi_ok) {
                startup->ret = -1;
                startup->error = "proxy startup task did not complete";
                if (g_startEntered) {
                    g_operation = KernelOp::STOPPING;
                    cleanup = true;
                }
            }
        }
        g_opChanged.notify_all();
    }
    if (startup->work != nullptr) {
        DeleteAsyncWork(env, startup->work);
        startup->work = nullptr;
    }
    if (cleanup) {
        napi_value resource = MakeString(env, "MihomoStartCleanup");
        napi_status queued = napi_create_async_work(env, nullptr, resource,
            ExecuteStartCleanup, CompleteStartCleanup, startup.get(), &startup->work);
        if (queued == napi_ok) {
            queued = napi_queue_async_work(env, startup->work);
        }
        if (queued == napi_ok) {
            startup.release();
            return;
        }
        if (startup->work != nullptr) {
            DeleteAsyncWork(env, startup->work);
            startup->work = nullptr;
        }
        {
            std::lock_guard<std::mutex> lock(g_opMutex);
            ReleaseOperationLocked();
        }
        startup->error = "failed to schedule proxy startup cleanup";
    }
    ResolveStart(env, *startup);
    if (startup->work != nullptr) {
        DeleteAsyncWork(env, startup->work);
    }
}

/** Parse and start on the worker pool; resolve the result on the JS thread. */
napi_value CoreStart(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }
    auto startup = std::make_unique<StartWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &startup->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create proxy startup promise");
        return nullptr;
    }
    const CoreSnapshot core = SnapshotCore();
    startup->core = core;
    std::string error;
    if (!core.handle || !core.fnInit || !core.fnStart || !core.fnStop) {
        error = "kernel not loaded";
    } else if (argc == 0 || !GetStringArg(env, args[0], startup->configPath)) {
        error = "missing config file path";
    } else if (!AdmitStart(*startup)) {
        error = "proxy kernel is starting";
    } else {
        napi_value resource = MakeString(env, "MihomoStartup");
        napi_status queued = napi_create_async_work(env, nullptr, resource,
            ExecuteStart, CompleteStart, startup.get(), &startup->work);
        if (queued == napi_ok) {
            queued = napi_queue_async_work(env, startup->work);
        }
        if (queued == napi_ok) {
            startup.release();
            return promise;
        }
        if (startup->work != nullptr) { DeleteAsyncWork(env, startup->work); }
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (CurrentStartLocked(startup->generation)) {
            AbandonStartLocked();
            if (g_operation == KernelOp::IDLE && g_stopQueuedCount == 0) {
                g_stopRequested = false;
            }
        }
        error = "failed to schedule proxy startup task";
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", error);
    ResolveDeferred(env, startup->deferred, result.Value());
    return promise;
}

napi_value BuildStopResult(napi_env env, int ret, const std::string &error = {}) {
    ResultBuilder r(env);
    r.SetBool("ok", error.empty() && ret == 0);
    if (error.empty()) {
        r.SetInt("ret", ret);
    } else {
        r.SetStr("error", error);
    }
    return r.Value();
}

struct StopWaiterResolution {
    napi_deferred deferred = nullptr;
    int ret = 0;
    std::string error;
};

void ResolveStopWaiter(napi_env env, napi_value, void *, void *data)
{
    std::unique_ptr<StopWaiterResolution> resolution(static_cast<StopWaiterResolution *>(data));
    if (env == nullptr || resolution == nullptr || resolution->deferred == nullptr) {
        return;
    }
    napi_value result = BuildStopResult(env, resolution->ret, resolution->error);
    ResolveDeferred(env, resolution->deferred, result);
}

void ReleaseStopDispatch(napi_threadsafe_function dispatch,
    napi_threadsafe_function_release_mode mode)
{
    if (dispatch != nullptr && napi_release_threadsafe_function(dispatch, mode) != napi_ok) {
        OH_LOG_WARN(LOG_APP, "failed to release stop waiter dispatch");
    }
}

struct StatusOutcome {
    int running = 0;
    std::string lastError;
    std::string error;
    bool busy = false;
};

StatusOutcome ReadStatus(const CoreSnapshot &core) {
    StatusOutcome out;
    if (!core.handle) {
        out.error = "kernel not loaded";
        return out;
    }
    // Never enter the Go status functions during a transition, including
    // the gap between a successful worker and its JS completion.
    std::unique_lock<std::mutex> lock(g_opMutex);
    if (g_startPending || g_stopRequested || g_operation != KernelOp::IDLE) {
        out.busy = true;
        out.error = "kernel lifecycle operation in progress";
        return out;
    }
    std::shared_lock<std::shared_timed_mutex> kernelLock(g_kernelMutex, std::try_to_lock);
    lock.unlock();
    if (!kernelLock.owns_lock()) {
        out.busy = true;
        out.error = "kernel status busy";
        return out;
    }
    out.running = core.fnIsRunning ? core.fnIsRunning() : -1;
    out.lastError = TakeString(core.fnLastError, core.fnFree);
    return out;
}

napi_value BuildStatusResult(napi_env env, const CoreSnapshot &core, const StatusOutcome &out) {
    ResultBuilder r(env);
    if (!out.error.empty()) {
        r.SetBool("ok", false);
        if (out.busy) {
            r.SetBool("busy", true);
        }
        r.SetStr("error", out.error);
        return r.Value();
    }
    r.SetBool("ok", true);
    r.SetInt("running", out.running);
    r.SetStr("version", core.version);
    r.SetStr("lastError", out.lastError);
    r.SetStr("path", core.libPath);
    return r.Value();
}

napi_value CoreStatus(napi_env env, napi_callback_info) {
    const CoreSnapshot core = SnapshotCore();
    return BuildStatusResult(env, core, ReadStatus(core));
}

std::string SubscriptionInput(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value arg = nullptr;
    if (napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr) != napi_ok) {
        return {};
    }
    std::string input;
    if (argc == 0 || !GetStringArg(env, arg, input)) {
        return {};
    }
    return input;
}

constexpr const char *PARSE_FAILED = "{\"ok\":false,\"error\":\"subscription parse failed\",\"providers\":[]}";

std::string PerformNormalize(const CoreSnapshot &core, const std::string &input) {
    if (!core.fnNormalize || input.empty()) {
        return "{\"ok\":false,\"error\":\"subscription parser not ready\",\"providers\":[]}";
    }
    char *output = core.fnNormalize(input.c_str());
    std::string result = output ? output : PARSE_FAILED;
    if (output && core.fnFree) { core.fnFree(output); }
    return result;
}

napi_value NormalizeSubscription(napi_env env, napi_callback_info info) {
    return MakeString(env, PerformNormalize(SnapshotCore(), SubscriptionInput(env, info)));
}

enum class Task { STOP, STATUS, NORMALIZE };
constexpr int STOP_OPERATION_WAIT_TIMEOUT_MS = 10000;

struct CoreWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    CoreSnapshot core;
    Task task;
    int ret = 0;
    bool stopReserved = false;
    StatusOutcome status;
    std::string input;
    std::string output;
};

void ExecuteCoreWork(napi_env, void *data) {
    auto &job = *static_cast<CoreWork *>(data);
    switch (job.task) {
        case Task::STOP: {
            {
                std::unique_lock<std::mutex> lock(g_opMutex);
                if (!g_opChanged.wait_for(lock,
                    std::chrono::milliseconds(STOP_OPERATION_WAIT_TIMEOUT_MS),
                    [] { return g_operation == KernelOp::IDLE; })) {
                    job.status.error = "kernel stop wait timed out";
                    break;
                }
                g_operation = KernelOp::STOPPING;
            }
            {
                std::lock_guard<std::shared_timed_mutex> kernelLock(g_kernelMutex);
                job.ret = job.core.fnStop();
            }
            {
                std::lock_guard<std::mutex> lock(g_opMutex);
                g_operation = KernelOp::IDLE;
                g_opChanged.notify_all();
            }
            break;
        }
        case Task::STATUS:
            job.status = ReadStatus(job.core);
            break;
        case Task::NORMALIZE:
            job.output = PerformNormalize(job.core, job.input);
            break;
    }
}

void CompleteCoreWork(napi_env env, napi_status status, void *data) {
    std::unique_ptr<CoreWork> job(static_cast<CoreWork *>(data));
    const bool ownsStop = job->task == Task::STOP && job->stopReserved;
    if (job->stopReserved) {
        // A cancelled work item may complete without ever entering Execute.
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (g_stopQueuedCount > 0) {
            --g_stopQueuedCount;
        }
        job->stopReserved = false;
        if (!g_startPending && g_operation == KernelOp::IDLE && g_stopQueuedCount == 0) {
            g_stopRequested = false;
        }
        g_opChanged.notify_all();
    }
    if (status != napi_ok) {
        job->status.error = "native core task did not complete";
        job->output = PARSE_FAILED;
    }
    napi_value result = nullptr;
    switch (job->task) {
        case Task::STOP:
            result = BuildStopResult(env, job->ret, job->status.error);
            {
                std::vector<StopWaiter> waiters;
                if (ownsStop) {
                    std::lock_guard<std::mutex> lock(g_opMutex);
                    waiters.swap(g_stopWaiters);
                }
                ResolveDeferred(env, job->deferred, result);
                for (const StopWaiter &waiter : waiters) {
                    StopWaiterResolution *resolution = nullptr;
                    try {
                        resolution = new StopWaiterResolution{
                            waiter.deferred, job->ret, job->status.error};
                    } catch (const std::bad_alloc &) {
                        resolution = nullptr;
                    }
                    if (resolution == nullptr) {
                        ReleaseStopDispatch(waiter.dispatch, napi_tsfn_abort);
                        continue;
                    }
                    const napi_status dispatched = napi_call_threadsafe_function(
                        waiter.dispatch, resolution, napi_tsfn_nonblocking);
                    if (dispatched != napi_ok) {
                        delete resolution;
                        ReleaseStopDispatch(waiter.dispatch, napi_tsfn_abort);
                    } else {
                        ReleaseStopDispatch(waiter.dispatch, napi_tsfn_release);
                    }
                }
            }
            break;
        case Task::STATUS:
            result = BuildStatusResult(env, job->core, job->status);
            break;
        case Task::NORMALIZE:
            result = MakeString(env, job->output);
            break;
    }
    if (job->task != Task::STOP) {
        ResolveDeferred(env, job->deferred, result);
    }
    DeleteAsyncWork(env, job->work);
}

napi_value QueueCoreWork(napi_env env, Task task, const char *name, std::string input = {},
    bool *wasQueued = nullptr) {
    if (wasQueued != nullptr) {
        *wasQueued = false;
    }
    auto job = std::make_unique<CoreWork>();
    job->core = SnapshotCore();
    job->task = task;
    job->input = std::move(input);
    napi_value promise = nullptr;
    if (napi_create_promise(env, &job->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create native core promise");
        return nullptr;
    }
    if (task == Task::STOP && (!job->core.handle || !job->core.fnStop)) {
        if (wasQueued != nullptr) {
            *wasQueued = true;
        }
        CompleteCoreWork(env, napi_ok, job.release());
        return promise;
    }
    napi_status queued = napi_create_async_work(env, nullptr, MakeString(env, name),
        ExecuteCoreWork, CompleteCoreWork, job.get(), &job->work);
    if (task == Task::STOP) {
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (g_stopQueuedCount > 0) {
            napi_value resource = MakeString(env, "MihomoStopWaiter");
            napi_threadsafe_function dispatch = nullptr;
            if (resource == nullptr || napi_create_threadsafe_function(env, nullptr, nullptr,
                resource, 1, 1, nullptr, nullptr, nullptr, ResolveStopWaiter, &dispatch) != napi_ok) {
                job->status.error = "failed to create stop waiter dispatch";
            } else {
                try {
                    g_stopWaiters.push_back({dispatch, job->deferred});
                } catch (const std::bad_alloc &) {
                    ReleaseStopDispatch(dispatch, napi_tsfn_abort);
                    job->status.error = "failed to queue stop waiter";
                    dispatch = nullptr;
                }
                if (dispatch != nullptr) {
                    job->deferred = nullptr;
                    DeleteAsyncWork(env, job->work);
                    job->work = nullptr;
                    if (wasQueued != nullptr) {
                        *wasQueued = true;
                    }
                    return promise;
                }
            }
            queued = napi_generic_failure;
        } else if (queued == napi_ok) {
            ++g_stopQueuedCount;
            g_stopRequested = true;
            AbandonStartLocked();
            job->stopReserved = true;
            queued = napi_queue_async_work(env, job->work);
            if (queued == napi_ok) {
                if (wasQueued != nullptr) {
                    *wasQueued = true;
                }
                job.release();
                return promise;
            }
            --g_stopQueuedCount;
            job->stopReserved = false;
            if (!g_startPending && g_operation == KernelOp::IDLE && g_stopQueuedCount == 0) {
                g_stopRequested = false;
            }
            g_opChanged.notify_all();
        }
    } else if (queued == napi_ok) {
        queued = napi_queue_async_work(env, job->work);
        if (queued == napi_ok) {
            if (wasQueued != nullptr) {
                *wasQueued = true;
            }
            job.release();
            return promise;
        }
    }
    CompleteCoreWork(env, queued, job.release());
    return promise;
}

napi_value CoreCancelStart(napi_env env, napi_callback_info) {
    bool needsStop = false;
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        needsStop = g_operation == KernelOp::IDLE && g_startPending && g_startEntered;
        AbandonStartLocked();
        if (!needsStop && g_operation == KernelOp::IDLE && g_stopQueuedCount == 0) {
            g_stopRequested = false;
        }
        g_opChanged.notify_all();
    }
    if (needsStop) {
        bool queued = false;
        QueueCoreWork(env, Task::STOP, "MihomoCancelStop", {}, &queued);
        return BuildStopResult(env, queued ? 0 : -1,
            queued ? std::string() : "failed to schedule proxy stop");
    }
    return BuildStopResult(env, 0);
}

napi_value CoreStop(napi_env env, napi_callback_info) {
    const CoreSnapshot core = SnapshotCore();
    if (!core.handle || !core.fnStop) {
        return BuildStopResult(env, 0);
    }
    bool queued = false;
    QueueCoreWork(env, Task::STOP, "MihomoStop", {}, &queued);
    return BuildStopResult(env, queued ? 0 : -1,
        queued ? std::string() : "failed to schedule proxy stop");
}

napi_value CoreStopAsync(napi_env env, napi_callback_info) {
    return QueueCoreWork(env, Task::STOP, "MihomoStop");
}

napi_value CoreStatusAsync(napi_env env, napi_callback_info) {
    return QueueCoreWork(env, Task::STATUS, "MihomoStatus");
}

napi_value NormalizeSubscriptionAsync(napi_env env, napi_callback_info info) {
    return QueueCoreWork(env, Task::NORMALIZE, "MihomoNormalizeSubscription", SubscriptionInput(env, info));
}

napi_value WebEgressPort(napi_env env, napi_callback_info info) {
    (void)info;
    napi_value result = nullptr;
    if (napi_create_int32(env, muse::EnsureWebEgressGate(), &result) != napi_ok) {
        return nullptr;
    }
    return result;
}

napi_value WebEgressBlock(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value arg = nullptr;
    bool handoff = false;
    if (napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }
    if (argc == 1 && napi_get_value_bool(env, arg, &handoff) != napi_ok) {
        handoff = false;
    }
    muse::BlockWebEgressGate(handoff);
    napi_value result = nullptr;
    if (napi_get_undefined(env, &result) != napi_ok) {
        return nullptr;
    }
    return result;
}

napi_value WebEgressRoute(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    int32_t port = -1;
    int32_t networkId = 0;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok) {
        return nullptr;
    }
    const bool valid = argc == 2 && napi_get_value_int32(env, args[0], &port) == napi_ok &&
        napi_get_value_int32(env, args[1], &networkId) == napi_ok;
    const bool opened = muse::OpenWebEgressGate(valid ? port : -1, networkId);
    napi_value result = nullptr;
    if (napi_get_boolean(env, opened, &result) != napi_ok) {
        return nullptr;
    }
    return result;
}

}  // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"loadCore", nullptr, LoadCore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"loadCoreAsync", nullptr, LoadCoreAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStart", nullptr, CoreStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreCancelStart", nullptr, CoreCancelStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStop", nullptr, CoreStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStopAsync", nullptr, CoreStopAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatus", nullptr, CoreStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatusAsync", nullptr, CoreStatusAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscription", nullptr, NormalizeSubscription, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscriptionAsync", nullptr, NormalizeSubscriptionAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressPort", nullptr, WebEgressPort, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressBlock", nullptr, WebEgressBlock, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressRoute", nullptr, WebEgressRoute, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    if (napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc) != napi_ok) {
        return nullptr;
    }
    return exports;
}
EXTERN_C_END

static napi_module g_mihomoModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "mihomo",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor, visibility("default"))) void RegisterMihomoModule(void) {
    napi_module_register(&g_mihomoModule);
}
