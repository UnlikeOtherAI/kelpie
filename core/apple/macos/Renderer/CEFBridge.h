#import <AppKit/AppKit.h>

/// Objective-C wrapper around CEF's C API for Swift interop.
/// This is intentionally thin — only the functionality we need.
NS_ASSUME_NONNULL_BEGIN

typedef void (^CEFBridgeJavaScriptDialogResolution)(BOOL accepted, NSString * _Nullable promptText);

typedef void (^CEFBridgeJavaScriptDialogHandler)(
    NSString *type,
    NSString *message,
    NSString * _Nullable defaultPromptText,
    CEFBridgeJavaScriptDialogResolution resolve
);

typedef void (^CEFBridgeMicrophoneHandler)(
    NSString *origin,
    BOOL (^stillCurrent)(void),
    void (^resolve)(BOOL allowed)
);

@interface CEFBridge : NSObject

/// Create a new browser instance.
/// @param parentView The NSView to host the browser.
/// @param url The initial URL to load.
/// @param identifier A unique identifier for this browser instance (tab UUID).
- (instancetype)initWithParentView:(NSView *)parentView
                               url:(NSString *)url
                        identifier:(NSString *)identifier;

/// Create a new browser instance with explicit initial visibility and optional
/// storage partition. When `initiallyHidden` is YES, the browser is created
/// hidden without stealing first-responder focus from the active tab.
- (nullable instancetype)initWithParentView:(NSView *)parentView
                               url:(NSString *)url
                        identifier:(NSString *)identifier
                   initiallyHidden:(BOOL)initiallyHidden
                         partition:(nullable NSString *)partition;

/// Create a bridge ready to adopt a CEF-created pop-up browser inside `parentView`.
/// Does not call `cef_browser_host_create_browser_sync`; CEF attaches the browser
/// via `OnBeforePopup` and `OnAfterCreated`.
- (instancetype)initForPopupWithParentView:(NSView *)parentView
                                       url:(nullable NSURL *)url
                                identifier:(NSString *)identifier;

/// Trigger a file download through this browser's session/partition.
- (void)startDownload:(NSString *)url;

/// Most recent main-frame load failure text, cleared on each new navigation.
- (nullable NSString *)lastNavigationError;

/// Clears any recorded main-frame load failure.
- (void)clearNavigationError;

/// Navigate to a URL.
- (void)loadURL:(NSString *)url;

/// Go back in history.
- (void)goBack;

/// Go forward in history.
- (void)goForward;

/// Reload the current page.
- (void)reload;

/// Reload the current page ignoring the HTTP cache.
- (void)reloadIgnoringCache;

/// Get the current URL.
- (NSString *)currentURL;

/// Get the current page title.
- (NSString *)currentTitle;

/// Whether the browser is loading.
- (BOOL)isLoading;
- (double)loadingProgress;

/// Whether the browser can go back.
- (BOOL)canGoBack;

/// Whether the browser can go forward.
- (BOOL)canGoForward;

/// Whether the page currently holds active camera or microphone media access.
- (BOOL)hasActiveMediaAccess;

/// Evaluate JavaScript and return the result via callback.
/// The callback receives the result as a JSON string, or nil on error.
/// Internal fixed browser control only; executes in a private Chromium world.
- (void)evaluateBrowserControl:(NSString *)expression
                 stillAvailable:(BOOL (^)(void))stillAvailable
                   completion:(void (^)(id _Nullable result, NSError * _Nullable error))completion;

- (void)evaluateJavaScript:(NSString *)script
                completion:(void (^ _Nonnull)(NSString * _Nullable result, NSError * _Nullable error))completion;

/// Retire the embedded browser by removing its CEF-owned child. Completion
/// runs after CEF's on_before_close callback has released the browser handles.
- (void)retireEmbeddedBrowserWithCompletion:(void (^)(void))completion;

