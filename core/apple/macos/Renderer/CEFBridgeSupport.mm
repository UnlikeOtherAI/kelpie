#import "CEFBridgeSupport.h"

#import <crt_externs.h>

#include <atomic>
#include <mutex>
#include <stddef.h>
#include <string.h>
#include <unordered_map>

static inline NSString *StringFromCEFString(const cef_string_t *value) {
    if (value == nullptr || value->str == nullptr || value->length == 0) {
        return @"";
    }
    return [[NSString alloc] initWithCharacters:(const unichar *)value->str length:value->length];
}

static char **sAugmentedArgv = nullptr;
static int sAugmentedArgc = 0;
static const char *kUseMockKeychainArg = "--use-mock-keychain";

cef_main_args_t CEFBridgeMainArgs(void) {
    if (sAugmentedArgv == nullptr) {
        int origArgc = *_NSGetArgc();
        char **origArgv = *_NSGetArgv();
        // Inject --use-mock-keychain to prevent Keychain password prompts.
        sAugmentedArgc = origArgc + 2;
        sAugmentedArgv = (char **)calloc(sAugmentedArgc + 1, sizeof(char *));
        for (int i = 0; i < origArgc; i++) {
            sAugmentedArgv[i] = origArgv[i];
        }
        sAugmentedArgv[origArgc] = (char *)kUseMockKeychainArg;
        // Login providers can relay a click asynchronously from an iframe.
        sAugmentedArgv[origArgc + 1] = const_cast<char *>("--disable-popup-blocking");
    }
    cef_main_args_t args = {};
    args.argc = sAugmentedArgc;
    args.argv = sAugmentedArgv;
    return args;
}

cef_string_t CEFBridgeStringCreate(NSString *value) {
    cef_string_t result = {};
    const char *utf8 = value.length > 0 ? value.UTF8String : "";
    cef_string_utf8_to_utf16(utf8, strlen(utf8), &result);
    return result;
}

void CEFBridgeStringClear(cef_string_t *value) {
    if (value != nullptr) {
        cef_string_clear(value);
    }
}

NSString *CEFBridgeStringFromUserFree(cef_string_userfree_t value) {
    if (value == nullptr) {
        return @"";
    }
    NSString *result = StringFromCEFString(value);
    cef_string_userfree_free(value);
    return result;
}

NSString *CEFBridgeJSONStringForValue(id value) {
    id jsonValue = value ?: [NSNull null];
    if ([NSJSONSerialization isValidJSONObject:jsonValue]) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:jsonValue options:0 error:nil];
        if (data != nil) {
            return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
    }

    NSData *wrapped = [NSJSONSerialization dataWithJSONObject:@[jsonValue] options:0 error:nil];
    if (wrapped == nil) {
        return @"null";
    }
    NSString *string = [[NSString alloc] initWithData:wrapped encoding:NSUTF8StringEncoding];
    if (string.length >= 2 && [string hasPrefix:@"["] && [string hasSuffix:@"]"]) {
        return [string substringWithRange:NSMakeRange(1, string.length - 2)];
    }
    return string ?: @"null";
}

cef_basetime_t CEFBridgeBaseTimeFromDate(NSDate *value) {
    cef_basetime_t result = {};
    if (value == nil) {
        return result;
    }
    cef_time_t encoded = {};
    if (!cef_time_from_doublet(value.timeIntervalSince1970, &encoded)) {
        return result;
    }
    cef_time_to_basetime(&encoded, &result);
    return result;
}

template <typename T>
static inline T *StructFromBase(cef_base_ref_counted_t *base, size_t offset) {
    return reinterpret_cast<T *>(reinterpret_cast<uint8_t *>(base) - offset);
}

struct RefCountedState {
    std::atomic<int> count;
};

template <typename T>
static void AddRefImpl(cef_base_ref_counted_t *base, size_t offset) {
    StructFromBase<T>(base, offset)->ref.count.fetch_add(1, std::memory_order_relaxed);
}

template <typename T>
static int ReleaseImpl(cef_base_ref_counted_t *base, size_t offset) {
    T *object = StructFromBase<T>(base, offset);
    if (object->ref.count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        delete object;
        return 1;
    }
    return 0;
}

template <typename T>
static int HasOneRefImpl(cef_base_ref_counted_t *base, size_t offset) {
    return StructFromBase<T>(base, offset)->ref.count.load(std::memory_order_acquire) == 1 ? 1 : 0;
}

template <typename T>
static int HasAtLeastOneRefImpl(cef_base_ref_counted_t *base, size_t offset) {
    return StructFromBase<T>(base, offset)->ref.count.load(std::memory_order_acquire) >= 1 ? 1 : 0;
}

struct LifeSpanHandler {
    cef_life_span_handler_t handler;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
};

struct LoadHandler {
    cef_load_handler_t handler;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
};

struct DisplayHandler {
    cef_display_handler_t handler;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
};

struct FrameHandler {
    cef_frame_handler_t handler;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
};

struct PermissionHandler {
    cef_permission_handler_t handler;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
};

struct BridgeClient {
    cef_client_t client;
    RefCountedState ref;
    __unsafe_unretained CEFBridge *owner;
    LifeSpanHandler *lifeSpan;
    LoadHandler *load;
    DisplayHandler *display;
    FrameHandler *frame;
    cef_jsdialog_handler_t *jsDialog;
    cef_download_handler_t *download;
    PermissionHandler *permission;
    cef_request_handler_t *request;
};

struct DevToolsScreenshotObserver {
    cef_dev_tools_message_observer_t observer;
    RefCountedState ref;
    __strong NSMutableDictionary<NSNumber *, id> *pendingCompletions;
    std::atomic<int> nextMessageID;
    cef_registration_t *registration;
    int browserID;
};

struct DevToolsCookieObserver {
    cef_dev_tools_message_observer_t observer;
    RefCountedState ref;
    __strong NSMutableDictionary<NSNumber *, id> *pendingCompletions;
    NSMutableSet<NSNumber *> *retirementCompletions;
    std::atomic<int> nextMessageID;
    cef_registration_t *registration;
    int browserID;
};

static std::mutex sDevToolsScreenshotObserversMutex;
static std::unordered_map<int, DevToolsScreenshotObserver *> sDevToolsScreenshotObservers;
static std::mutex sDevToolsCookieObserversMutex;
static std::unordered_map<int, DevToolsCookieObserver *> sDevToolsCookieObservers;

