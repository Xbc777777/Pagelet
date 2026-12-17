#import "LegadoEngine.h"
#import <os/log.h>
#include <jni.h>
#include <pthread.h>
#include <atomic>
#include <climits>
#include <cstdlib>
#include <deque>
#include <exception>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#if defined(__aarch64__)
// OpenJDK Mobile HotSpot Zero on iOS arm64 executes purely in -Xint interpreted mode (no JIT),
// while shared HotSpot MACOS_AARCH64 headers reference these W^X symbols normally defined in os_bsd_aarch64.cpp.
enum WXMode { WXExec = 0, WXWrite = 1, WXArmedForWrite = 2 };
extern "C" {
    WXMode DefaultWXWriteMode = WXWrite;
}
class os {
public:
    static __thread bool _jit_exec_enabled;
    static void thread_wx_enable_write_impl();
};
__thread bool os::_jit_exec_enabled = false;
void os::thread_wx_enable_write_impl() {}
#endif

static NSString *const LegadoEngineErrorDomain = @"com.leaflow.LegadoEngine";
static os_log_t LegadoEngineLog() {
    static os_log_t log = nullptr;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.leaflow.LegadoEngine", "jni");
    });
    return log;
}

#pragma mark - LegadoPlatformResponse

@implementation LegadoPlatformResponse
- (instancetype)initWithUrl:(NSString *)url
                       body:(nullable NSString *)body
                   bodyData:(nullable NSData *)bodyData
                 statusCode:(NSInteger)statusCode
                    headers:(NSDictionary<NSString *, NSString *> *)headers
               multiHeaders:(nullable NSDictionary<NSString *, NSArray<NSString *> *> *)multiHeaders
                 isRedirect:(BOOL)isRedirect
               cookieHeader:(nullable NSString *)cookieHeader {
    if (self = [super init]) {
        _url = [url copy] ?: @"";
        _body = body ? [body copy] : @"";
        _bodyData = [bodyData copy];
        _statusCode = statusCode;
        _headers = [headers copy] ?: @{};
        _multiHeaders = [multiHeaders copy];
        _isRedirect = isRedirect;
        _cookieHeader = [cookieHeader copy];
    }
    return self;
}
@end

#pragma mark - JVM Runtime & JNI Plumbing

