#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Generic platform response returned from Swift stateless platform primitives to JVM.
/// Used for headless WKWebView load and interactive UI prompts.
@interface LegadoPlatformResponse : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *body;
@property (nonatomic, copy, nullable) NSData *bodyData;
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSArray<NSString *> *> *multiHeaders;
@property (nonatomic, assign) BOOL isRedirect;
@property (nonatomic, copy, nullable) NSString *cookieHeader;

- (instancetype)initWithUrl:(NSString *)url
                       body:(nullable NSString *)body
                   bodyData:(nullable NSData *)bodyData
                 statusCode:(NSInteger)statusCode
                    headers:(NSDictionary<NSString *, NSString *> *)headers
               multiHeaders:(nullable NSDictionary<NSString *, NSArray<NSString *> *> *)multiHeaders
                 isRedirect:(BOOL)isRedirect
               cookieHeader:(nullable NSString *)cookieHeader;
@end

/// Pure 5-primitive stateless iOS platform host protocol (Clean Architecture v3 Route B2).
/// ZERO HTTP fallback, ZERO Graphics JNI codec, ZERO Legado domain objects.
@protocol LegadoPlatformHost <NSObject>

/// 1. Stateless headless WKWebView load (all WebJs session & regex config supplied inside requestJson by JVM).
- (nullable LegadoPlatformResponse *)webViewLoadWithRequestJson:(NSString *)requestJson
                                                          error:(NSError * _Nullable * _Nullable)error;

/// 2. Pure interactive UI prompt ("captcha" with pre-downloaded imageData, "browser" with pre-resolved URL/headers/html, "toast", "openUrl", "copyText").
- (nullable LegadoPlatformResponse *)presentUiPromptWithKind:(NSString *)kind
                                                    metaJson:(nullable NSString *)metaJson
                                                  binaryData:(nullable NSData *)binaryData;

/// 3. WebKit cookie mirror ("sync", "clear", "clearAll") driven by JVM CookieStore.
- (nullable NSString *)webCookiesWithOp:(NSString *)op
                            payloadJson:(nullable NSString *)payloadJson;

/// 4. Stateless OS & SQLite host queries ("store.op", "entity.get", "deviceInfo", "evalPac", "icloudRoot", "uiAppearance").
- (nullable NSString *)platformQueryWithOp:(NSString *)op
                               payloadJson:(nullable NSString *)payloadJson;

/// 5. Unidirectional JVM -> Swift UI domain event stream.
- (void)onDomainEventWithTopic:(NSString *)topic
                   payloadJson:(nullable NSString *)payloadJson;

@end

/// Single minimal Objective-C entrypoint into the embedded OpenJDK Mobile Legado JVM.
@interface LegadoEngine : NSObject

/// Boots the embedded OpenJDK Mobile Zero VM, binds platform JNI, and configures persistent state directory.
+ (BOOL)initializeWithDataDir:(nullable NSString *)dataDirPath
                        error:(NSError * _Nullable * _Nullable)error;

/// Registers the process-wide stateless iOS platform host.
+ (void)registerDefaultHost:(nullable id<LegadoPlatformHost>)host;

/// Invokes a coarse-grained Legado domain action.
+ (nullable NSString *)invoke:(NSString *)action
                  payloadJson:(nullable NSString *)payloadJson
                         host:(nullable id<LegadoPlatformHost>)host
                       taskId:(nullable NSString *)taskId
                        error:(NSError * _Nullable * _Nullable)error;

/// Binary variant returning raw NSData (ZERO Base64 roundtrip).
+ (nullable NSData *)invokeBinary:(NSString *)action
                      payloadJson:(nullable NSString *)payloadJson
                        inputData:(nullable NSData *)inputData
                             host:(nullable id<LegadoPlatformHost>)host
                           taskId:(nullable NSString *)taskId
                            error:(NSError * _Nullable * _Nullable)error;

/// Cancels an in-flight JVM coroutine identified by taskId.
+ (void)cancelTask:(NSString *)taskId;

/// Pushes immutable runtime configuration snapshot (UA, androidId, sandbox, appearance) from Swift to JVM.
+ (void)updateRuntimeConfig:(NSString *)configJson;

/// Releases in-memory caches inside JVM.
+ (void)trimMemory;

@end

NS_ASSUME_NONNULL_END