#define DEFINE_REFCOUNTED_FUNCS(Type, field, Prefix) \
    static void Prefix##AddRef(cef_base_ref_counted_t *base) { AddRefImpl<Type>(base, offsetof(Type, field)); } \
    static int Prefix##Release(cef_base_ref_counted_t *base) { return ReleaseImpl<Type>(base, offsetof(Type, field)); } \
    static int Prefix##HasOneRef(cef_base_ref_counted_t *base) { return HasOneRefImpl<Type>(base, offsetof(Type, field)); } \
    static int Prefix##HasAtLeastOneRef(cef_base_ref_counted_t *base) { return HasAtLeastOneRefImpl<Type>(base, offsetof(Type, field)); }

DEFINE_REFCOUNTED_FUNCS(LifeSpanHandler, handler, LifeSpan)
DEFINE_REFCOUNTED_FUNCS(LoadHandler, handler, Load)
DEFINE_REFCOUNTED_FUNCS(DisplayHandler, handler, Display)
DEFINE_REFCOUNTED_FUNCS(FrameHandler, handler, Frame)
DEFINE_REFCOUNTED_FUNCS(PermissionHandler, handler, Permission)
static void DevToolsScreenshotAddRef(cef_base_ref_counted_t *base) {
    AddRefImpl<DevToolsScreenshotObserver>(base, offsetof(DevToolsScreenshotObserver, observer));
}

static int DevToolsScreenshotRelease(cef_base_ref_counted_t *base) {
    DevToolsScreenshotObserver *observer = StructFromBase<DevToolsScreenshotObserver>(base, offsetof(DevToolsScreenshotObserver, observer));
    if (observer->ref.count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        if (observer->registration != nullptr) {
            observer->registration->base.release(&observer->registration->base);
            observer->registration = nullptr;
        }
        observer->pendingCompletions = nil;
        delete observer;
        return 1;
    }
    return 0;
}

static int DevToolsScreenshotHasOneRef(cef_base_ref_counted_t *base) {
    return HasOneRefImpl<DevToolsScreenshotObserver>(base, offsetof(DevToolsScreenshotObserver, observer));
}

static int DevToolsScreenshotHasAtLeastOneRef(cef_base_ref_counted_t *base) {
    return HasAtLeastOneRefImpl<DevToolsScreenshotObserver>(base, offsetof(DevToolsScreenshotObserver, observer));
}

static void DevToolsCookieAddRef(cef_base_ref_counted_t *base) {
    AddRefImpl<DevToolsCookieObserver>(base, offsetof(DevToolsCookieObserver, observer));
}

static int DevToolsCookieRelease(cef_base_ref_counted_t *base) {
    DevToolsCookieObserver *observer = StructFromBase<DevToolsCookieObserver>(base, offsetof(DevToolsCookieObserver, observer));
    if (observer->ref.count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        if (observer->registration != nullptr) {
            observer->registration->base.release(&observer->registration->base);
            observer->registration = nullptr;
        }
        observer->pendingCompletions = nil;
        delete observer;
        return 1;
    }
    return 0;
}

static int DevToolsCookieHasOneRef(cef_base_ref_counted_t *base) {
    return HasOneRefImpl<DevToolsCookieObserver>(base, offsetof(DevToolsCookieObserver, observer));
}

static int DevToolsCookieHasAtLeastOneRef(cef_base_ref_counted_t *base) {
    return HasAtLeastOneRefImpl<DevToolsCookieObserver>(base, offsetof(DevToolsCookieObserver, observer));
}

static cef_life_span_handler_t *GetLifeSpanHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->lifeSpan == nullptr) {
        return nullptr;
    }
    client->lifeSpan->handler.base.add_ref(&client->lifeSpan->handler.base);
    return &client->lifeSpan->handler;
}

static cef_load_handler_t *GetLoadHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->load == nullptr) {
        return nullptr;
    }
    client->load->handler.base.add_ref(&client->load->handler.base);
    return &client->load->handler;
}

static cef_display_handler_t *GetDisplayHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->display == nullptr) {
        return nullptr;
    }
    client->display->handler.base.add_ref(&client->display->handler.base);
    return &client->display->handler;
}

static cef_frame_handler_t *GetFrameHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->frame == nullptr) {
        return nullptr;
    }
    client->frame->handler.base.add_ref(&client->frame->handler.base);
    return &client->frame->handler;
}

static cef_download_handler_t *GetDownloadHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->download == nullptr) { return nullptr; }
    client->download->base.add_ref(&client->download->base);
    return client->download;
}

static cef_jsdialog_handler_t *GetJSDialogHandler(cef_client_t *self) {
    BridgeClient *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->jsDialog == nullptr) {
        return nullptr;
    }
    client->jsDialog->base.add_ref(&client->jsDialog->base);
    return client->jsDialog;
}

static cef_request_handler_t *GetRequestHandler(cef_client_t *self) {
    auto *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->request == nullptr) return nullptr;
    client->request->base.add_ref(&client->request->base);
    return client->request;
}

static cef_permission_handler_t *GetPermissionHandler(cef_client_t *self) {
    auto *client = StructFromBase<BridgeClient>(&self->base, offsetof(BridgeClient, client));
    if (client->permission == nullptr) {
        return nullptr;
    }
    auto *handler = &client->permission->handler;
    handler->base.add_ref(&handler->base);
    return handler;
}

static int OnRequestMediaAccess(cef_permission_handler_t *self, cef_browser_t *browser, cef_frame_t *frame,
                                const cef_string_t *origin, uint32_t permissions,
                                cef_media_access_callback_t *callback) {
    auto *handler = StructFromBase<PermissionHandler>(&self->base, offsetof(PermissionHandler, handler));
    const BOOL mainFrame = frame && frame->is_main(frame);
    const int handled = CEFBridgeRequestMicrophoneAccess(
        handler->owner, mainFrame ? StringFromCEFString(origin) : nil, permissions, callback);
    // The C API transfers one reference to each ref-counted callback argument.
    // The prompt holds its own reference only while a decision is pending.
    if (browser) browser->base.release(&browser->base);
    if (frame) frame->base.release(&frame->base);
    callback->base.release(&callback->base);
    return handled;
}

static void ClientAddRef(cef_base_ref_counted_t *base) {
    AddRefImpl<BridgeClient>(base, offsetof(BridgeClient, client));
}