namespace {

std::atomic<JavaVM *> gJvm{nullptr};
jclass gEngineClass = nullptr;
jmethodID gInitMid = nullptr;
jmethodID gRegisterDefaultHostMid = nullptr;
jmethodID gInvokeMid = nullptr;
jmethodID gInvokeBinaryMid = nullptr;
jmethodID gCancelTaskMid = nullptr;
jmethodID gUpdateRuntimeConfigMid = nullptr;
jmethodID gTrimMemoryMid = nullptr;
jlong gDefaultHostHandle = 0;

jclass gObjectClass = nullptr;
jclass gIntegerClass = nullptr;
jmethodID gIntegerValueOf = nullptr;
jclass gBooleanClass = nullptr;
jmethodID gBooleanValueOf = nullptr;
jclass gThrowableClass = nullptr;
jmethodID gThrowableGetMessage = nullptr;
jmethodID gThrowableGetCause = nullptr;
jmethodID gThrowableToString = nullptr;
jclass gRuntimeExceptionClass = nullptr;
jmethodID gRuntimeExceptionCtor = nullptr;

pthread_key_t gDetachKey;
pthread_once_t gDetachKeyOnce = PTHREAD_ONCE_INIT;

void DetachThreadDestructor(void *ptr) {
    JavaVM *vm = gJvm.load(std::memory_order_acquire);
    if (ptr != nullptr && vm != nullptr) {
        vm->DetachCurrentThread();
    }
}

void CreateDetachKey() {
    pthread_key_create(&gDetachKey, DetachThreadDestructor);
}

std::mutex gHostMutex;
std::atomic<int64_t> gNextHostHandle{1};
std::unordered_map<int64_t, __strong id<LegadoPlatformHost>> gHostTable;

jlong RegisterHost(id<LegadoPlatformHost> _Nullable host) {
    if (!host) return 0;
    int64_t handle = gNextHostHandle.fetch_add(1);
    std::lock_guard<std::mutex> lock(gHostMutex);
    gHostTable[handle] = host;
    return (jlong)handle;
}

void UnregisterHost(jlong handle) {
    if (handle == 0) return;
    std::lock_guard<std::mutex> lock(gHostMutex);
    gHostTable.erase((int64_t)handle);
}

id<LegadoPlatformHost> _Nullable LookupHost(jlong handle) {
    if (handle == 0) return nil;
    std::lock_guard<std::mutex> lock(gHostMutex);
    auto it = gHostTable.find((int64_t)handle);
    if (it != gHostTable.end()) return it->second;
    if (gDefaultHostHandle != 0) {
        auto defIt = gHostTable.find((int64_t)gDefaultHostHandle);
        if (defIt != gHostTable.end()) return defIt->second;
    }
    return nil;
}

std::mutex gSwiftErrorMutex;
std::atomic<uint64_t> gNextSwiftErrorId{1};
std::unordered_map<uint64_t, __strong NSError *> gSwiftErrorMap;
std::deque<uint64_t> gSwiftErrorOrder;

uint64_t StashSwiftError(NSError *err) {
    uint64_t eid = gNextSwiftErrorId.fetch_add(1);
    std::lock_guard<std::mutex> lock(gSwiftErrorMutex);
    gSwiftErrorMap[eid] = err;
    gSwiftErrorOrder.push_back(eid);
    while (gSwiftErrorOrder.size() > 64) {
        uint64_t oldId = gSwiftErrorOrder.front();
        gSwiftErrorOrder.pop_front();
        gSwiftErrorMap.erase(oldId);
    }
    return eid;
}

NSError * _Nullable PopSwiftError(uint64_t eid) {
    std::lock_guard<std::mutex> lock(gSwiftErrorMutex);
    auto it = gSwiftErrorMap.find(eid);
    if (it == gSwiftErrorMap.end()) return nil;
    NSError *err = it->second;
    gSwiftErrorMap.erase(it);
    return err;
}

struct ScopedHost {
    jlong handle;
    explicit ScopedHost(id<LegadoPlatformHost> _Nullable h) : handle(RegisterHost(h)) {}
    ~ScopedHost() { UnregisterHost(handle); }
};

struct ScopedFrame {
    JNIEnv *env;
    bool pushed;
    explicit ScopedFrame(JNIEnv *e, jint cap = 32) : env(e), pushed(e && e->PushLocalFrame(cap) == JNI_OK) {}
    ~ScopedFrame() { if (pushed) env->PopLocalFrame(nullptr); }
};

jstring ToJString(JNIEnv *env, NSString * _Nullable str) {
    if (!env || !str || env->ExceptionCheck()) return nullptr;
    NSUInteger len = str.length;
    if (len == 0) return env->NewString((const jchar *)"", 0);
    if (len <= 512) {
        unichar buf[512];
        [str getCharacters:buf range:NSMakeRange(0, len)];
        return env->NewString((const jchar *)buf, (jsize)len);
    }
    std::vector<unichar> buf(len);
    [str getCharacters:buf.data() range:NSMakeRange(0, len)];
    return env->NewString((const jchar *)buf.data(), (jsize)len);
}

NSString *FromJString(JNIEnv *env, jstring _Nullable jstr) {
    if (!env || !jstr || env->ExceptionCheck()) return nil;
    jsize len = env->GetStringLength(jstr);
    if (len == 0) return @"";
    const jchar *chars = env->GetStringChars(jstr, nullptr);
    if (!chars) return nil;
    NSString *out = [NSString stringWithCharacters:(const unichar *)chars length:(NSUInteger)len];
    env->ReleaseStringChars(jstr, chars);
    return out;
}

jbyteArray ToJByteArray(JNIEnv *env, NSData * _Nullable data) {
    if (!env || !data || env->ExceptionCheck()) return nullptr;
    if (data.length > (NSUInteger)INT32_MAX) return nullptr;
    jsize len = (jsize)data.length;
    jbyteArray arr = env->NewByteArray(len);
    if (!arr || env->ExceptionCheck()) return nullptr;
    if (len > 0) env->SetByteArrayRegion(arr, 0, len, (const jbyte *)data.bytes);
    return arr;
}

NSData *FromJByteArray(JNIEnv *env, jbyteArray _Nullable arr, bool * _Nullable outFailed = nullptr) {
    if (outFailed) *outFailed = false;
    if (!env || !arr) return nil;
    if (env->ExceptionCheck()) {
        if (outFailed) *outFailed = true;
        return nil;
    }
    jsize len = env->GetArrayLength(arr);
    if (len <= 0) return [NSData data];
    void *buf = std::malloc((size_t)len);
    if (!buf) {
        if (outFailed) *outFailed = true;
        return nil;
    }
    env->GetByteArrayRegion(arr, 0, len, (jbyte *)buf);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        std::free(buf);
        if (outFailed) *outFailed = true;
        return nil;
    }
    return [NSData dataWithBytesNoCopy:buf length:(NSUInteger)len freeWhenDone:YES];
}

