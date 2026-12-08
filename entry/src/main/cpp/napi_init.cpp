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
 */

#include <string>
#include <dlfcn.h>
#include <atomic>
#include <chrono>
#include <memory>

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
};

CoreHandle g_core;
std::atomic<bool> g_startPending{false};
std::atomic<bool> g_stopRequested{false};

bool GetStringArg(napi_env env, napi_value value, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok || len == 0) {
        return false;
    }
    out.resize(len + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &copied) != napi_ok) {
        return false;
    }
    out.resize(copied);
    return true;
}

napi_value MakeString(napi_env env, const std::string &s) {
    napi_value v = nullptr;
    napi_create_string_utf8(env, s.c_str(), s.size(), &v);
    return v;
}

struct ResultBuilder {
    napi_env env;
    napi_value obj;
    explicit ResultBuilder(napi_env e) : env(e) {
        napi_create_object(env, &obj);
    }
    void SetBool(const char *k, bool v) {
        napi_value n = nullptr;
        napi_get_boolean(env, v, &n);
        napi_set_named_property(env, obj, k, n);
    }
    void SetInt(const char *k, int32_t v) {
        napi_value n = nullptr;
        napi_create_int32(env, v, &n);
        napi_set_named_property(env, obj, k, n);
    }
    void SetStr(const char *k, const std::string &v) {
        napi_set_named_property(env, obj, k, MakeString(env, v));
    }
    napi_value Value() const { return obj; }
};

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

/**
 * Load the kernel.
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
napi_value LoadCore(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    ResultBuilder r(env);
    if (g_core.handle != nullptr) {
        r.SetBool("ok", true);
        r.SetStr("path", g_core.libPath);
        r.SetStr("version", TakeString(g_core.fnVersion, g_core.fnFree));
        r.SetStr("note", std::string("already_loaded"));
        return r.Value();
    }

    std::string dir;
    if (!GetStringArg(env, args[0], dir)) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("missing bundleCodeDir argument"));
        return r.Value();
    }
    (void)dir;

    // [KEY] setenv before dlopen.
    // args[1] is the app private directory (filesDir); the kernel writes
    // rule-set caches under it.
    std::string safeDir;
    if (argc >= 2 && GetStringArg(env, args[1], safeDir) && safeDir.length() > 0) {
        setenv("SAFE_PATHS", safeDir.c_str(), 1);
        // HOME too: mihomo's homeDir logic prefers HOME, and some path
        // validation falls back to the home directory, so setting both
        // removes edge cases.
        setenv("HOME", safeDir.c_str(), 1);
        OH_LOG_INFO(LOG_APP, "pre-dlopen SAFE_PATHS=%{public}s", safeDir.c_str());
    } else {
        OH_LOG_WARN(LOG_APP, "LoadCore missing safeDir, rule-set path validation may fail");
    }

    // Bare library name load: see header "runtime loading conventions" item 1.
    const char *libName = "libmihomo_core.so";
    g_core.libPath = libName;

    void *h = dlopen(libName, RTLD_NOW | RTLD_LOCAL);
    if (h == nullptr) {
        const char *e = dlerror();
        g_core.loadError = e ? std::string(e) : std::string("dlopen returned nullptr");
        OH_LOG_ERROR(LOG_APP, "dlopen(%{public}s) failed: %{public}s", libName, g_core.loadError.c_str());
        r.SetBool("ok", false);
        r.SetStr("path", libName);
        r.SetStr("error", g_core.loadError);
        return r.Value();
    }

    g_core.handle = h;
    g_core.fnInit = reinterpret_cast<FnInit>(dlsym(h, "MihomoInit"));
    g_core.fnStart = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStart"));
    g_core.fnStop = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStop"));
    g_core.fnIsRunning = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoIsRunning"));
    g_core.fnVersion = reinterpret_cast<FnStr>(dlsym(h, "MihomoVersion"));
    g_core.fnLastError = reinterpret_cast<FnStr>(dlsym(h, "MihomoLastError"));
    g_core.fnFree = reinterpret_cast<FnFree>(dlsym(h, "MihomoFree"));
    g_core.fnNormalize = reinterpret_cast<FnNormalize>(dlsym(h, "MihomoNormalizeSubscription"));

    bool hasCore = (g_core.fnInit != nullptr) && (g_core.fnStart != nullptr) &&
                   (g_core.fnStop != nullptr);

    std::string version = TakeString(g_core.fnVersion, g_core.fnFree);
    OH_LOG_INFO(LOG_APP, "dlopen ok path=%{public}s version=%{public}s hasCore=%{public}d",
                libName, version.c_str(), static_cast<int>(hasCore));

    r.SetBool("ok", hasCore);
    r.SetStr("path", libName);
    r.SetStr("version", version);
    r.SetInt("symbols", (g_core.fnInit ? 1 : 0) + (g_core.fnStart ? 1 : 0) + (g_core.fnStop ? 1 : 0) +
                        (g_core.fnIsRunning ? 1 : 0) + (g_core.fnVersion ? 1 : 0) +
                        (g_core.fnLastError ? 1 : 0) + (g_core.fnFree ? 1 : 0));
    if (!hasCore) {
        // [KEY] Roll the failed load back completely. Leaving g_core.handle
        // set made every RETRY return {ok:true, note:"already_loaded"} even
        // though the kernel symbols were never bound.
        dlclose(h);
        g_core.handle = nullptr;
        g_core.fnInit = nullptr;
        g_core.fnStart = nullptr;
        g_core.fnStop = nullptr;
        g_core.fnIsRunning = nullptr;
        g_core.fnVersion = nullptr;
        g_core.fnLastError = nullptr;
        g_core.fnFree = nullptr;
        g_core.fnNormalize = nullptr;
        g_core.libPath.clear();
        g_core.loadError = "dlopen ok but missing key symbols MihomoInit/MihomoStart/MihomoStop";
        r.SetStr("error", g_core.loadError);
    }
    return r.Value();
}

struct StartWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string configPath;
    std::string error;
    int ret = -1;
    bool stopped = false;
};

// This callback runs on a worker thread. No NAPI values may be accessed here.
void ExecuteStart(napi_env, void *data) {
    auto *startup = static_cast<StartWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    if (!g_stopRequested.load()) {
        startup->ret = g_core.fnInit(startup->configPath.c_str());
        if (startup->ret == 0 && !g_stopRequested.load()) {
            startup->ret = g_core.fnStart();
        }
        startup->error = TakeString(g_core.fnLastError, g_core.fnFree);
    }
    if (g_stopRequested.load()) {
        g_core.fnStop();
        startup->ret = -1;
        startup->error = "proxy startup cancelled";
        startup->stopped = true;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP, "Mihomo startup worker ret=%{public}d durationMs=%{public}lld",
                startup->ret, static_cast<long long>(elapsed));
}

void CompleteStart(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StartWork> startup(static_cast<StartWork *>(data));
    // A stop can arrive after ExecuteStart finishes but before this callback runs.
    if (status != napi_ok) {
        startup->ret = -1;
        startup->error = "proxy startup task did not complete";
    } else if (g_stopRequested.load() && !startup->stopped) {
        napi_delete_async_work(env, startup->work);
        startup->work = nullptr;
        napi_value resource = MakeString(env, "MihomoStartupCancel");
        napi_status queued = napi_create_async_work(env, nullptr, resource,
            ExecuteStart, CompleteStart, startup.get(), &startup->work);
        if (queued == napi_ok) { queued = napi_queue_async_work(env, startup->work); }
        if (queued == napi_ok) {
            startup.release();
            return;
        }
        startup->ret = -1;
        startup->error = "failed to schedule proxy startup cancellation task";
    }
    g_startPending.store(false);
    ResultBuilder result(env);
    result.SetBool("ok", startup->ret == 0);
    result.SetInt("ret", startup->ret);
    result.SetStr("lastError", startup->error);
    napi_resolve_deferred(env, startup->deferred, result.Value());
    if (startup->work != nullptr) { napi_delete_async_work(env, startup->work); }
}

/** Parse and start on the worker pool; resolve the result on the JS thread. */
napi_value CoreStart(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto startup = std::make_unique<StartWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &startup->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create proxy startup promise");
        return nullptr;
    }
    std::string error;
    if (g_core.handle == nullptr || g_core.fnInit == nullptr || g_core.fnStart == nullptr) {
        error = "kernel not loaded";
    } else if (argc == 0 || !GetStringArg(env, args[0], startup->configPath)) {
        error = "missing config file path";
    } else if (g_startPending.exchange(true)) {
        error = "proxy kernel is starting";
    } else {
        g_stopRequested.store(false);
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
        if (startup->work != nullptr) { napi_delete_async_work(env, startup->work); }
        g_startPending.store(false);
        error = "failed to schedule proxy startup task";
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", error);
    napi_resolve_deferred(env, startup->deferred, result.Value());
    return promise;
}