static int ClientRelease(cef_base_ref_counted_t *base) {
    BridgeClient *client = StructFromBase<BridgeClient>(base, offsetof(BridgeClient, client));
    if (client->ref.count.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        if (client->lifeSpan != nullptr) {
            client->lifeSpan->handler.base.release(&client->lifeSpan->handler.base);
            client->lifeSpan = nullptr;
        }
        if (client->load != nullptr) {
            client->load->handler.base.release(&client->load->handler.base);
            client->load = nullptr;
        }
        if (client->display != nullptr) {
            client->display->handler.base.release(&client->display->handler.base);
            client->display = nullptr;
        }
        if (client->frame != nullptr) {
            client->frame->handler.base.release(&client->frame->handler.base);
            client->frame = nullptr;
        }
        if (client->jsDialog != nullptr) {
            client->jsDialog->base.release(&client->jsDialog->base);
            client->jsDialog = nullptr;
        }
        if (client->download != nullptr) {
            client->download->base.release(&client->download->base);
            client->download = nullptr;
        }
        if (client->request != nullptr) {
            client->request->base.release(&client->request->base);
            client->request = nullptr;
        }
        if (client->permission != nullptr) {
            client->permission->handler.base.release(&client->permission->handler.base);
            client->permission = nullptr;
        }
        delete client;
        return 1;
    }
    return 0;
}

static int ClientHasOneRef(cef_base_ref_counted_t *base) {
    return HasOneRefImpl<BridgeClient>(base, offsetof(BridgeClient, client));
}

static int ClientHasAtLeastOneRef(cef_base_ref_counted_t *base) {
    return HasAtLeastOneRefImpl<BridgeClient>(base, offsetof(BridgeClient, client));
}

template <typename T>
static T *CreateHandler(CEFBridge *owner) {
    T *handler = new T();
    memset(handler, 0, sizeof(T));
    handler->ref.count = 1;
    handler->owner = owner;
    handler->handler.base.size = sizeof(handler->handler);
    return handler;
}

static int OnBeforePopup(cef_life_span_handler_t *self, cef_browser_t *browser, cef_frame_t *frame, int, const cef_string_t *targetURL, const cef_string_t *, cef_window_open_disposition_t disposition, int, const cef_popup_features_t *popupFeatures, cef_window_info_t *windowInfo, cef_client_t **client, cef_browser_settings_t *, cef_dictionary_value_t **, int *) {
    auto *handler = StructFromBase<LifeSpanHandler>(&self->base, offsetof(LifeSpanHandler, handler));
    if (CEFBridgeOpenPopupAsTab(handler->owner, targetURL, disposition)) {
        if (browser != nullptr) browser->base.release(&browser->base);
        if (frame != nullptr) frame->base.release(&frame->base);
        return 1;
    }
    if (handler->owner != nil && client != nullptr && windowInfo != nullptr) {
        CEFBridge * _Nullable (^createPopup)(NSURL * _Nullable, CGSize) = handler->owner.onCreatePopup;
        if (createPopup != nil) {
            NSString *urlString = StringFromCEFString(targetURL);
            NSURL *url = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
            CGSize suggestedSize = CGSizeMake(
                (popupFeatures != nullptr && popupFeatures->widthSet) ? popupFeatures->width : 0,
                (popupFeatures != nullptr && popupFeatures->heightSet) ? popupFeatures->height : 0
            );
            CEFBridge *popupBridge = createPopup(url, suggestedSize);
            if (popupBridge != nil) {
                NSView *parentView = [popupBridge cefBridgeParentView];
                cef_client_t *popupClient = [popupBridge cefBridgeCopyRetainedClientHandle];
                if (parentView != nil && popupClient != nullptr) {
                    NSRect bounds = parentView.bounds;
                    windowInfo->parent_view = (__bridge void *)parentView;
                    windowInfo->bounds.x = 0;
                    windowInfo->bounds.y = 0;
                    windowInfo->bounds.width = (int)NSWidth(bounds);
                    windowInfo->bounds.height = (int)NSHeight(bounds);
                    windowInfo->hidden = 0;
                    if (*client != nullptr) (*client)->base.release(&(*client)->base);
                    *client = popupClient;
                    if (browser != nullptr) browser->base.release(&browser->base);
                    if (frame != nullptr) frame->base.release(&frame->base);
                    return 0;
                }
                if (popupClient != nullptr) popupClient->base.release(&popupClient->base);
            }
        }
    }
    // CEF owns the real browsing context. A window without a tab owner must
    // never deliver its navigation and lifecycle callbacks into the opener.
    if (client != nullptr && handler->owner != nil) {
        if (*client != nullptr) (*client)->base.release(&(*client)->base);
        *client = CEFBridgeClientHandle(CEFBridgeCreateClient(nil));
    }
    if (browser != nullptr) browser->base.release(&browser->base);
    if (frame != nullptr) frame->base.release(&frame->base);
    return client == nullptr;
}

static void ReleaseBrowser(cef_browser_t *browser) {
    if (browser != nullptr) browser->base.release(&browser->base);
}

static void ReleaseFrame(cef_frame_t *frame) {
    if (frame != nullptr) frame->base.release(&frame->base);
}

static void OnAfterCreated(cef_life_span_handler_t *self, cef_browser_t *browser) {
    [StructFromBase<LifeSpanHandler>(&self->base, offsetof(LifeSpanHandler, handler))->owner cefBridgeDidCreateBrowser:browser];
    ReleaseBrowser(browser);
}

static int DoClose(cef_life_span_handler_t *, cef_browser_t *browser) {
    ReleaseBrowser(browser);
    return 0;
}

static void OnBeforeClose(cef_life_span_handler_t *self, cef_browser_t *browser) {
    CEFBridgeRetireBrowserControlCommands(browser);
    [StructFromBase<LifeSpanHandler>(&self->base, offsetof(LifeSpanHandler, handler))->owner cefBridgeWillCloseBrowser];
    ReleaseBrowser(browser);
}

static void OnLoadingStateChange(cef_load_handler_t *self, cef_browser_t *browser, int isLoading, int canGoBack, int canGoForward) {
    [StructFromBase<LoadHandler>(&self->base, offsetof(LoadHandler, handler))->owner
        cefBridgeUpdateLoadingStateWithIsLoading:isLoading != 0
                                     canGoBack:canGoBack != 0
                                  canGoForward:canGoForward != 0];
    ReleaseBrowser(browser);
}