NSString *SerializeJson(id _Nullable obj) {
    if (!obj || ![NSJSONSerialization isValidJSONObject:obj]) return nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

jobjectArray BuildResponseTuple(JNIEnv *env, LegadoPlatformResponse * _Nullable res) {
    if (!env || !res || env->ExceptionCheck()) return nullptr;
    jobjectArray arr = env->NewObjectArray(8, gObjectClass, nullptr);
    if (!arr || env->ExceptionCheck()) {
        if (arr) env->DeleteLocalRef(arr);
        return nullptr;
    }

    jstring jUrl = nullptr;
    jstring jBody = nullptr;
    jbyteArray jBytes = nullptr;
    jobject jCode = nullptr;
    jstring jHdrs = nullptr;
    jstring jMulti = nullptr;
    jobject jRedir = nullptr;
    jstring jCookie = nullptr;

    bool failed = false;
    jUrl = ToJString(env, res.url ?: @"");
    failed = env->ExceptionCheck();
    if (!failed) { jBody = ToJString(env, res.body ?: @""); failed = env->ExceptionCheck(); }
    if (!failed) { jBytes = ToJByteArray(env, res.bodyData); failed = env->ExceptionCheck(); }
    if (!failed) { jCode = env->CallStaticObjectMethod(gIntegerClass, gIntegerValueOf, (jint)res.statusCode); failed = env->ExceptionCheck(); }
    if (!failed) { jHdrs = ToJString(env, SerializeJson(res.headers)); failed = env->ExceptionCheck(); }
    if (!failed) { jMulti = ToJString(env, SerializeJson(res.multiHeaders)); failed = env->ExceptionCheck(); }
    if (!failed) { jRedir = env->CallStaticObjectMethod(gBooleanClass, gBooleanValueOf, res.isRedirect ? JNI_TRUE : JNI_FALSE); failed = env->ExceptionCheck(); }
    if (!failed && res.cookieHeader.length > 0) { jCookie = ToJString(env, res.cookieHeader); failed = env->ExceptionCheck(); }

    if (!failed) {
        env->SetObjectArrayElement(arr, 0, jUrl);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 1, jBody);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 2, jBytes);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 3, jCode);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 4, jHdrs);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 5, jMulti);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 6, jRedir);
        if (!env->ExceptionCheck()) env->SetObjectArrayElement(arr, 7, jCookie);
        failed = env->ExceptionCheck();
    }

    if (jUrl) env->DeleteLocalRef(jUrl);
    if (jBody) env->DeleteLocalRef(jBody);
    if (jBytes) env->DeleteLocalRef(jBytes);
    if (jCode) env->DeleteLocalRef(jCode);
    if (jHdrs) env->DeleteLocalRef(jHdrs);
    if (jMulti) env->DeleteLocalRef(jMulti);
    if (jRedir) env->DeleteLocalRef(jRedir);
    if (jCookie) env->DeleteLocalRef(jCookie);
    if (failed) {
        env->DeleteLocalRef(arr);
        return nullptr;
    }
    return arr;
}

void ThrowJavaError(JNIEnv *env, NSError * _Nullable err, NSString *fallback) {
    if (!env) return;
    if (env->ExceptionCheck()) return;
    NSString *baseMsg = err.localizedDescription ?: fallback ?: @"Platform error";
    NSString *msg = baseMsg;
    if (err) {
        uint64_t eid = StashSwiftError(err);
        msg = [NSString stringWithFormat:@"[swift_err:%llu] %@", (unsigned long long)eid, baseMsg];
    }
    if (gRuntimeExceptionClass && gRuntimeExceptionCtor) {
        jstring jMsg = ToJString(env, msg);
        if (jMsg && !env->ExceptionCheck()) {
            jthrowable exObj = (jthrowable)env->NewObject(gRuntimeExceptionClass, gRuntimeExceptionCtor, jMsg);
            env->DeleteLocalRef(jMsg);
            if (exObj && !env->ExceptionCheck()) {
                env->Throw(exObj);
                env->DeleteLocalRef(exObj);
                return;
            }
            if (exObj) env->DeleteLocalRef(exObj);
        } else if (jMsg) {
            env->DeleteLocalRef(jMsg);
        }
        if (env->ExceptionCheck()) env->ExceptionClear();
    }
    jclass exCls = gRuntimeExceptionClass ?: env->FindClass("java/lang/RuntimeException");
    if (exCls) {
        env->ThrowNew(exCls, msg.UTF8String ?: "Platform error");
        if (exCls != gRuntimeExceptionClass) env->DeleteLocalRef(exCls);
    }
}

void ThrowObjCExceptionAsJavaError(JNIEnv *env, NSException *ex, NSString *context) {
    NSString *desc = [NSString stringWithFormat:@"%@: %@ (%@)", context, ex.name ?: @"NSException", ex.reason ?: @"unknown"];
    NSError *err = [NSError errorWithDomain:LegadoEngineErrorDomain code:500 userInfo:@{NSLocalizedDescriptionKey: desc}];
    ThrowJavaError(env, err, desc);
}

void ThrowCppExceptionAsJavaError(JNIEnv *env, const char *what, NSString *context) {
    NSString *desc = [NSString stringWithFormat:@"%@: C++ exception (%s)", context, what ? what : "unknown"];
    NSError *err = [NSError errorWithDomain:LegadoEngineErrorDomain code:500 userInfo:@{NSLocalizedDescriptionKey: desc}];
    ThrowJavaError(env, err, desc);
}