/** Stop the kernel. */
napi_value CoreStop(napi_env env, napi_callback_info info) {
    (void)info;
    ResultBuilder r(env);
    if (g_startPending.load()) {
        g_stopRequested.store(true);
        r.SetBool("ok", true);
        return r.Value();
    }
    if (g_core.handle == nullptr || g_core.fnStop == nullptr) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("kernel not loaded"));
        return r.Value();
    }
    int ret = g_core.fnStop();
    OH_LOG_INFO(LOG_APP, "MihomoStop ret=%{public}d", ret);
    r.SetBool("ok", ret == 0);
    r.SetInt("ret", ret);
    return r.Value();
}

/** Query runtime status. */
napi_value CoreStatus(napi_env env, napi_callback_info info) {
    (void)info;
    ResultBuilder r(env);
    if (g_core.handle == nullptr) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("kernel not loaded"));
        return r.Value();
    }
    int running = g_core.fnIsRunning ? g_core.fnIsRunning() : -1;
    r.SetBool("ok", true);
    r.SetInt("running", running);
    r.SetStr("version", TakeString(g_core.fnVersion, g_core.fnFree));
    r.SetStr("lastError", TakeString(g_core.fnLastError, g_core.fnFree));
    r.SetStr("path", g_core.libPath);
    return r.Value();
}

napi_value NormalizeSubscription(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string input;
    if (g_core.fnNormalize == nullptr || argc == 0 || !GetStringArg(env, args[0], input)) {
        return MakeString(env, "{\"ok\":false,\"error\":\"subscription parser not ready\",\"providers\":[]}");
    }
    char *output = g_core.fnNormalize(input.c_str());
    std::string result = output ? output : "{\"ok\":false,\"error\":\"subscription parse failed\",\"providers\":[]}";
    if (output && g_core.fnFree) { g_core.fnFree(output); }
    return MakeString(env, result);
}

}  // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"loadCore", nullptr, LoadCore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStart", nullptr, CoreStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStop", nullptr, CoreStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatus", nullptr, CoreStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscription", nullptr, NormalizeSubscription, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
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

extern "C" __attribute__((constructor)) void RegisterMihomoModule(void) {
    napi_module_register(&g_mihomoModule);
}
