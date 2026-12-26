#import "CEFBridge_Internal.h"

#import <Foundation/Foundation.h>
#include <atomic>

static NSString *const kCEFBridgeErrorDomain = @"com.kelpie.browser.cef";
static NSString *const kEvalConsolePrefix = @"__kelpie_eval__:";

// Upper bound on how long a single evaluateJavaScript call may stay pending.
// The eval result is delivered back through the page's console (see the wrapped
// script in -evaluateJavaScript:completion:). That channel never fires if the
// script returns a never-resolving promise, the frame is torn down mid-eval, or
// the page replaces window.console.log (so Chromium's native console sink is
// never hit). Without a bound the continuation waits forever and the request
// hangs — see GitHub issues #23/#24. This is a safety backstop; normal evals
// complete in milliseconds.
static const NSTimeInterval kEvalTimeoutSeconds = 30.0;

@implementation CEFBridge

- (void)_finishEvalWithIdentifier:(NSString *)identifier result:(NSString *)result error:(NSError *)error {
    void (^completion)(NSString *, NSError *) = nil;
    @synchronized (self) {
        completion = _pendingEvalBlocks[identifier];
        [_pendingEvalBlocks removeObjectForKey:identifier];
    }
    if (completion == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(result, error);
    });
}

- (void)_failAllPendingEvalsWithError:(NSError *)error {
    NSArray *blocks = nil;
    @synchronized (self) {
        blocks = _pendingEvalBlocks.allValues;
        [_pendingEvalBlocks removeAllObjects];
    }
    for (id block in blocks) {
        void (^completion)(NSString *, NSError *) = block;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, error);
        });
    }
}

- (instancetype)initWithParentView:(NSView *)parentView
                               url:(NSString *)url
                        identifier:(NSString *)identifier {
    return [self initWithParentView:parentView url:url identifier:identifier initiallyHidden:NO partition:nil];
}

- (instancetype)initWithParentView:(NSView *)parentView
                               url:(NSString *)url
                        identifier:(NSString *)identifier
                   initiallyHidden:(BOOL)initiallyHidden
                         partition:(nullable NSString *)partition {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _parentView = parentView;
    _identifier = [identifier copy];
    _currentURL = url.length > 0 ? [url copy] : @"about:blank";
    _currentTitle = @"";
    _pendingEvalBlocks = [NSMutableDictionary dictionary];
    _pendingAgentDownloadURLs = [NSMutableSet set];
    _client = CEFBridgeCreateClient(self);

    cef_window_info_t windowInfo = {};
    windowInfo.size = sizeof(windowInfo);
    windowInfo.parent_view = (__bridge void *)parentView;
    NSRect parentBounds = parentView.bounds;
    windowInfo.bounds.x = 0;
    windowInfo.bounds.y = 0;
    windowInfo.bounds.width = (int)NSWidth(parentBounds);
    windowInfo.bounds.height = (int)NSHeight(parentBounds);
    windowInfo.hidden = initiallyHidden ? 1 : 0;

    cef_browser_settings_t settings = {};
    settings.size = sizeof(settings);

    // Preserve keyboard focus when creating a background Chromium tab so the
    // user's active tab or address field is never disturbed.
    NSWindow *hostWindow = initiallyHidden ? parentView.window : nil;
    NSResponder *previousResponder = hostWindow.firstResponder;

    cef_request_context_t *requestContext = CEFBridgeCopyPartitionRequestContext(partition);
    // CEF interprets a null request context as the ordinary browser session.
    if (partition.length > 0 && requestContext == nullptr) { return nil; }
    cef_string_t initialURL = CEFBridgeStringCreate(_currentURL);
    // CEF's C API adopts one owned reference to the cef_client_t* argument.
    // Retain a separate ref for CEF so `_client` stays valid until `-dealloc`.
    cef_browser_t *createdBrowser =
        cef_browser_host_create_browser_sync(&windowInfo, CEFBridgeCopyClientHandle(_client), &initialURL, &settings, nullptr, requestContext);
    CEFBridgeStringClear(&initialURL);

    if (initiallyHidden && hostWindow != nil && hostWindow.firstResponder != previousResponder) {
        [hostWindow makeFirstResponder:previousResponder];
    }

    @synchronized (self) {
        _createdBrowser = createdBrowser;
    }

    NSLog(
        @"[CEFBridge] create_browser_sync returned=%@ hidden=%d partition=%@ parentSubviews=%lu",
        CEFBridgeDescribeBrowser(createdBrowser),
        initiallyHidden ? 1 : 0,
        partition ?: @"<default>",
        (unsigned long)parentView.subviews.count
    );
    CEFBridgeLogBrowserHandles("create_browser_sync", _callbackBrowser, _createdBrowser, [self activeBrowser]);
    return self;
}