NSError *ConsumeJniException(JNIEnv *env) {
    if (!env || !env->ExceptionCheck()) return nil;
    jthrowable exc = env->ExceptionOccurred();
    env->ExceptionClear();
    if (!exc) return nil;

    NSMutableString *msg = [NSMutableString string];
    jthrowable cur = exc;
    for (int depth = 0; cur != nullptr && depth < 6; ++depth) {
        if (depth > 0) [msg appendString:@" | Caused by: "];
        jstring jDesc = (jstring)env->CallObjectMethod(cur, gThrowableToString);
        if (env->ExceptionCheck()) { env->ExceptionClear(); jDesc = nullptr; }
        NSString *desc = FromJString(env, jDesc);
        if (jDesc) env->DeleteLocalRef(jDesc);
        if (desc.length == 0) {
            jstring jMsg = (jstring)env->CallObjectMethod(cur, gThrowableGetMessage);
            if (env->ExceptionCheck()) { env->ExceptionClear(); jMsg = nullptr; }
            desc = FromJString(env, jMsg) ?: @"JVM error";
            if (jMsg) env->DeleteLocalRef(jMsg);
        }
        [msg appendString:desc];
        jthrowable next = (jthrowable)env->CallObjectMethod(cur, gThrowableGetCause);
        if (env->ExceptionCheck()) { env->ExceptionClear(); next = nullptr; }
        jboolean same = (next != nullptr) ? env->IsSameObject(next, cur) : JNI_TRUE;
        if (cur != exc) env->DeleteLocalRef(cur);
        if (!next || same) {
            if (next && next != exc) env->DeleteLocalRef(next);
            cur = nullptr;
            break;
        }
        cur = next;
    }
    if (cur != nullptr && cur != exc) env->DeleteLocalRef(cur);
    env->DeleteLocalRef(exc);
    if (msg.length == 0) [msg appendString:@"JVM error"];

    NSInteger code = ([msg containsString:@"Timeout"] || [msg containsString:@"timeout"] || [msg containsString:@"超时"]) ? 408 : 500;
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:[msg copy] forKey:NSLocalizedDescriptionKey];
    NSRange markerStart = [msg rangeOfString:@"[swift_err:"];
    if (markerStart.location != NSNotFound) {
        NSUInteger numStart = NSMaxRange(markerStart);
        NSRange markerEnd = [msg rangeOfString:@"]" options:0 range:NSMakeRange(numStart, msg.length - numStart)];
        if (markerEnd.location != NSNotFound) {
            NSString *idStr = [msg substringWithRange:NSMakeRange(numStart, markerEnd.location - numStart)];
            uint64_t eid = (uint64_t)strtoull(idStr.UTF8String, nullptr, 10);
            NSError *underlying = PopSwiftError(eid);
            if (underlying) {
                userInfo[NSUnderlyingErrorKey] = underlying;
            }
        }
    }
    return [NSError errorWithDomain:LegadoEngineErrorDomain code:code userInfo:[userInfo copy]];
}

// ==================== 6 Pure Stateless Native Callbacks for JniPlatformBridge ====================

jobjectArray JNICALL NativeWebViewLoad(JNIEnv *env, jclass, jlong handle, jstring jReqJson) {
    try {
        @autoreleasepool {
            @try {
                id<LegadoPlatformHost> host = LookupHost(handle);
                if (!host) return nullptr;
                NSError *err = nil;
                LegadoPlatformResponse *res = [host webViewLoadWithRequestJson:FromJString(env, jReqJson) ?: @"{}"
                                                                         error:&err];
                if (err) { ThrowJavaError(env, err, @"WebView load failed"); return nullptr; }
                return BuildResponseTuple(env, res);
            } @catch (NSException *ex) {
                ThrowObjCExceptionAsJavaError(env, ex, @"NativeWebViewLoad");
                return nullptr;
            }
        }
    } catch (const std::exception &e) {
        ThrowCppExceptionAsJavaError(env, e.what(), @"NativeWebViewLoad");
        return nullptr;
    } catch (...) {
        ThrowCppExceptionAsJavaError(env, "non-std C++ exception", @"NativeWebViewLoad");
        return nullptr;
    }
}

jobjectArray JNICALL NativePresentUiPrompt(JNIEnv *env, jclass, jlong handle, jstring jKind, jstring jMeta, jbyteArray jBin) {
    try {
        @autoreleasepool {
            @try {
                id<LegadoPlatformHost> host = LookupHost(handle);
                if (!host) return nullptr;
                LegadoPlatformResponse *res = [host presentUiPromptWithKind:FromJString(env, jKind) ?: @""
                                                                   metaJson:FromJString(env, jMeta)
                                                                 binaryData:FromJByteArray(env, jBin)];
                return BuildResponseTuple(env, res);
            } @catch (NSException *ex) {
                ThrowObjCExceptionAsJavaError(env, ex, @"NativePresentUiPrompt");
                return nullptr;
            }
        }
    } catch (const std::exception &e) {
        ThrowCppExceptionAsJavaError(env, e.what(), @"NativePresentUiPrompt");
        return nullptr;
    } catch (...) {
        ThrowCppExceptionAsJavaError(env, "non-std C++ exception", @"NativePresentUiPrompt");
        return nullptr;
    }
}

jstring JNICALL NativeWebCookies(JNIEnv *env, jclass, jlong handle, jstring jOp, jstring jPayload) {
    try {
        @autoreleasepool {
            @try {
                id<LegadoPlatformHost> host = LookupHost(handle);
                if (!host) return nullptr;
                return ToJString(env, [host webCookiesWithOp:FromJString(env, jOp) ?: @""
                                                 payloadJson:FromJString(env, jPayload)]);
            } @catch (NSException *ex) {
                ThrowObjCExceptionAsJavaError(env, ex, @"NativeWebCookies");
                return nullptr;
            }
        }
    } catch (const std::exception &e) {
        ThrowCppExceptionAsJavaError(env, e.what(), @"NativeWebCookies");
        return nullptr;
    } catch (...) {
        ThrowCppExceptionAsJavaError(env, "non-std C++ exception", @"NativeWebCookies");
        return nullptr;
    }
}

