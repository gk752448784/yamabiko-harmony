#include "napi/native_api.h"
#include "hilog/log.h"

#include <dlfcn.h>
#include <mutex>
#include <string>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3201
#define LOG_TAG "TsubasaNapi"

namespace {

using FnParseLink = char *(*)(char *);
using FnStart = char *(*)(int, char *, int);
using FnStop = char *(*)();
using FnStatus = char *(*)();
using FnProbe = char *(*)();
using FnFree = void (*)(char *);

struct CoreApi {
    void *handle = nullptr;
    FnParseLink parseLink = nullptr;
    FnStart start = nullptr;
    FnStop stop = nullptr;
    FnStatus status = nullptr;
    FnProbe probe = nullptr;
    FnFree freeStr = nullptr;
    std::string loadError;
};

std::mutex g_coreMu;
CoreApi g_core;

std::string EscapeJson(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (char c : s) {
        if (c == '\\' || c == '"') {
            out.push_back('\\');
            out.push_back(c);
        } else if (c == '\n') {
            out += "\\n";
        } else if (c == '\r') {
            out += "\\r";
        } else {
            out.push_back(c);
        }
    }
    return out;
}

napi_value MakeErrorJson(napi_env env, const std::string &msg) {
    std::string body = "{\"ok\":false,\"running\":false,\"error\":\"" + EscapeJson(msg) + "\"}";
    napi_value result = nullptr;
    napi_create_string_utf8(env, body.c_str(), body.size(), &result);
    return result;
}

bool EnsureCoreLoaded(std::string &errOut) {
    std::lock_guard<std::mutex> lock(g_coreMu);
    if (g_core.handle != nullptr) {
        return true;
    }
    if (!g_core.loadError.empty()) {
        errOut = g_core.loadError;
        return false;
    }

    const char *candidates[] = {
        "libtsubasa_core.so",
        "/data/storage/el1/bundle/libs/arm64/libtsubasa_core.so",
    };
    std::string lastErr;
    for (const char *path : candidates) {
        dlerror();
        void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (h != nullptr) {
            g_core.handle = h;
            break;
        }
        const char *e = dlerror();
        lastErr = e ? e : "dlopen failed";
        OH_LOG_ERROR(LOG_APP, "dlopen %{public}s failed: %{public}s", path, lastErr.c_str());
    }

    if (g_core.handle == nullptr) {
        g_core.loadError = "load libtsubasa_core.so failed: " + lastErr;
        errOut = g_core.loadError;
        return false;
    }

    g_core.parseLink = reinterpret_cast<FnParseLink>(dlsym(g_core.handle, "TsubasaParseLink"));
    g_core.start = reinterpret_cast<FnStart>(dlsym(g_core.handle, "TsubasaStart"));
    g_core.stop = reinterpret_cast<FnStop>(dlsym(g_core.handle, "TsubasaStop"));
    g_core.status = reinterpret_cast<FnStatus>(dlsym(g_core.handle, "TsubasaStatus"));
    g_core.probe = reinterpret_cast<FnProbe>(dlsym(g_core.handle, "TsubasaProbe"));
    g_core.freeStr = reinterpret_cast<FnFree>(dlsym(g_core.handle, "TsubasaFree"));

    if (!g_core.parseLink || !g_core.start || !g_core.stop || !g_core.status || !g_core.probe || !g_core.freeStr) {
        g_core.loadError = "missing exported Tsubasa* symbols in libtsubasa_core.so";
        dlclose(g_core.handle);
        g_core.handle = nullptr;
        errOut = g_core.loadError;
        return false;
    }
    OH_LOG_INFO(LOG_APP, "Loaded libtsubasa_core.so successfully");
    return true;
}

bool ReadUtf8String(napi_env env, napi_value val, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.resize(len);
    if (len > 0) {
        size_t copied = 0;
        if (napi_get_value_string_utf8(env, val, &out[0], len + 1, &copied) != napi_ok) {
            return false;
        }
    }
    return true;
}

napi_value ReturnAndFreeJson(napi_env env, char *jsonPtr) {
    if (jsonPtr == nullptr) {
        return MakeErrorJson(env, "null native response");
    }
    napi_value result = nullptr;
    napi_create_string_utf8(env, jsonPtr, NAPI_AUTO_LENGTH, &result);
    if (g_core.freeStr != nullptr) {
        g_core.freeStr(jsonPtr);
    }
    return result;
}

napi_value ParseLink(napi_env env, napi_callback_info info) {
    std::string loadErr;
    if (!EnsureCoreLoaded(loadErr)) {
        return MakeErrorJson(env, loadErr);
    }
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 1) {
        return MakeErrorJson(env, "missing uri argument");
    }
    std::string uri;
    if (!ReadUtf8String(env, args[0], uri)) {
        return MakeErrorJson(env, "invalid uri string");
    }
    return ReturnAndFreeJson(env, g_core.parseLink(const_cast<char *>(uri.c_str())));
}

