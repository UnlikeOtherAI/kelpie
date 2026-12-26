#import <Foundation/Foundation.h>

#import "CEFBridge.h"

#include "include/cef_api_versions.h"
#ifndef CEF_API_VERSION
#define CEF_API_VERSION CEF_API_VERSION_14600
#endif
#include "include/cef_api_hash.h"
#include "include/capi/cef_app_capi.h"
#include "include/capi/cef_browser_capi.h"
#include "include/capi/cef_client_capi.h"
#include "include/capi/cef_callback_capi.h"
#include "include/capi/cef_download_handler_capi.h"
#include "include/capi/cef_cookie_capi.h"
#include "include/capi/cef_devtools_message_observer_capi.h"
#include "include/capi/cef_request_context_capi.h"
#include "include/capi/cef_permission_handler_capi.h"
#include "include/capi/cef_request_handler_capi.h"
#include "include/capi/cef_frame_capi.h"
#include "include/capi/cef_registration_capi.h"
#include "include/internal/cef_time.h"

NS_ASSUME_NONNULL_BEGIN

typedef struct BridgeClient BridgeClient;
cef_download_handler_t *CEFBridgeCreateDownloadHandler(CEFBridge * _Nullable owner);
void CEFBridgeNullifyDownloadHandler(cef_download_handler_t *handler);

cef_main_args_t CEFBridgeMainArgs(void);
cef_string_t CEFBridgeStringCreate(NSString *value);
void CEFBridgeStringClear(cef_string_t *value);
NSString *CEFBridgeStringFromUserFree(cef_string_userfree_t _Nullable value);
NSString *CEFBridgeJSONStringForValue(id _Nullable value);
cef_basetime_t CEFBridgeBaseTimeFromDate(NSDate * _Nullable value);
/// YES once cef_initialize succeeded; CEF globals are unusable before that.
BOOL CEFBridgeIsCEFInitialized(void);
/// Resolved CEF cache root directory (`root_cache_path`), also used to discover saved profiles before initialization.
NSString *_Nullable CEFBridgeCacheRootPath(void);
/// Moves the profile earlier versions of the standalone app kept in the temporary folder,
/// which macOS empties at a restart along with every login in it. Keeps an existing `root`.
void CEFBridgeAdoptTemporaryProfile(NSString *temporary, NSString *root);
/// Clears the `SingletonLock` link (`<host>-<pid>`) an ended run left in the profile. Kelpie
/// never shuts CEF down, so every run leaves one, and Chromium refuses to start on a link made
/// under another host name; a Mac's host name changes with its network.
void CEFBridgeRemoveAbandonedProfileLock(NSString *root);
/// Purges any deferred `.kelpie-partition-trash` directory under `cacheRoot`.
void CEFBridgePurgePartitionTrash(NSString *cacheRoot);
/// Returns a retained `cef_request_context_t` for `partitionId`, or nullptr for the global store.
cef_request_context_t *_Nullable CEFBridgeCopyPartitionRequestContext(NSString *_Nullable partitionId);
/// Returns a retained `cef_cookie_manager_t` for `partitionId` (or the global manager when nil).
cef_cookie_manager_t *_Nullable CEFBridgeCopyPartitionCookieManager(NSString *_Nullable partitionId);
/// Tests only: the cookie bridge uses `manager` instead of CEF's global manager; NULL restores it.
void CEFBridgeUseCookieManagerForTesting(cef_cookie_manager_t *_Nullable manager);

BridgeClient *CEFBridgeCreateClient(CEFBridge * _Nullable owner);
cef_client_t *CEFBridgeClientHandle(BridgeClient *client);
/// Returns an add_ref'd cef_client_t* for CEF C API calls that adopt a reference.
cef_client_t *_Nullable CEFBridgeCopyClientHandle(BridgeClient *_Nullable client);
void CEFBridgeNullifyClientOwner(BridgeClient *client);
void CEFBridgeReleaseClient(BridgeClient *client);
cef_jsdialog_handler_t *CEFBridgeCreateJSDialogHandler(CEFBridge *owner);
int CEFBridgeRequestMicrophoneAccess(CEFBridge * _Nullable owner,
                                    NSString *origin,
                                    uint32_t permissions,
                                    cef_media_access_callback_t *callback);
void CEFBridgeNullifyJSDialogHandler(cef_jsdialog_handler_t *handler);
/// Cancels app links (`slack:`, `mailto:`) and hands eligible ones to the owner.
cef_request_handler_t *CEFBridgeCreateRequestHandler(CEFBridge * _Nullable owner);
void CEFBridgeNullifyRequestHandler(cef_request_handler_t *handler);
/// 1 when a new-window open was handed to the owner as a tab and must be cancelled.
int CEFBridgeOpenPopupAsTab(CEFBridge * _Nullable owner, const cef_string_t * _Nullable targetURL,
                            cef_window_open_disposition_t disposition);

/// Shared bounded CDP command transport; each result callback completes once.
void CEFBridgeSendDevToolsCommand(cef_browser_host_t *host,
                                NSString *method,
                                NSDictionary * _Nullable params,
                                void (^completion)(BOOL success, NSDictionary * _Nullable result));

/// Common control has an outer response deadline; only actual retirement completes this callback.
void CEFBridgeSendBrowserControlCommand(cef_browser_host_t *host,
                                        NSString *method,
                                        NSDictionary * _Nullable params,
                                        void (^completion)(BOOL success, NSDictionary * _Nullable result));
/// Called only from CEF's on_before_close; bridge deallocation is not renderer retirement.
void CEFBridgeRetireBrowserControlCommands(cef_browser_t *browser);

void CEFBridgeCaptureScreenshot(cef_browser_host_t *host,
                                CGSize logicalSize,
                                void (^ _Nullable completion)(NSData * _Nullable pngData));
void CEFBridgeInvalidateScreenshotCapture(cef_browser_t *browser);
void CEFBridgeInvalidateCookieObserver(cef_browser_t *browser);

@interface CEFBridge (SupportCallbacks)
- (nullable NSView *)cefBridgeParentView;
- (nullable cef_client_t *)cefBridgeCopyRetainedClientHandle;
- (void)cefBridgeDidCreateBrowser:(cef_browser_t *)browser;
- (void)cefBridgeWillCloseBrowser;
- (void)cefBridgeUpdateLoadingStateWithIsLoading:(BOOL)isLoading
                                       canGoBack:(BOOL)canGoBack
                                    canGoForward:(BOOL)canGoForward;
- (void)cefBridgeUpdateCurrentURL:(NSString *)url;
- (void)cefBridgeUpdateMainFrameHTTPStatusCode:(NSInteger)statusCode;
- (void)cefBridgeUpdateCurrentTitle:(NSString *)title;
- (void)cefBridgeUpdateLoadingProgress:(double)progress;
- (void)cefBridgeUpdateMediaAccessActive:(BOOL)active;
- (void)cefBridgeDidFailLoadWithErrorCode:(NSInteger)errorCode
                                errorText:(NSString *)errorText
                                failedURL:(NSString *)failedURL;
- (void)cefBridgeResetAppLinkAllowance;
- (void)cefBridgeRequestAppLink:(NSURL *)url
                      requester:(nullable NSString *)requester
                       fromPage:(BOOL)fromPage
                    userGesture:(BOOL)userGesture;
- (void)cefBridgeHandleConsoleMessage:(NSString *)message
                               source:(NSString *)source
                                 line:(NSInteger)line
                                level:(NSString *)level;
@end

NS_ASSUME_NONNULL_END