- (instancetype)initForPopupWithParentView:(NSView *)parentView
                                       url:(nullable NSURL *)url
                                identifier:(NSString *)identifier {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _parentView = parentView;
    _identifier = [identifier copy];
    _currentURL = url.absoluteString.length > 0 ? [url.absoluteString copy] : @"";
    _currentTitle = @"";
    _pendingEvalBlocks = [NSMutableDictionary dictionary];
    _pendingAgentDownloadURLs = [NSMutableSet set];
    _client = CEFBridgeCreateClient(self);
    return self;
}

- (nullable NSView *)cefBridgeParentView {
    return _parentView;
}

- (nullable cef_client_t *)cefBridgeCopyRetainedClientHandle {
    @synchronized (self) {
        return CEFBridgeCopyClientHandle(_client);
    }
}

- (void)retireEmbeddedBrowserWithCompletion:(void (^)(void))completion {
    @synchronized (self) {
        _browserCloseNotified = YES;
    }
    self.onBrowserClose = nil;
    [self cancelPendingMicrophoneAccess];
    cef_browser_host_t *host = CEFBridgeCopyBrowserHost([self activeBrowser]);
    if (host == nullptr) {
        completion();
        return;
    }
    NSView *parent = _parentView;
    NSView *child = host->get_window_handle ? (__bridge NSView *)host->get_window_handle(host) : nil;
    // The native CefBrowserHostView destructor calls WindowDestroyed. A force
    // close would instead schedule performClose: on the containing NSWindow.
    // Retain both the bridge and parent until on_before_close, even if the tab
    // store has already released the tab.
    _retirementCompletion = ^{
        (void)self;
        (void)parent;
        completion();
    };
    if (child != nil && child.superview != nil) {
        host->base.release(&host->base);
        [child removeFromSuperview];
        return;
    }
    if (host->close_browser != nullptr) {
        host->close_browser(host, 1);
    } else {
        _retirementCompletion = nil;
        completion();
    }
    host->base.release(&host->base);
}

- (void)setHidden:(BOOL)hidden {
    if (hidden) [self cancelPendingMicrophoneAccess];
    cef_browser_host_t *host = CEFBridgeCopyBrowserHost([self activeBrowser]);
    if (host == nullptr) { return; }
    if (host->was_hidden != nullptr) {
        host->was_hidden(host, hidden ? 1 : 0);
    }
    host->base.release(&host->base);
}

- (void)purgeMemory {
    cef_browser_host_t *host = CEFBridgeCopyBrowserHost([self activeBrowser]);
    if (host == nullptr) { return; }
    if (host->send_dev_tools_message != nullptr) {
        // Use a disjoint high message ID so GC replies never collide with cookie/screenshot
        // observers (which count from 1), and use HeapProfiler.collectGarbage rather than
        // Memory.forciblyPurgeJavaScriptMemory (which detaches Blink's WindowProxy).
        static std::atomic<int> sGCMessageID{0x40000000};
        const int msgID = sGCMessageID.fetch_add(1, std::memory_order_relaxed);
        NSString *payload = [NSString stringWithFormat:@"{\"id\":%d,\"method\":\"HeapProfiler.collectGarbage\"}", msgID];
        NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
        if (data != nil) {
            host->send_dev_tools_message(host, data.bytes, data.length);
        }
    }
    host->base.release(&host->base);
}

