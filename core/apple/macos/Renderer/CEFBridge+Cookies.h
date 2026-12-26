#import "CEFBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// Cookie access to CEF's global cookie manager, implemented in CEFBridge+Cookies.mm.
///
/// Every Kelpie browser is created on CEF's global request context and CEF has no
/// partitions on macOS, so the global manager is the one Chromium cookie store. It needs
/// no browser view or DevTools session and reports real HttpOnly, Secure, SameSite and
/// expiry. Completions run on the main queue exactly once.
///
/// Cookie dictionaries use: `name`, `value`, `domain` (a leading dot marks a domain
/// cookie; no dot is host-only), `path`, `secure`, `httpOnly`, `sameSite`
/// (`Strict`, `Lax`, `None` or `Unspecified`; absent when CEF reports an unknown value)
/// and `expires` (Unix seconds as a double; absent for a session cookie).
@interface CEFBridge (Cookies)

/// YES once CEF has initialized (and, when `partition` is non-nil, its context exists).
+ (BOOL)isCookieStoreAvailableForPartition:(nullable NSString *)partition;

/// YES once CEF has initialized. Before that the global store cannot be reached.
+ (BOOL)isGlobalCookieStoreAvailable;

/// Visits every cookie in the global store or a named partition's store.
+ (void)visitCookiesForPartition:(nullable NSString *)partition
                      completion:(void (^)(BOOL complete, NSArray<NSDictionary<NSString *, id> *> *cookies))completion;

/// Visits the cookies that would be sent to `url`, HttpOnly ones included. Unlike a full
/// visit this never returns a partitioned (CHIPS) cookie.
+ (void)visitCookiesForURL:(NSString *)url
                 partition:(nullable NSString *)partition
                completion:(void (^)(BOOL complete, NSArray<NSDictionary<NSString *, id> *> *cookies))completion;

/// Writes the store's pending changes to disk.
+ (void)flushCookiesForPartition:(nullable NSString *)partition
                      completion:(void (^)(BOOL success))completion;

/// Visits every cookie. `complete` is YES only when CEF finished the visit; a refused
/// visit or a timeout reports NO with whatever was seen, never an invented empty store.
+ (void)visitGlobalCookiesWithCompletion:(void (^)(BOOL complete, NSArray<NSDictionary<NSString *, id> *> *cookies))completion;

/// Sets one cookie in the global store or a named partition's store.
+ (void)setCookie:(NSDictionary<NSString *, id> *)cookie
        partition:(nullable NSString *)partition
       completion:(void (^)(BOOL success))completion;

/// Sets one cookie through `SetCookie` with its exact attributes.
+ (void)setGlobalCookie:(NSDictionary<NSString *, id> *)cookie
             completion:(void (^)(BOOL success))completion;

/// Deletes matching cookies in the global store or a named partition's store.
+ (void)deleteCookiesMatching:(NSArray<NSDictionary<NSString *, NSString *> *> *)keys
                    partition:(nullable NSString *)partition
                   completion:(void (^)(BOOL complete, NSInteger deleted))completion;

/// Deletes every cookie whose domain (ignoring case), path and name equal one of `keys`
/// (dictionaries with `domain`, `path` and `name`) in one visit. `complete` is YES only
/// when CEF finished that visit.
+ (void)deleteGlobalCookiesMatching:(NSArray<NSDictionary<NSString *, NSString *> *> *)keys
                         completion:(void (^)(BOOL complete, NSInteger deleted))completion;

/// Deletes every cookie in the global store or a named partition's store.
+ (void)deleteAllCookiesForPartition:(nullable NSString *)partition
                          completion:(void (^)(BOOL success, NSInteger deleted))completion;

/// Deletes every cookie in the store.
+ (void)deleteAllGlobalCookiesWithCompletion:(void (^)(BOOL success, NSInteger deleted))completion;

@end

NS_ASSUME_NONNULL_END