static void OnLoadStart(cef_load_handler_t *self, cef_browser_t *browser, cef_frame_t *frame, cef_transition_type_t) {
    if (frame != nullptr && frame->is_main != nullptr && frame->is_main(frame)) {
        CEFBridge *owner = StructFromBase<LoadHandler>(&self->base, offsetof(LoadHandler, handler))->owner;
        // Reset the captured status so a stale value from the previous
        // navigation can't be recorded against this new document load.
        [owner cefBridgeUpdateMainFrameHTTPStatusCode:0];
        [owner cefBridgeUpdateCurrentURL:CEFBridgeStringFromUserFree(frame->get_url ? frame->get_url(frame) : nullptr)];
    }
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnLoadEnd(cef_load_handler_t *self, cef_browser_t *browser, cef_frame_t *frame, int httpStatusCode) {
    if (frame != nullptr && frame->is_main != nullptr && frame->is_main(frame)) {
        CEFBridge *owner = StructFromBase<LoadHandler>(&self->base, offsetof(LoadHandler, handler))->owner;
        [owner cefBridgeUpdateMainFrameHTTPStatusCode:httpStatusCode];
        [owner cefBridgeUpdateCurrentURL:CEFBridgeStringFromUserFree(frame->get_url ? frame->get_url(frame) : nullptr)];
        [owner cefBridgeUpdateLoadingStateWithIsLoading:NO canGoBack:NO canGoForward:NO];
    }
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnLoadError(cef_load_handler_t *self,
                        cef_browser_t *browser,
                        cef_frame_t *frame,
                        cef_errorcode_t errorCode,
                        const cef_string_t *errorText,
                        const cef_string_t *failedURL) {
    if (frame != nullptr && frame->is_main != nullptr && frame->is_main(frame)) {
        CEFBridge *owner = StructFromBase<LoadHandler>(&self->base, offsetof(LoadHandler, handler))->owner;
        [owner cefBridgeDidFailLoadWithErrorCode:(NSInteger)errorCode
                                       errorText:StringFromCEFString(errorText)
                                       failedURL:StringFromCEFString(failedURL)];
    }
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnAddressChange(cef_display_handler_t *self, cef_browser_t *browser, cef_frame_t *frame, const cef_string_t *url) {
    if (frame != nullptr && frame->is_main != nullptr && frame->is_main(frame)) {
        [StructFromBase<DisplayHandler>(&self->base, offsetof(DisplayHandler, handler))->owner
            cefBridgeUpdateCurrentURL:StringFromCEFString(url)];
    }
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnPopupAddressChange(cef_display_handler_t *, cef_browser_t *browser, cef_frame_t *frame, const cef_string_t *address) {
    if (frame != nullptr && frame->is_main(frame)) {
        NSURL *url = [NSURL URLWithString:StringFromCEFString(address)];
        NSString *title = @"Pop-up";
        if (url.host.length && ([url.scheme isEqualToString:@"https"] || [url.scheme isEqualToString:@"http"])) {
            NSString *port = url.port != nil ? [@":" stringByAppendingString:url.port.stringValue] : @"";
            title = [NSString stringWithFormat:@"%@://%@%@", url.scheme, url.host, port];
        }
        cef_browser_host_t *host = browser->get_host(browser);
        if (host != nullptr) {
            NSView *view = (__bridge NSView *)host->get_window_handle(host);
            view.window.title = title;
            host->base.release(&host->base);
        }
    }
    if (frame != nullptr) frame->base.release(&frame->base);
    if (browser != nullptr) browser->base.release(&browser->base);
}

static void OnTitleChange(cef_display_handler_t *self, cef_browser_t *browser, const cef_string_t *title) {
    [StructFromBase<DisplayHandler>(&self->base, offsetof(DisplayHandler, handler))->owner
        cefBridgeUpdateCurrentTitle:StringFromCEFString(title)];
    ReleaseBrowser(browser);
}

static void OnLoadingProgressChange(cef_display_handler_t *self, cef_browser_t *browser, double progress) {
    [StructFromBase<DisplayHandler>(&self->base, offsetof(DisplayHandler, handler))->owner
        cefBridgeUpdateLoadingProgress:progress];
    ReleaseBrowser(browser);
}

static void OnMediaAccessChange(cef_display_handler_t *self,
                                cef_browser_t *browser,
                                int hasVideoAccess,
                                int hasAudioAccess) {
    [StructFromBase<DisplayHandler>(&self->base, offsetof(DisplayHandler, handler))->owner
        cefBridgeUpdateMediaAccessActive:(hasVideoAccess != 0 || hasAudioAccess != 0)];
    ReleaseBrowser(browser);
}

static void LogFrameEvent(const char *event, cef_browser_t *browser, cef_frame_t *frame, int reattached) {
#if DEBUG
    @autoreleasepool {
        const int browserID = browser != nullptr && browser->get_identifier != nullptr ? browser->get_identifier(browser) : 0;
        const int browserValid = browser != nullptr && browser->is_valid != nullptr ? browser->is_valid(browser) : 0;
        const int frameValid = frame != nullptr && frame->is_valid != nullptr ? frame->is_valid(frame) : 0;
        const int frameMain = frame != nullptr && frame->is_main != nullptr ? frame->is_main(frame) : 0;
        NSString *frameID = frame != nullptr && frame->get_identifier != nullptr
            ? CEFBridgeStringFromUserFree(frame->get_identifier(frame))
            : @"";
        NSString *frameURL = frame != nullptr && frame->get_url != nullptr
            ? CEFBridgeStringFromUserFree(frame->get_url(frame))
            : @"";
        fprintf(
            stderr,
            "[CEFFrame] %s browser=%p(id=%d valid=%d) frame=%p(valid=%d main=%d id=%s url=%s) reattached=%d\n",
            event,
            browser,
            browserID,
            browserValid,
            frame,
            frameValid,
            frameMain,
            frameID.UTF8String ?: "",
            frameURL.UTF8String ?: "",
            reattached
        );
    }
#else
    (void)event; (void)browser; (void)frame; (void)reattached;
#endif
}

static void OnFrameCreated(cef_frame_handler_t *, cef_browser_t *browser, cef_frame_t *frame) {
    LogFrameEvent("created", browser, frame, 0);
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnFrameDestroyed(cef_frame_handler_t *, cef_browser_t *browser, cef_frame_t *frame) {
    LogFrameEvent("destroyed", browser, frame, 0);
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnFrameAttached(cef_frame_handler_t *, cef_browser_t *browser, cef_frame_t *frame, int reattached) {
    LogFrameEvent("attached", browser, frame, reattached);
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnFrameDetached(cef_frame_handler_t *, cef_browser_t *browser, cef_frame_t *frame) {
    LogFrameEvent("detached", browser, frame, 0);
    ReleaseFrame(frame);
    ReleaseBrowser(browser);
}

static void OnMainFrameChanged(cef_frame_handler_t *, cef_browser_t *browser, cef_frame_t *oldFrame, cef_frame_t *newFrame) {
    LogFrameEvent("main_changed_old", browser, oldFrame, 0);
    LogFrameEvent("main_changed_new", browser, newFrame, 0);
    ReleaseFrame(oldFrame);
    ReleaseFrame(newFrame);
    ReleaseBrowser(browser);
}

static int OnConsoleMessage(cef_display_handler_t *self, cef_browser_t *browser, cef_log_severity_t severity, const cef_string_t *message, const cef_string_t *source, int line) {
    NSString *level = @"log";
    if (severity == LOGSEVERITY_WARNING) level = @"warn";
    else if (severity == LOGSEVERITY_ERROR || severity == LOGSEVERITY_FATAL) level = @"error";
    else if (severity == LOGSEVERITY_INFO) level = @"info";
    else if (severity == LOGSEVERITY_VERBOSE) level = @"debug";
    [StructFromBase<DisplayHandler>(&self->base, offsetof(DisplayHandler, handler))->owner
        cefBridgeHandleConsoleMessage:StringFromCEFString(message)
                                   source:StringFromCEFString(source)
                                     line:line
                                    level:level];
    ReleaseBrowser(browser);
    return 0;
}

BridgeClient *CEFBridgeCreateClient(CEFBridge *owner) {
    BridgeClient *client = new BridgeClient();
    memset(client, 0, sizeof(BridgeClient));
    client->ref.count = 1;
    client->owner = owner;
    client->client.base.size = sizeof(client->client);
    client->client.base.add_ref = ClientAddRef;
    client->client.base.release = ClientRelease;
    client->client.base.has_one_ref = ClientHasOneRef;
    client->client.base.has_at_least_one_ref = ClientHasAtLeastOneRef;
    client->client.get_life_span_handler = GetLifeSpanHandler;
    client->client.get_load_handler = GetLoadHandler;
    client->client.get_display_handler = GetDisplayHandler;
    client->client.get_download_handler = GetDownloadHandler;
    client->client.get_frame_handler = GetFrameHandler;
    client->client.get_jsdialog_handler = GetJSDialogHandler;
    client->client.get_request_handler = GetRequestHandler;
    client->client.get_permission_handler = GetPermissionHandler;

    client->lifeSpan = CreateHandler<LifeSpanHandler>(owner);
    client->lifeSpan->handler.base.add_ref = LifeSpanAddRef;
    client->lifeSpan->handler.base.release = LifeSpanRelease;
    client->lifeSpan->handler.base.has_one_ref = LifeSpanHasOneRef;
    client->lifeSpan->handler.base.has_at_least_one_ref = LifeSpanHasAtLeastOneRef;
    client->lifeSpan->handler.on_before_popup = OnBeforePopup;
    client->lifeSpan->handler.on_after_created = OnAfterCreated;
    client->lifeSpan->handler.do_close = DoClose;
    client->lifeSpan->handler.on_before_close = OnBeforeClose;

    client->display = CreateHandler<DisplayHandler>(owner);
    client->display->handler.base.add_ref = DisplayAddRef;
    client->display->handler.base.release = DisplayRelease;
    client->display->handler.base.has_one_ref = DisplayHasOneRef;
    client->display->handler.base.has_at_least_one_ref = DisplayHasAtLeastOneRef;
    if (owner == nil) {
        client->client.get_load_handler = nullptr;
        client->client.get_frame_handler = nullptr;
        client->client.get_jsdialog_handler = nullptr;
        client->client.get_permission_handler = nullptr;
        client->download = CEFBridgeCreateDownloadHandler(nil);
        // An ownerless pop-up cannot ask the person, so its app links are dropped.
        client->request = CEFBridgeCreateRequestHandler(nil);
        client->lifeSpan->handler.on_after_created = nullptr;
        client->lifeSpan->handler.do_close = nullptr;
        client->lifeSpan->handler.on_before_close = nullptr;
        client->display->handler.on_address_change = OnPopupAddressChange;
        return client;
    }
    client->display->handler.on_address_change = OnAddressChange;
    client->display->handler.on_title_change = OnTitleChange;
    client->display->handler.on_loading_progress_change = OnLoadingProgressChange;
    client->display->handler.on_media_access_change = OnMediaAccessChange;
    client->display->handler.on_console_message = OnConsoleMessage;

    client->load = CreateHandler<LoadHandler>(owner);
    client->load->handler.base.add_ref = LoadAddRef;
    client->load->handler.base.release = LoadRelease;
    client->load->handler.base.has_one_ref = LoadHasOneRef;
    client->load->handler.base.has_at_least_one_ref = LoadHasAtLeastOneRef;
    client->load->handler.on_loading_state_change = OnLoadingStateChange;
    client->load->handler.on_load_start = OnLoadStart;
    client->load->handler.on_load_end = OnLoadEnd;
    client->load->handler.on_load_error = OnLoadError;

    client->frame = CreateHandler<FrameHandler>(owner);
    client->frame->handler.base.add_ref = FrameAddRef;
    client->frame->handler.base.release = FrameRelease;
    client->frame->handler.base.has_one_ref = FrameHasOneRef;
    client->frame->handler.base.has_at_least_one_ref = FrameHasAtLeastOneRef;
    client->frame->handler.on_frame_created = OnFrameCreated;
    client->frame->handler.on_frame_destroyed = OnFrameDestroyed;
    client->frame->handler.on_frame_attached = OnFrameAttached;
    client->frame->handler.on_frame_detached = OnFrameDetached;
    client->frame->handler.on_main_frame_changed = OnMainFrameChanged;

    client->jsDialog = CEFBridgeCreateJSDialogHandler(owner);
    client->download = CEFBridgeCreateDownloadHandler(owner);
    client->request = CEFBridgeCreateRequestHandler(owner);
    client->permission = CreateHandler<PermissionHandler>(owner);
    client->permission->handler.base.add_ref = PermissionAddRef;
    client->permission->handler.base.release = PermissionRelease;
    client->permission->handler.base.has_one_ref = PermissionHasOneRef;
    client->permission->handler.base.has_at_least_one_ref = PermissionHasAtLeastOneRef;
    client->permission->handler.on_request_media_access_permission = OnRequestMediaAccess;
    return client;
}

cef_client_t *CEFBridgeClientHandle(BridgeClient *client) {
    return client != nullptr ? &client->client : nullptr;
}

cef_client_t *CEFBridgeCopyClientHandle(BridgeClient *client) {
    if (client == nullptr) { return nullptr; }
    client->client.base.add_ref(&client->client.base);
    return &client->client;
}

void CEFBridgeNullifyClientOwner(BridgeClient *client) {
    if (client == nullptr) { return; }
    client->owner = nil;
    if (client->lifeSpan   != nullptr) { client->lifeSpan->owner   = nil; }
    if (client->load       != nullptr) { client->load->owner       = nil; }
    if (client->display    != nullptr) { client->display->owner    = nil; }
    if (client->frame      != nullptr) { client->frame->owner      = nil; }
    if (client->jsDialog   != nullptr) { CEFBridgeNullifyJSDialogHandler(client->jsDialog); }
    if (client->download   != nullptr) { CEFBridgeNullifyDownloadHandler(client->download); }
    if (client->request    != nullptr) { CEFBridgeNullifyRequestHandler(client->request); }
    if (client->permission != nullptr) { client->permission->owner = nil; }
}

void CEFBridgeReleaseClient(BridgeClient *client) {
    if (client != nullptr) {
        client->client.base.release(&client->client.base);
    }
}

static NSData *PNGDataFromDevToolsResult(const void *result, size_t resultSize) {
    if (result == nullptr || resultSize == 0) {
        return nil;
    }
    NSData *jsonData = [NSData dataWithBytes:result length:resultSize];
    NSDictionary *payload = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    NSString *base64 = [payload isKindOfClass:[NSDictionary class]] ? payload[@"data"] : nil;
    if (![base64 isKindOfClass:[NSString class]] || base64.length == 0) {
        return nil;
    }
    return [[NSData alloc] initWithBase64EncodedString:base64 options:0];
}

static NSDictionary *JSONObjectFromDevToolsResult(const void *result, size_t resultSize) {
    if (result == nullptr || resultSize == 0) {
        return nil;
    }
    NSData *jsonData = [NSData dataWithBytes:result length:resultSize];
    id payload = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
    return [payload isKindOfClass:[NSDictionary class]] ? payload : nil;
}

static int OnDevToolsScreenshotMessage(cef_dev_tools_message_observer_t *self,
                                       cef_browser_t *browser,
                                       const void *message,
                                       size_t messageSize);
static void OnDevToolsScreenshotResult(cef_dev_tools_message_observer_t *self,
                                       cef_browser_t *browser,
                                       int messageID,
                                       int success,
                                       const void *result,
                                       size_t resultSize);
static void OnDevToolsScreenshotEvent(cef_dev_tools_message_observer_t *self,
                                      cef_browser_t *browser,
                                      const cef_string_t *method,
                                      const void *params,
                                      size_t paramsSize);
static void OnDevToolsScreenshotAgentAttached(cef_dev_tools_message_observer_t *self,
                                              cef_browser_t *browser);
static void OnDevToolsScreenshotAgentDetached(cef_dev_tools_message_observer_t *self,
                                              cef_browser_t *browser);
static int OnDevToolsCookieMessage(cef_dev_tools_message_observer_t *self,
                                   cef_browser_t *browser,
                                   const void *message,
                                   size_t messageSize);
static void OnDevToolsCookieResult(cef_dev_tools_message_observer_t *self,
                                   cef_browser_t *browser,
                                   int messageID,
                                   int success,
                                   const void *result,
                                   size_t resultSize);
static void OnDevToolsCookieEvent(cef_dev_tools_message_observer_t *self,
                                  cef_browser_t *browser,
                                  const cef_string_t *method,
                                  const void *params,
                                  size_t paramsSize);
static void OnDevToolsCookieAgentAttached(cef_dev_tools_message_observer_t *self,
                                          cef_browser_t *browser);
static void OnDevToolsCookieAgentDetached(cef_dev_tools_message_observer_t *self,
                                          cef_browser_t *browser);

static void CompletePendingDevToolsScreenshot(DevToolsScreenshotObserver *observer, int messageID, NSData *pngData) {
    if (observer == nullptr || messageID == 0) {
        return;
    }

    NSNumber *key = @(messageID);
    void (^completion)(NSData * _Nullable) = nil;
    id stored = observer->pendingCompletions[key];
    if (stored != nil) {
        completion = [stored copy];
    }
    [observer->pendingCompletions removeObjectForKey:key];

    if (completion != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(pngData);
        });
    }
}

static void CompleteAllPendingDevToolsScreenshots(DevToolsScreenshotObserver *observer, NSData *pngData) {
    if (observer == nullptr || observer->pendingCompletions.count == 0) {
        return;
    }

    NSArray<NSNumber *> *keys = observer->pendingCompletions.allKeys;
    for (NSNumber *key in keys) {
        CompletePendingDevToolsScreenshot(observer, key.intValue, pngData);
    }
}

static void CompletePendingDevToolsCookieCommand(DevToolsCookieObserver *observer,
                                                 int messageID,
                                                 BOOL success,
                                                 NSDictionary *result) {
    if (observer == nullptr || messageID == 0) {
        return;
    }

    NSNumber *key = @(messageID);
    void (^completion)(BOOL success, NSDictionary *result) = nil;
    id stored = observer->pendingCompletions[key];
    if (stored != nil) {
        completion = [stored copy];
    }
    [observer->pendingCompletions removeObjectForKey:key];
    [observer->retirementCompletions removeObject:key];

    if (completion != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success, result);
        });
    }
}

static void CompleteAllPendingDevToolsCookieCommands(DevToolsCookieObserver *observer,
                                                     BOOL success,
                                                     NSDictionary *result,
                                                     BOOL rendererRetired = YES) {
    if (observer == nullptr || observer->pendingCompletions.count == 0) {
        return;
    }

    NSArray<NSNumber *> *keys = observer->pendingCompletions.allKeys;
    for (NSNumber *key in keys) {
        if (!rendererRetired && [observer->retirementCompletions containsObject:key]) { continue; }
        CompletePendingDevToolsCookieCommand(observer, key.intValue, success, result);
    }
}

static DevToolsScreenshotObserver *CreateDevToolsScreenshotObserver(void) {
    DevToolsScreenshotObserver *observer = new DevToolsScreenshotObserver();
    observer->ref.count = 1;
    observer->pendingCompletions = [NSMutableDictionary dictionary];
    observer->nextMessageID = 1;
    observer->registration = nullptr;
    observer->browserID = 0;
    observer->observer = {};
    observer->observer.base.size = sizeof(observer->observer);
    observer->observer.base.add_ref = DevToolsScreenshotAddRef;
    observer->observer.base.release = DevToolsScreenshotRelease;
    observer->observer.base.has_one_ref = DevToolsScreenshotHasOneRef;
    observer->observer.base.has_at_least_one_ref = DevToolsScreenshotHasAtLeastOneRef;
    observer->observer.on_dev_tools_message = OnDevToolsScreenshotMessage;
    observer->observer.on_dev_tools_method_result = OnDevToolsScreenshotResult;
    observer->observer.on_dev_tools_event = OnDevToolsScreenshotEvent;
    observer->observer.on_dev_tools_agent_attached = OnDevToolsScreenshotAgentAttached;
    observer->observer.on_dev_tools_agent_detached = OnDevToolsScreenshotAgentDetached;
    return observer;
}

static DevToolsCookieObserver *CreateDevToolsCookieObserver(void) {
    DevToolsCookieObserver *observer = new DevToolsCookieObserver();
    observer->ref.count = 1;
    observer->pendingCompletions = [NSMutableDictionary dictionary];
    observer->retirementCompletions = [NSMutableSet set];
    observer->nextMessageID = 1;
    observer->registration = nullptr;
    observer->browserID = 0;
    observer->observer = {};
    observer->observer.base.size = sizeof(observer->observer);
    observer->observer.base.add_ref = DevToolsCookieAddRef;
    observer->observer.base.release = DevToolsCookieRelease;
    observer->observer.base.has_one_ref = DevToolsCookieHasOneRef;
    observer->observer.base.has_at_least_one_ref = DevToolsCookieHasAtLeastOneRef;
    observer->observer.on_dev_tools_message = OnDevToolsCookieMessage;
    observer->observer.on_dev_tools_method_result = OnDevToolsCookieResult;
    observer->observer.on_dev_tools_event = OnDevToolsCookieEvent;
    observer->observer.on_dev_tools_agent_attached = OnDevToolsCookieAgentAttached;
    observer->observer.on_dev_tools_agent_detached = OnDevToolsCookieAgentDetached;
    return observer;
}

template <typename Observer>
static Observer *CopyDevToolsObserver(cef_browser_host_t *host, std::mutex& mutex,
                                      std::unordered_map<int, Observer *>& observers,
                                      Observer *(*create)()) {
    if (host == nullptr || host->get_browser == nullptr || host->add_dev_tools_message_observer == nullptr) {
        return nullptr;
    }

    cef_browser_t *browser = host->get_browser(host);
    if (browser == nullptr) {
        return nullptr;
    }

    const int browserID = browser->get_identifier != nullptr ? browser->get_identifier(browser) : 0;
    browser->base.release(&browser->base);
    if (browserID == 0) {
        return nullptr;
    }

    std::lock_guard<std::mutex> lock(mutex);
    if (auto it = observers.find(browserID); it != observers.end()) {
        it->second->observer.base.add_ref(&it->second->observer.base);
        return it->second;
    }

    Observer *observer = create();
    observer->browserID = browserID;
    // CEF takes a reference at the C API boundary. Keep the initial one for the registry.
    observer->observer.base.add_ref(&observer->observer.base);
    observer->registration = host->add_dev_tools_message_observer(host, &observer->observer);
    if (observer->registration == nullptr) {
        observer->observer.base.release(&observer->observer.base);
        return nullptr;
    }

    observers.emplace(browserID, observer);
    observer->observer.base.add_ref(&observer->observer.base);
    return observer;
}

static int OnDevToolsScreenshotMessage(cef_dev_tools_message_observer_t *, cef_browser_t *browser, const void *, size_t) {
    ReleaseBrowser(browser);
    return 0;
}

static void OnDevToolsScreenshotResult(cef_dev_tools_message_observer_t *self,
                                       cef_browser_t *browser,
                                       int messageID,
                                       int success,
                                       const void *result,
                                       size_t resultSize) {
    DevToolsScreenshotObserver *observer = StructFromBase<DevToolsScreenshotObserver>(&self->base, offsetof(DevToolsScreenshotObserver, observer));
    if (!success) {
        NSString *errorText = result != nullptr && resultSize > 0
            ? [[NSString alloc] initWithBytes:result length:resultSize encoding:NSUTF8StringEncoding]
            : @"<no error payload>";
        NSLog(@"[CEFBridge] DevTools screenshot failed id=%d error=%@", messageID, errorText);
        CompletePendingDevToolsScreenshot(observer, messageID, nil);
        ReleaseBrowser(browser);
        return;
    }
    CompletePendingDevToolsScreenshot(observer, messageID, PNGDataFromDevToolsResult(result, resultSize));
    ReleaseBrowser(browser);
}

static void OnDevToolsScreenshotEvent(cef_dev_tools_message_observer_t *,
                                      cef_browser_t *browser,
                                      const cef_string_t *,
                                      const void *,
                                      size_t) {
    ReleaseBrowser(browser);
}

static void OnDevToolsScreenshotAgentAttached(cef_dev_tools_message_observer_t *, cef_browser_t *browser) {
    ReleaseBrowser(browser);
}

static void OnDevToolsScreenshotAgentDetached(cef_dev_tools_message_observer_t *self, cef_browser_t *browser) {
    DevToolsScreenshotObserver *observer = StructFromBase<DevToolsScreenshotObserver>(&self->base, offsetof(DevToolsScreenshotObserver, observer));
    CompleteAllPendingDevToolsScreenshots(observer, nil);
    ReleaseBrowser(browser);
}

static int OnDevToolsCookieMessage(cef_dev_tools_message_observer_t *, cef_browser_t *browser, const void *, size_t) {
    ReleaseBrowser(browser);
    return 0;
}

static void OnDevToolsCookieResult(cef_dev_tools_message_observer_t *self,
                                   cef_browser_t *browser,
                                   int messageID,
                                   int success,
                                   const void *result,
                                   size_t resultSize) {
    DevToolsCookieObserver *observer = StructFromBase<DevToolsCookieObserver>(&self->base, offsetof(DevToolsCookieObserver, observer));
    NSDictionary *payload = JSONObjectFromDevToolsResult(result, resultSize);
    if (!success) {
        NSString *errorText = result != nullptr && resultSize > 0
            ? [[NSString alloc] initWithBytes:result length:resultSize encoding:NSUTF8StringEncoding]
            : @"<no error payload>";
        NSLog(@"[CEFBridge] DevTools cookie command failed id=%d error=%@", messageID, errorText);
    }
    CompletePendingDevToolsCookieCommand(observer, messageID, success != 0, payload);
    ReleaseBrowser(browser);
}

static void OnDevToolsCookieEvent(cef_dev_tools_message_observer_t *,
                                  cef_browser_t *browser,
                                  const cef_string_t *,
                                  const void *,
                                  size_t) {
    ReleaseBrowser(browser);
}

static void OnDevToolsCookieAgentAttached(cef_dev_tools_message_observer_t *, cef_browser_t *browser) {
    ReleaseBrowser(browser);
}

static void OnDevToolsCookieAgentDetached(cef_dev_tools_message_observer_t *self, cef_browser_t *browser) {
    DevToolsCookieObserver *observer = StructFromBase<DevToolsCookieObserver>(&self->base, offsetof(DevToolsCookieObserver, observer));
    CompleteAllPendingDevToolsCookieCommands(observer, NO, nil, NO);
    ReleaseBrowser(browser);
}

static void SendDevToolsCommand(cef_browser_host_t *host,
                                      NSString *method,
                                      NSDictionary *params,
                                      BOOL requireRetirement,
                                      void (^completion)(BOOL success, NSDictionary *result)) {
    if (host == nullptr || method.length == 0 || host->send_dev_tools_message == nullptr) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil);
            });
        }
        return;
    }

    DevToolsCookieObserver *observer = CopyDevToolsObserver(host, sDevToolsCookieObserversMutex,
        sDevToolsCookieObservers, CreateDevToolsCookieObserver);
    if (observer == nullptr) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil);
            });
        }
        return;
    }

    const int messageID = observer->nextMessageID.fetch_add(1, std::memory_order_relaxed);
    if (completion != nil) {
        observer->pendingCompletions[@(messageID)] = [completion copy];
        if (requireRetirement) { [observer->retirementCompletions addObject:@(messageID)]; }
    }

    NSDictionary *payload = @{
        @"id": @(messageID),
        @"method": method,
        @"params": params ?: @{}
    };
    NSData *payloadData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    const int submitted = payloadData != nil
        ? host->send_dev_tools_message(host, payloadData.bytes, payloadData.length)
        : 0;
    if (submitted == 0) {
        NSLog(@"[CEFBridge] DevTools cookie submit failed browserID=%d messageID=%d method=%@",
              observer->browserID,
              messageID,
              method);
        CompletePendingDevToolsCookieCommand(observer, messageID, NO, nil);
        observer->observer.base.release(&observer->observer.base);
        return;
    }

    if (!requireRetirement) {
        observer->observer.base.add_ref(&observer->observer.base);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            CompletePendingDevToolsCookieCommand(observer, messageID, NO, nil);
            observer->observer.base.release(&observer->observer.base);
        });
    }
    observer->observer.base.release(&observer->observer.base);
}