- (void)cancelPendingMicrophoneAccess {
    void (^cancel)(void) = _cancelMicrophoneRequest;
    if (cancel) cancel();
}

- (void)dealloc {
    [self cancelPendingMicrophoneAccess];
    // Resolve any still-pending evals so their continuations don't leak when the
    // bridge is torn down (e.g. renderer switch) before a result arrives.
    [self _failAllPendingEvalsWithError:[NSError
        errorWithDomain:kCEFBridgeErrorDomain
                   code:5
               userInfo:@{NSLocalizedDescriptionKey: @"CEF bridge released before evaluation completed"}]];
    @synchronized (self) {
        // Nil out all owner back-pointers before releasing CEF handles.
        // The 60 Hz message-loop timer can fire cef_do_message_loop_work()
        // between here and the next run-loop iteration, invoking callbacks
        // through these pointers. Clearing them first turns those callbacks
        // into safe no-ops instead of dangling-pointer crashes.
        CEFBridgeNullifyClientOwner(_client);
        if (_callbackBrowser != nullptr) {
            CEFBridgeInvalidateScreenshotCapture(_callbackBrowser);
            CEFBridgeInvalidateCookieObserver(_callbackBrowser);
        }
        if (_createdBrowser != nullptr) {
            CEFBridgeInvalidateScreenshotCapture(_createdBrowser);
            CEFBridgeInvalidateCookieObserver(_createdBrowser);
        }
        if (_callbackBrowser != nullptr) {
            _callbackBrowser->base.release(&_callbackBrowser->base);
            _callbackBrowser = nullptr;
        }
        if (_createdBrowser != nullptr) {
            _createdBrowser->base.release(&_createdBrowser->base);
            _createdBrowser = nullptr;
        }
        if (_client != nullptr) {
            CEFBridgeReleaseClient(_client);
            _client = nullptr;
        }
    }
}

- (cef_browser_t *)activeBrowser {
    @synchronized (self) {
        return _createdBrowser != nullptr ? _createdBrowser : _callbackBrowser;
    }
}

- (cef_frame_t *)copyMainFrame {
    cef_browser_t *browser = [self activeBrowser];
    if (browser == nullptr) {
        NSLog(@"[CEFBridge] mainFrame unavailable active=nil created=%@ callback=%@", CEFBridgeDescribeBrowser(_createdBrowser), CEFBridgeDescribeBrowser(_callbackBrowser));
        CEFBridgeLogBrowserHandles("main_frame_unavailable_nil", _callbackBrowser, _createdBrowser, browser);
        return nullptr;
    }

    cef_frame_t *frame = CEFBridgeCopyMainFrame(browser);
    if (frame == nullptr) {
        NSLog(@"[CEFBridge] mainFrame returned null active=%@ created=%@ callback=%@", CEFBridgeDescribeBrowser(browser), CEFBridgeDescribeBrowser(_createdBrowser), CEFBridgeDescribeBrowser(_callbackBrowser));
        CEFBridgeLogBrowserHandles("main_frame_unavailable_null", _callbackBrowser, _createdBrowser, browser);
    }
    return frame;
}

- (void)loadURL:(NSString *)url {
    _lastNavigationError = nil;
    cef_frame_t *frame = [self copyMainFrame];
    if (frame == nullptr || frame->load_url == nullptr) {
        if (frame != nullptr) {
            frame->base.release(&frame->base);
        }
        return;
    }

    cef_string_t value = CEFBridgeStringCreate(url ?: @"about:blank");
    frame->load_url(frame, &value);
    CEFBridgeStringClear(&value);
    frame->base.release(&frame->base);
}

- (void)startDownload:(NSString *)url {
    if (url.length == 0) { return; }
    cef_browser_host_t *host = CEFBridgeCopyBrowserHost([self activeBrowser]);
    if (host == nullptr || host->start_download == nullptr) {
        if (host != nullptr) { host->base.release(&host->base); }
        return;
    }
    @synchronized (self) {
        [_pendingAgentDownloadURLs addObject:url];
    }
    cef_string_t value = CEFBridgeStringCreate(url);
    host->start_download(host, &value);
    CEFBridgeStringClear(&value);
    host->base.release(&host->base);
}