napi_value StartTunnel(napi_env env, napi_callback_info info) {
    std::string loadErr;
    if (!EnsureCoreLoaded(loadErr)) {
        return MakeErrorJson(env, loadErr);
    }
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 2) {
        return MakeErrorJson(env, "expected (tunFd, uri[, enableStreams])");
    }
    int32_t tunFd = -1;
    if (napi_get_value_int32(env, args[0], &tunFd) != napi_ok || tunFd < 0) {
        return MakeErrorJson(env, "invalid tunFd");
    }
    std::string uri;
    if (!ReadUtf8String(env, args[1], uri)) {
        return MakeErrorJson(env, "invalid uri string");
    }
    bool enableStreams = true;
    if (argc >= 3 && args[2] != nullptr) {
        bool val = true;
        if (napi_get_value_bool(env, args[2], &val) == napi_ok) {
            enableStreams = val;
        }
    }
    OH_LOG_INFO(LOG_APP, "Starting Tsubasa tunnel on fd=%{public}d streams=%{public}d", tunFd, enableStreams ? 1 : 0);
    return ReturnAndFreeJson(env, g_core.start(tunFd, const_cast<char *>(uri.c_str()), enableStreams ? 1 : 0));
}

napi_value StopTunnel(napi_env env, napi_callback_info info) {
    (void)info;
    std::string loadErr;
    if (!EnsureCoreLoaded(loadErr)) {
        return MakeErrorJson(env, loadErr);
    }
    OH_LOG_INFO(LOG_APP, "Stopping Tsubasa tunnel");
    return ReturnAndFreeJson(env, g_core.stop());
}

napi_value GetStatus(napi_env env, napi_callback_info info) {
    (void)info;
    std::string loadErr;
    if (!EnsureCoreLoaded(loadErr)) {
        return MakeErrorJson(env, loadErr);
    }
    return ReturnAndFreeJson(env, g_core.status());
}

struct ProbeAsyncCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string resultJson;
};

void ProbeExecute(napi_env env, void *data) {
    (void)env;
    auto *ctx = static_cast<ProbeAsyncCtx *>(data);
    char *raw = g_core.probe();
    if (raw != nullptr) {
        ctx->resultJson = raw;
        if (g_core.freeStr != nullptr) {
            g_core.freeStr(raw);
        }
    } else {
        ctx->resultJson = "{\"ok\":false,\"error\":\"null probe response\"}";
    }
}

void ProbeComplete(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<ProbeAsyncCtx *>(data);
    napi_value val = nullptr;
    if (status == napi_ok) {
        napi_create_string_utf8(env, ctx->resultJson.c_str(), ctx->resultJson.size(), &val);
        napi_resolve_deferred(env, ctx->deferred, val);
    } else {
        val = MakeErrorJson(env, "probe async work failed");
        napi_resolve_deferred(env, ctx->deferred, val);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

napi_value ProbeTunnel(napi_env env, napi_callback_info info) {
    (void)info;
    napi_deferred deferred = nullptr;
    napi_value promise = nullptr;
    napi_create_promise(env, &deferred, &promise);

    std::string loadErr;
    if (!EnsureCoreLoaded(loadErr)) {
        napi_resolve_deferred(env, deferred, MakeErrorJson(env, loadErr));
        return promise;
    }

    auto *ctx = new ProbeAsyncCtx();
    ctx->deferred = deferred;
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, "TsubasaProbe", NAPI_AUTO_LENGTH, &resourceName);
    napi_create_async_work(env, nullptr, resourceName, ProbeExecute, ProbeComplete, ctx, &ctx->work);
    napi_queue_async_work(env, ctx->work);
    return promise;
}

} // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"parseLink", nullptr, ParseLink, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"start", nullptr, StartTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stop", nullptr, StopTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"status", nullptr, GetStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probe", nullptr, ProbeTunnel, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module tsubasaModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "tsubasa_napi",
    .nm_priv = ((void *)0),
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterTsubasaModule(void) {
    napi_module_register(&tsubasaModule);
}