jstring JNICALL NativePlatformQuery(JNIEnv *env, jclass, jlong handle, jstring jOp, jstring jPayload) {
    try {
        @autoreleasepool {
            @try {
                id<LegadoPlatformHost> host = LookupHost(handle);
                if (!host) return nullptr;
                return ToJString(env, [host platformQueryWithOp:FromJString(env, jOp) ?: @""
                                                    payloadJson:FromJString(env, jPayload)]);
            } @catch (NSException *ex) {
                ThrowObjCExceptionAsJavaError(env, ex, @"NativePlatformQuery");
                return nullptr;
            }
        }
    } catch (const std::exception &e) {
        ThrowCppExceptionAsJavaError(env, e.what(), @"NativePlatformQuery");
        return nullptr;
    } catch (...) {
        ThrowCppExceptionAsJavaError(env, "non-std C++ exception", @"NativePlatformQuery");
        return nullptr;
    }
}

void JNICALL NativeOnDomainEvent(JNIEnv *env, jclass, jlong handle, jstring jTopic, jstring jPayload) {
    try {
        @autoreleasepool {
            @try {
                id<LegadoPlatformHost> host = LookupHost(handle);
                if (!host) return;
                [host onDomainEventWithTopic:FromJString(env, jTopic) ?: @""
                                 payloadJson:FromJString(env, jPayload)];
            } @catch (NSException *ex) {
                os_log_error(LegadoEngineLog(), "NativeOnDomainEvent exception: %{public}@ (%{public}@)", ex.name, ex.reason);
            }
        }
    } catch (const std::exception &e) {
        os_log_error(LegadoEngineLog(), "NativeOnDomainEvent C++ exception: %{public}s", e.what());
    } catch (...) {
        os_log_error(LegadoEngineLog(), "NativeOnDomainEvent unknown C++ exception");
    }
}

NSString *ResolveJvmRoot(NSString * _Nullable * _Nullable outJar) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *bases = [NSMutableArray array];
    NSBundle *fw = [NSBundle bundleForClass:[LegadoEngine class]];
    if (fw.bundlePath) [bases addObject:fw.bundlePath];
    if (fw.resourcePath) [bases addObject:fw.resourcePath];
    if ([NSBundle mainBundle].bundlePath) [bases addObject:[NSBundle mainBundle].bundlePath];
    if ([NSBundle mainBundle].resourcePath) [bases addObject:[NSBundle mainBundle].resourcePath];
    NSString *privFw = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"LegadoCoreEngine.framework"];
    if (privFw) [bases addObject:privFw];

    for (NSString *base in bases) {
        for (NSString *sub in @[@"lib", @"jvm"]) {
            NSString *javaHome = [base stringByAppendingPathComponent:sub];
            if ([fm fileExistsAtPath:[javaHome stringByAppendingPathComponent:@"lib/modules"]]) {
                NSString *jar = [javaHome stringByAppendingPathComponent:@"legado-core-all.jar"];
                if (![fm fileExistsAtPath:jar]) jar = [base stringByAppendingPathComponent:@"legado-core-all.jar"];
                if (outJar) *outJar = jar;
                return javaHome;
            }
        }
        if ([fm fileExistsAtPath:[base stringByAppendingPathComponent:@"lib/modules"]]) {
            if (outJar) *outJar = [base stringByAppendingPathComponent:@"legado-core-all.jar"];
            return base;
        }
    }
    return nil;
}