- (nullable NSString *)lastNavigationError {
    @synchronized (self) { return _lastNavigationError; }
}

- (void)clearNavigationError {
    @synchronized (self) { _lastNavigationError = nil; }
}

- (void)goBack {
    @synchronized (self) {
        cef_browser_t *browser = [self activeBrowser];
        if (browser != nullptr && browser->go_back != nullptr) {
            browser->go_back(browser);
        }
    }
}

- (void)goForward {
    @synchronized (self) {
        cef_browser_t *browser = [self activeBrowser];
        if (browser != nullptr && browser->go_forward != nullptr) {
            browser->go_forward(browser);
        }
    }
}

- (void)reload {
    @synchronized (self) {
        cef_browser_t *browser = [self activeBrowser];
        if (browser != nullptr && browser->reload != nullptr) {
            browser->reload(browser);
        }
    }
}

- (void)reloadIgnoringCache {
    @synchronized (self) {
        cef_browser_t *browser = [self activeBrowser];
        if (browser != nullptr && browser->reload_ignore_cache != nullptr) {
            browser->reload_ignore_cache(browser);
        }
    }
}

- (NSString *)currentURL { return _currentURL ?: @""; }
- (NSString *)currentTitle { return _currentTitle ?: @""; }
- (BOOL)isLoading {
    cef_browser_t *browser = [self activeBrowser];
    return browser != nullptr && browser->is_loading != nullptr ? browser->is_loading(browser) != 0 : _isLoading;
}
- (BOOL)canGoBack {
    cef_browser_t *browser = [self activeBrowser];
    return browser != nullptr && browser->can_go_back != nullptr ? browser->can_go_back(browser) != 0 : _canGoBack;
}
- (BOOL)canGoForward {
    cef_browser_t *browser = [self activeBrowser];
    return browser != nullptr && browser->can_go_forward != nullptr ? browser->can_go_forward(browser) != 0 : _canGoForward;
}

- (void)evaluateJavaScript:(NSString *)script
                completion:(void (^)(NSString * _Nullable result, NSError * _Nullable error))completion {
    cef_frame_t *frame = [self copyMainFrame];
    if (frame == nullptr || frame->execute_java_script == nullptr) {
        if (frame != nullptr) {
            frame->base.release(&frame->base);
        }
        if (completion != nil) {
            completion(nil, [NSError errorWithDomain:kCEFBridgeErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: @"CEF browser frame is unavailable"}]);
        }
        return;
    }

    NSString *identifier;
    @synchronized (self) {
        // Both the id increment and the pending-block registration happen under
        // the lock so the eval bookkeeping stays consistent regardless of caller
        // thread (today every caller is on the @MainActor CEFRenderer).
        identifier = [NSString stringWithFormat:@"%@-%ld", _identifier ?: @"cef", (long)++_nextEvalID];
        if (completion != nil) {
            _pendingEvalBlocks[identifier] = [completion copy];
        }
    }
    if (completion != nil) {
        // Backstop: if the console result channel never delivers, resolve the
        // pending block with a timeout error so the caller's continuation can
        // never wait forever. -_finishEvalWithIdentifier: atomically removes the
        // block, so whichever fires first (real result or this timeout) wins and
        // the loser is a no-op — the completion runs exactly once.
        __weak CEFBridge *weakSelf = self;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kEvalTimeoutSeconds * NSEC_PER_SEC)),
            dispatch_get_main_queue(),
            ^{
                NSError *timeoutError = [NSError
                    errorWithDomain:kCEFBridgeErrorDomain
                               code:4
                           userInfo:@{NSLocalizedDescriptionKey: @"JavaScript evaluation timed out"}];
                [weakSelf _finishEvalWithIdentifier:identifier result:nil error:timeoutError];
            });
    }

    NSString *wrapped = [NSString stringWithFormat:
                         @"(function(){const __mId=%@;const __mScript=%@;Promise.resolve().then(function(){return (0,eval)(__mScript);}).then(function(value){try{console.log('%@'+JSON.stringify({id:__mId,ok:true,value:value===undefined?null:value}));}catch(error){console.log('%@'+JSON.stringify({id:__mId,ok:true,value:String(value)}));}}).catch(function(error){console.log('%@'+JSON.stringify({id:__mId,ok:false,error:String(error)}));});})();",
                         CEFBridgeJSONStringForValue(identifier),
                         CEFBridgeJSONStringForValue(script ?: @"undefined"),
                         kEvalConsolePrefix,
                         kEvalConsolePrefix,
                         kEvalConsolePrefix];

    cef_string_t code = CEFBridgeStringCreate(wrapped);
    cef_string_t sourceURL = CEFBridgeStringCreate(@"kelpie://evaluate.js");
    frame->execute_java_script(frame, &code, &sourceURL, 1);
    CEFBridgeStringClear(&code);
    CEFBridgeStringClear(&sourceURL);
    frame->base.release(&frame->base);
}