void CEFBridgeSendDevToolsCommand(cef_browser_host_t *host, NSString *method, NSDictionary *params,
                                void (^completion)(BOOL, NSDictionary *)) {
    SendDevToolsCommand(host, method, params, NO, completion);
}

void CEFBridgeSendBrowserControlCommand(cef_browser_host_t *host, NSString *method, NSDictionary *params,
                                      void (^completion)(BOOL, NSDictionary *)) {
    SendDevToolsCommand(host, method, params, YES, completion);
}

void CEFBridgeCaptureScreenshot(cef_browser_host_t *host,
                                CGSize logicalSize,
                                void (^completion)(NSData * _Nullable pngData)) {
    if (host == nullptr || logicalSize.width <= 0 || logicalSize.height <= 0) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil);
            });
        }
        return;
    }

    if (host->add_dev_tools_message_observer == nullptr || host->execute_dev_tools_method == nullptr) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil);
            });
        }
        return;
    }

    DevToolsScreenshotObserver *observer = CopyDevToolsObserver(host, sDevToolsScreenshotObserversMutex,
        sDevToolsScreenshotObservers, CreateDevToolsScreenshotObserver);
    if (observer == nullptr) {
        if (completion != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil);
            });
        }
        return;
    }

    const int messageID = observer->nextMessageID.fetch_add(1, std::memory_order_relaxed);
    if (completion != nil) {
        observer->pendingCompletions[@(messageID)] = [completion copy];
    }

    NSString *payload = [NSString stringWithFormat:
        @"{\"id\":%d,\"method\":\"Page.captureScreenshot\",\"params\":{\"format\":\"png\",\"captureBeyondViewport\":true,\"clip\":{\"x\":0,\"y\":0,\"width\":%.0f,\"height\":%.0f,\"scale\":1}}}",
        messageID,
        logicalSize.width,
        logicalSize.height
    ];
    NSData *payloadData = [payload dataUsingEncoding:NSUTF8StringEncoding];
    const int submitted = payloadData != nil && host->send_dev_tools_message != nullptr
        ? host->send_dev_tools_message(host, payloadData.bytes, payloadData.length)
        : 0;
    if (submitted == 0) {
        NSLog(@"[CEFBridge] DevTools screenshot submit failed browserID=%d messageID=%d",
              observer->browserID,
              messageID);
        CompletePendingDevToolsScreenshot(observer, messageID, nil);
        observer->observer.base.release(&observer->observer.base);
        return;
    }

    observer->observer.base.add_ref(&observer->observer.base);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CompletePendingDevToolsScreenshot(observer, messageID, nil);
        observer->observer.base.release(&observer->observer.base);
    });

    observer->observer.base.release(&observer->observer.base);
}