bool EnsureJvmBooted(NSError * _Nullable * _Nullable outError) {
    static std::mutex sMutex;
    static bool sBooted = false;
    static NSError *sFatalBootError = nil;

    std::lock_guard<std::mutex> lock(sMutex);
    if (sBooted) return true;
    if (sFatalBootError) {
        if (outError) *outError = sFatalBootError;
        return false;
    }

    pthread_once(&gDetachKeyOnce, CreateDetachKey);

    NSString *jarPath = nil;
    NSString *javaHome = ResolveJvmRoot(&jarPath);
    if (!javaHome || !jarPath || ![[NSFileManager defaultManager] fileExistsAtPath:jarPath]) {
        NSError *err = [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                       userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"OpenJDK Mobile assets missing (javaHome=%@, jar=%@)", javaHome, jarPath]}];
        if (outError) *outError = err;
        return false;
    }

    NSString *tmpDir = NSTemporaryDirectory() ?: @"/tmp";
    NSString *tzName = [NSTimeZone localTimeZone].name ?: @"UTC";
    NSLocale *curLocale = [NSLocale currentLocale];
    NSString *langCode = [curLocale objectForKey:NSLocaleLanguageCode] ?: @"zh";
    NSString *countryCode = [curLocale objectForKey:NSLocaleCountryCode] ?: @"CN";

    std::vector<std::string> opts = {
        std::string("-Djava.home=") + javaHome.UTF8String,
        std::string("-Djava.class.path=") + jarPath.UTF8String,
        std::string("-Djava.io.tmpdir=") + tmpDir.UTF8String,
        std::string("-Djdk.net.unixdomain.tmpdir=") + tmpDir.UTF8String,
        std::string("-Duser.home=") + NSHomeDirectory().UTF8String,
        std::string("-Duser.timezone=") + tzName.UTF8String,
        std::string("-Duser.language=") + langCode.UTF8String,
        std::string("-Duser.country=") + countryCode.UTF8String,
        "-Dfile.encoding=UTF-8",
        "--add-opens=java.base/java.time=ALL-UNNAMED",
        "--add-opens=java.base/java.lang=ALL-UNNAMED",
        "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED",
        "--add-opens=java.base/java.util=ALL-UNNAMED",
        "--add-opens=java.base/java.net=ALL-UNNAMED",
        "--add-opens=java.base/java.io=ALL-UNNAMED",
        "--add-opens=java.base/java.nio=ALL-UNNAMED",
        "--add-opens=java.base/java.security=ALL-UNNAMED",
        "--add-opens=java.base/java.text=ALL-UNNAMED",
        "--add-opens=java.base/java.math=ALL-UNNAMED",
        "-Xrs",
        "-Xint",
        "-Xmx256m",
        "-Xss512k",
        "-XX:+UseSerialGC",
        "-Dkotlinx.coroutines.io.parallelism=16",
    };
    std::vector<JavaVMOption> vmOpts(opts.size());
    for (size_t i = 0; i < opts.size(); ++i) {
        vmOpts[i].optionString = const_cast<char *>(opts[i].c_str());
        vmOpts[i].extraInfo = nullptr;
    }

    JavaVMInitArgs args;
    args.version = JNI_VERSION_1_8;
    args.nOptions = (jint)vmOpts.size();
    args.options = vmOpts.data();
    args.ignoreUnrecognized = JNI_TRUE;

    JavaVM *createdVm = nullptr;
    JNIEnv *env = nullptr;
    jint rc = JNI_CreateJavaVM(&createdVm, (void **)&env, &args);
    if (rc != JNI_OK || !createdVm || !env) {
        NSError *err = [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                       userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"JNI_CreateJavaVM failed: %d", (int)rc]}];
        if (outError) *outError = err;
        return false;
    }
    gJvm.store(createdVm, std::memory_order_release);
    // Ensure the GCD worker thread that created the VM detaches cleanly on thread exit.
    pthread_setspecific(gDetachKey, (void *)1);

    auto cacheCls = [&](const char *name) -> jclass {
        if (env->ExceptionCheck()) return nullptr;
        jclass loc = env->FindClass(name);
        if (!loc || env->ExceptionCheck()) {
            if (loc) env->DeleteLocalRef(loc);
            return nullptr;
        }
        jclass glb = (jclass)env->NewGlobalRef(loc);
        env->DeleteLocalRef(loc);
        return glb;
    };

    auto failFatal = [&](NSString *fallback) -> bool {
        NSError *err = ConsumeJniException(env) ?: [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                                                   userInfo:@{NSLocalizedDescriptionKey: fallback}];
        sFatalBootError = err;
        if (outError) *outError = err;
        return false;
    };

    gObjectClass = cacheCls("java/lang/Object");
    gIntegerClass = cacheCls("java/lang/Integer");
    gBooleanClass = cacheCls("java/lang/Boolean");
    gThrowableClass = cacheCls("java/lang/Throwable");
    gRuntimeExceptionClass = cacheCls("java/lang/RuntimeException");
    gEngineClass = cacheCls("com/leaflow/legado/jvm/LegadoEngine");

    if (!gObjectClass || !gIntegerClass || !gBooleanClass || !gThrowableClass || !gRuntimeExceptionClass || !gEngineClass) {
        return failFatal(@"LegadoEngine core classes not found");
    }

    gIntegerValueOf = env->GetStaticMethodID(gIntegerClass, "valueOf", "(I)Ljava/lang/Integer;");
    gBooleanValueOf = env->GetStaticMethodID(gBooleanClass, "valueOf", "(Z)Ljava/lang/Boolean;");
    gThrowableGetMessage = env->GetMethodID(gThrowableClass, "getMessage", "()Ljava/lang/String;");
    gThrowableGetCause = env->GetMethodID(gThrowableClass, "getCause", "()Ljava/lang/Throwable;");
    gThrowableToString = env->GetMethodID(gThrowableClass, "toString", "()Ljava/lang/String;");
    gRuntimeExceptionCtor = env->GetMethodID(gRuntimeExceptionClass, "<init>", "(Ljava/lang/String;)V");

    gInitMid = env->GetStaticMethodID(gEngineClass, "initialize", "(Ljava/lang/String;)V");
    gRegisterDefaultHostMid = env->GetStaticMethodID(gEngineClass, "registerDefaultHost", "(J)V");
    gInvokeMid = env->GetStaticMethodID(gEngineClass, "invoke", "(Ljava/lang/String;Ljava/lang/String;JLjava/lang/String;)Ljava/lang/String;");
    gInvokeBinaryMid = env->GetStaticMethodID(gEngineClass, "invokeBinary", "(Ljava/lang/String;Ljava/lang/String;[BJLjava/lang/String;)[B");
    gCancelTaskMid = env->GetStaticMethodID(gEngineClass, "cancelTask", "(Ljava/lang/String;)V");
    gUpdateRuntimeConfigMid = env->GetStaticMethodID(gEngineClass, "updateRuntimeConfig", "(Ljava/lang/String;)V");
    gTrimMemoryMid = env->GetStaticMethodID(gEngineClass, "trimMemory", "()V");

    if (env->ExceptionCheck() || !gIntegerValueOf || !gBooleanValueOf || !gThrowableGetMessage ||
        !gThrowableGetCause || !gThrowableToString || !gRuntimeExceptionCtor || !gInitMid ||
        !gRegisterDefaultHostMid || !gInvokeMid || !gInvokeBinaryMid || !gCancelTaskMid ||
        !gUpdateRuntimeConfigMid || !gTrimMemoryMid) {
        return failFatal(@"LegadoEngine JNI method lookup failed");
    }

    jclass bridgeCls = env->FindClass("com/leaflow/legado/jvm/JniPlatformBridge");
    if (!bridgeCls || env->ExceptionCheck()) {
        if (bridgeCls) env->DeleteLocalRef(bridgeCls);
        return failFatal(@"JniPlatformBridge class not found");
    }
    static const JNINativeMethod kMethods[] = {
        {(char *)"nativeWebViewLoad", (char *)"(JLjava/lang/String;)[Ljava/lang/Object;", (void *)NativeWebViewLoad},
        {(char *)"nativePresentUiPrompt", (char *)"(JLjava/lang/String;Ljava/lang/String;[B)[Ljava/lang/Object;", (void *)NativePresentUiPrompt},
        {(char *)"nativeWebCookies", (char *)"(JLjava/lang/String;Ljava/lang/String;)Ljava/lang/String;", (void *)NativeWebCookies},
        {(char *)"nativePlatformQuery", (char *)"(JLjava/lang/String;Ljava/lang/String;)Ljava/lang/String;", (void *)NativePlatformQuery},
        {(char *)"nativeOnDomainEvent", (char *)"(JLjava/lang/String;Ljava/lang/String;)V", (void *)NativeOnDomainEvent},
    };
    if (env->RegisterNatives(bridgeCls, kMethods, (jint)(sizeof(kMethods) / sizeof(kMethods[0]))) != JNI_OK) {
        env->DeleteLocalRef(bridgeCls);
        return failFatal(@"RegisterNatives failed");
    }
    env->DeleteLocalRef(bridgeCls);

    sBooted = true;
    return true;
}