- (void)cefBridgeDidCreateBrowser:(cef_browser_t *)browser {
    if (browser == nullptr) {
        NSLog(@"[CEFBridge] didCreateBrowser browser=nil");
        return;
    }
    @synchronized (self) {
        _mediaAccessActive = NO;
        if (_callbackBrowser != nullptr) {
            _callbackBrowser->base.release(&_callbackBrowser->base);
        }
        _callbackBrowser = browser;
        browser->base.add_ref(&browser->base);
        _canGoBack = browser->can_go_back ? browser->can_go_back(browser) != 0 : NO;
        _canGoForward = browser->can_go_forward ? browser->can_go_forward(browser) != 0 : NO;
        _isLoading = browser->is_loading ? browser->is_loading(browser) != 0 : NO;
    }
    NSLog(
        @"[CEFBridge] didCreateBrowser callback=%@ created=%@ active=%@ parentSubviews=%lu",
        CEFBridgeDescribeBrowser(_callbackBrowser),
        CEFBridgeDescribeBrowser(_createdBrowser),
        CEFBridgeDescribeBrowser([self activeBrowser]),
        (unsigned long)_parentView.subviews.count
    );
    CEFBridgeLogBrowserHandles("did_create_browser", _callbackBrowser, _createdBrowser, [self activeBrowser]);
    CEFBridgeNotifyStateChange(self);
}

- (void)cefBridgeWillCloseBrowser {
    [self cancelPendingMicrophoneAccess];
    // The frame is going away, so any pending eval's console result can never
    // arrive. Resolve them now instead of leaving callers blocked until the
    // per-eval timeout fires.
    [self _failAllPendingEvalsWithError:[NSError
        errorWithDomain:kCEFBridgeErrorDomain
                   code:5
               userInfo:@{NSLocalizedDescriptionKey: @"CEF browser closed before evaluation completed"}]];
    @synchronized (self) {
        _mediaAccessActive = NO;
        if (_callbackBrowser != nullptr) {
            CEFBridgeInvalidateScreenshotCapture(_callbackBrowser);
            CEFBridgeInvalidateCookieObserver(_callbackBrowser);
        }
        if (_createdBrowser != nullptr) {
            CEFBridgeInvalidateScreenshotCapture(_createdBrowser);
            CEFBridgeInvalidateCookieObserver(_createdBrowser);
        }
        if (_callbackBrowser != nullptr) {
            _callbackBrowser->base.release(&_callbackBrowser->base);
            _callbackBrowser = nullptr;
        }
        if (_createdBrowser != nullptr) {
            _createdBrowser->base.release(&_createdBrowser->base);
            _createdBrowser = nullptr;
        }
    }
    if (_retirementCompletion != nil) {
        dispatch_async(dispatch_get_main_queue(), _retirementCompletion);
        _retirementCompletion = nil;
    }
    void (^onBrowserClose)(void) = nil;
    @synchronized (self) {
        if (!_browserCloseNotified) {
            _browserCloseNotified = YES;
            onBrowserClose = self.onBrowserClose;
            self.onBrowserClose = nil;
        }
    }
    if (onBrowserClose != nil) {
        dispatch_async(dispatch_get_main_queue(), onBrowserClose);
    }
}

@end