/// Notify CEF that the browser view is hidden or visible.
/// Call with YES when the view is removed from any window,
/// NO when it is added back. This pauses CEF's rendering
/// pipeline while the view is detached and resumes it on reattach.
- (void)setHidden:(BOOL)hidden;

/// Ask the renderer's V8/Blink heap to shed cached memory while backgrounded.
- (void)purgeMemory;

// Cookie operations live in CEFBridge+Cookies.h.
// Screenshot/resize operations live in CEFBridge+Screenshot.h.

/// Set callback for navigation state changes.
@property (nonatomic, copy, nullable) void (^onStateChange)(void);

/// Set callback for console messages from the page.
@property (nonatomic, copy, nullable) void (^onConsoleMessage)(NSDictionary *message);

/// Set callback for JavaScript alert/confirm/prompt dialogs.
@property (nonatomic, copy, nullable) CEFBridgeJavaScriptDialogHandler onJavaScriptDialog;

/// Resolve a visible, main-frame microphone request through the host's permission policy.
@property (nonatomic, copy, nullable) CEFBridgeMicrophoneHandler onMicrophoneRequest;

/// A clicked link or `window.open` asked for a new tab. Chromium's own window
/// was cancelled; the host opens a tab for the URL.
@property (nonatomic, copy, nullable) void (^onOpenTab)(NSURL *url);
/// The page asked to open another app. Chromium's navigation was cancelled;
/// the host confirms with the person before handing the link to the OS.
@property (nonatomic, copy, nullable) void (^onAppLinkRequest)(NSURL *url, NSString *_Nullable requester);
/// Set callback for CEF dialog-state resets such as navigation cancellation.
@property (nonatomic, copy, nullable) void (^onJavaScriptDialogReset)(void);
/// Called synchronously on the CEF UI thread (main thread) when a TLS certificate fails verification.
/// Return YES to trust and continue the request, or NO to cancel and present Kelpie's warning.
@property (nonatomic, copy, nullable) BOOL (^onCertificateError)(NSDictionary *info);
/// Called synchronously on the CEF UI thread (main thread) when a page opens a pop-up window.
/// Return a popup `CEFBridge` to host the browser in a Kelpie-managed window, or nil to fall back.
@property (nonatomic, copy, nullable) CEFBridge * _Nullable (^onCreatePopup)(NSURL * _Nullable targetURL, CGSize suggestedSize);
/// Called on the main thread when CEF closes the browser (for example via `window.close()`).
@property (nonatomic, copy, nullable) void (^onBrowserClose)(void);

@end

@interface CEFBridge (Compatibility)
- (void)applyCompatibility:(NSDictionary<NSString *, id> *)params
                completion:(void (^)(BOOL success))completion;
@end

@interface CEFBridge (Navigation)
/// HTTP status code of the most recently completed main-frame document load.
- (NSInteger)mainFrameHTTPStatusCode;
/// Native main-frame load identity; changes even for same-URL reloads.
- (NSString *)documentVersion;
- (NSUInteger)documentNavigationCount;
@end

@interface CEFBridge (Lifecycle)

/// Initialize CEF. Must be called on the owner main thread before creating Chromium.
/// Returns YES if this process should continue as the main app,
/// NO if this is a helper subprocess (caller should exit).
+ (BOOL)initializeCEFWithUserAgent:(nullable NSString *)userAgent NS_SWIFT_NAME(initializeCEF(userAgent:));

/// Shut down CEF. Call before app termination.
+ (void)shutdownCEF;

/// Pump the CEF message loop. Call periodically from a timer.
+ (void)doMessageLoopWork;

/// Register a callback invoked when CEF schedules delayed message-pump work.
/// Replacing a fixed 60 Hz timer with demand-driven scheduling eliminates idle wakeups.
+ (void)setMessagePumpWorkScheduler:(nullable void (^)(int64_t delayMs))scheduler;

@end

NS_ASSUME_NONNULL_END