void CEFBridgeInvalidateScreenshotCapture(cef_browser_t *browser) {
    if (browser == nullptr || browser->get_identifier == nullptr) {
        return;
    }

    const int browserID = browser->get_identifier(browser);
    if (browserID == 0) {
        return;
    }

    DevToolsScreenshotObserver *observer = nullptr;
    {
        std::lock_guard<std::mutex> lock(sDevToolsScreenshotObserversMutex);
        if (auto it = sDevToolsScreenshotObservers.find(browserID); it != sDevToolsScreenshotObservers.end()) {
            observer = it->second;
            sDevToolsScreenshotObservers.erase(it);
        }
    }

    if (observer == nullptr) {
        return;
    }
    CompleteAllPendingDevToolsScreenshots(observer, nil);
    if (observer->registration != nullptr) {
        observer->registration->base.release(&observer->registration->base);
        observer->registration = nullptr;
    }
    observer->observer.base.release(&observer->observer.base);
}

static void InvalidateCookieObserver(cef_browser_t *browser, BOOL rendererRetired) {
    if (browser == nullptr || browser->get_identifier == nullptr) {
        return;
    }

    const int browserID = browser->get_identifier(browser);
    if (browserID == 0) {
        return;
    }

    DevToolsCookieObserver *observer = nullptr;
    {
        std::lock_guard<std::mutex> lock(sDevToolsCookieObserversMutex);
        if (auto it = sDevToolsCookieObservers.find(browserID); it != sDevToolsCookieObservers.end()) {
            observer = it->second;
            if (!rendererRetired && observer->retirementCompletions.count > 0) {
                CompleteAllPendingDevToolsCookieCommands(observer, NO, nil, NO);
                return;
            }
            sDevToolsCookieObservers.erase(it);
        }
    }

    if (observer == nullptr) {
        return;
    }
    CompleteAllPendingDevToolsCookieCommands(observer, NO, nil);
    if (observer->registration != nullptr) {
        observer->registration->base.release(&observer->registration->base);
        observer->registration = nullptr;
    }
    observer->observer.base.release(&observer->observer.base);
}

void CEFBridgeInvalidateCookieObserver(cef_browser_t *browser) {
    InvalidateCookieObserver(browser, NO);
}

void CEFBridgeRetireBrowserControlCommands(cef_browser_t *browser) {
    InvalidateCookieObserver(browser, YES);
}