JNIEnv *GetEnv(NSError * _Nullable * _Nullable outError) {
    if (!EnsureJvmBooted(outError)) return nullptr;
    JavaVM *vm = gJvm.load(std::memory_order_acquire);
    if (!vm) return nullptr;
    JNIEnv *env = nullptr;
    jint st = vm->GetEnv((void **)&env, JNI_VERSION_1_8);
    if (st == JNI_OK) return env;
    if (st == JNI_EDETACHED) {
        JavaVMAttachArgs args{JNI_VERSION_1_8, nullptr, nullptr};
        jint attachRc = vm->AttachCurrentThreadAsDaemon((void **)&env, &args);
        if (attachRc == JNI_OK && env != nullptr) {
            pthread_setspecific(gDetachKey, (void *)1);
            return env;
        }
        if (outError) {
            *outError = [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                        userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"AttachCurrentThreadAsDaemon failed: %d", (int)attachRc]}];
        }
        return nullptr;
    }
    if (outError) {
        *outError = [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                    userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"JVM GetEnv failed: %d", (int)st]}];
    }
    return nullptr;
}

} // anonymous namespace

#pragma mark - LegadoEngine

@implementation LegadoEngine

+ (BOOL)initializeWithDataDir:(nullable NSString *)dataDirPath
                        error:(NSError * _Nullable * _Nullable)error {
    @autoreleasepool {
        JNIEnv *env = GetEnv(error);
        if (!env || !gInitMid) return NO;
        ScopedFrame frame(env, 16);
        jstring jDataDir = ToJString(env, dataDirPath);
        if (!env->ExceptionCheck()) {
            env->CallStaticVoidMethod(gEngineClass, gInitMid, jDataDir);
        }
        NSError *exc = ConsumeJniException(env);
        if (exc) { if (error) *error = exc; return NO; }
        return YES;
    }
}

+ (void)registerDefaultHost:(nullable id<LegadoPlatformHost>)host {
    @autoreleasepool {
        JNIEnv *env = GetEnv(nullptr);
        if (!env || !gRegisterDefaultHostMid) return;
        jlong newHandle = RegisterHost(host);
        jlong oldHandle = 0;
        {
            std::lock_guard<std::mutex> lock(gHostMutex);
            oldHandle = gDefaultHostHandle;
            gDefaultHostHandle = newHandle;
        }
        ScopedFrame frame(env, 8);
        env->CallStaticVoidMethod(gEngineClass, gRegisterDefaultHostMid, newHandle);
        NSError *exc = ConsumeJniException(env);
        if (exc) os_log_error(LegadoEngineLog(), "registerDefaultHost failed: %{public}@", exc.localizedDescription);
        if (oldHandle != 0) UnregisterHost(oldHandle);
    }
}

+ (nullable NSString *)invoke:(NSString *)action
                  payloadJson:(nullable NSString *)payloadJson
                         host:(nullable id<LegadoPlatformHost>)host
                       taskId:(nullable NSString *)taskId
                        error:(NSError * _Nullable * _Nullable)error {
    NSString *ret = nil;
    NSError *caught = nil;
    @autoreleasepool {
        JNIEnv *env = GetEnv(&caught);
        if (env && gInvokeMid) {
            ScopedFrame frame(env, 32);
            ScopedHost hostGuard(host);
            jstring jAction = ToJString(env, action ?: @"");
            jstring jPayload = env->ExceptionCheck() ? nullptr : ToJString(env, payloadJson);
            jstring jTaskId = env->ExceptionCheck() ? nullptr : ToJString(env, taskId);
            jstring jOut = nullptr;
            if (!env->ExceptionCheck()) {
                jOut = (jstring)env->CallStaticObjectMethod(
                    gEngineClass, gInvokeMid,
                    jAction,
                    jPayload,
                    hostGuard.handle,
                    jTaskId
                );
            }
            caught = ConsumeJniException(env);
            if (!caught) ret = FromJString(env, jOut) ?: @"{}";
        }
    }
    if (caught) { if (error) *error = caught; return nil; }
    return ret;
}

+ (nullable NSData *)invokeBinary:(NSString *)action
                      payloadJson:(nullable NSString *)payloadJson
                        inputData:(nullable NSData *)inputData
                             host:(nullable id<LegadoPlatformHost>)host
                           taskId:(nullable NSString *)taskId
                            error:(NSError * _Nullable * _Nullable)error {
    NSData *ret = nil;
    NSError *caught = nil;
    @autoreleasepool {
        JNIEnv *env = GetEnv(&caught);
        if (env && gInvokeBinaryMid) {
            ScopedFrame frame(env, 32);
            ScopedHost hostGuard(host);
            jstring jAction = ToJString(env, action ?: @"");
            jstring jPayload = env->ExceptionCheck() ? nullptr : ToJString(env, payloadJson);
            jbyteArray jInput = env->ExceptionCheck() ? nullptr : ToJByteArray(env, inputData);
            jstring jTaskId = env->ExceptionCheck() ? nullptr : ToJString(env, taskId);
            jbyteArray jOut = nullptr;
            if (!env->ExceptionCheck()) {
                jOut = (jbyteArray)env->CallStaticObjectMethod(
                    gEngineClass, gInvokeBinaryMid,
                    jAction,
                    jPayload,
                    jInput,
                    hostGuard.handle,
                    jTaskId
                );
            }
            caught = ConsumeJniException(env);
            if (!caught) {
                if (jOut == nullptr) {
                    ret = [NSData data];
                } else {
                    bool copyFailed = false;
                    ret = FromJByteArray(env, jOut, &copyFailed);
                    if (copyFailed || !ret) {
                        caught = [NSError errorWithDomain:LegadoEngineErrorDomain code:500
                                                 userInfo:@{NSLocalizedDescriptionKey: @"Failed to copy binary JVM result (out of memory)"}];
                        ret = nil;
                    }
                }
            }
        }
    }
    if (caught) { if (error) *error = caught; return nil; }
    return ret;
}

+ (void)cancelTask:(NSString *)taskId {
    if (taskId.length == 0 || !gJvm.load(std::memory_order_acquire)) return;
    @autoreleasepool {
        JNIEnv *env = GetEnv(nullptr);
        if (!env || !gCancelTaskMid) return;
        ScopedFrame frame(env, 8);
        jstring jTaskId = ToJString(env, taskId);
        if (!env->ExceptionCheck()) {
            env->CallStaticVoidMethod(gEngineClass, gCancelTaskMid, jTaskId);
        }
        NSError *exc = ConsumeJniException(env);
        if (exc) os_log_error(LegadoEngineLog(), "cancelTask failed: %{public}@", exc.localizedDescription);
    }
}

+ (void)updateRuntimeConfig:(NSString *)configJson {
    if (configJson.length == 0 || !gJvm.load(std::memory_order_acquire)) return;
    @autoreleasepool {
        JNIEnv *env = GetEnv(nullptr);
        if (!env || !gUpdateRuntimeConfigMid) return;
        ScopedFrame frame(env, 8);
        jstring jCfg = ToJString(env, configJson);
        if (!env->ExceptionCheck()) {
            env->CallStaticVoidMethod(gEngineClass, gUpdateRuntimeConfigMid, jCfg);
        }
        NSError *exc = ConsumeJniException(env);
        if (exc) os_log_error(LegadoEngineLog(), "updateRuntimeConfig failed: %{public}@", exc.localizedDescription);
    }
}

+ (void)trimMemory {
    if (!gJvm.load(std::memory_order_acquire)) return;
    @autoreleasepool {
        JNIEnv *env = GetEnv(nullptr);
        if (!env || !gTrimMemoryMid) return;
        env->CallStaticVoidMethod(gEngineClass, gTrimMemoryMid);
        NSError *exc = ConsumeJniException(env);
        if (exc) os_log_error(LegadoEngineLog(), "trimMemory failed: %{public}@", exc.localizedDescription);
    }
}

@end
