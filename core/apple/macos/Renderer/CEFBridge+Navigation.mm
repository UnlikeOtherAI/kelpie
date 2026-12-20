#import "CEFBridge_Internal.h"

/// Native main-frame state and identity are updated by CEF's load callbacks.
@implementation CEFBridge (Navigation)
- (void)cefBridgeUpdateLoadingStateWithIsLoading:(BOOL)isLoading
                                       canGoBack:(BOOL)canGoBack
                                    canGoForward:(BOOL)canGoForward {
    if (isLoading && !_isLoading) _loadingProgress = 0;
    _isLoading = isLoading;
    cef_browser_t *browser = [self activeBrowser];
    if (browser != nullptr) {
        _canGoBack = browser->can_go_back ? browser->can_go_back(browser) != 0 : canGoBack;
        _canGoForward = browser->can_go_forward ? browser->can_go_forward(browser) != 0 : canGoForward;
    } else {
        _canGoBack = canGoBack;
        _canGoForward = canGoForward;
    }
    CEFBridgeNotifyStateChange(self);
}

- (void)cefBridgeUpdateCurrentURL:(NSString *)url {
    _currentURL = url ?: @"";
    CEFBridgeNotifyStateChange(self);
}

- (void)cefBridgeUpdateMainFrameHTTPStatusCode:(NSInteger)statusCode {
    _mainFrameHTTPStatusCode = statusCode;
    if (statusCode == 0) {
        @synchronized (self) { _lastNavigationError = nil; _mediaAccessActive = NO; }
        [self cancelPendingMicrophoneAccess];
        [self cefBridgeResetAppLinkAllowance];
        @synchronized (self) { _documentVersion = NSUUID.UUID.UUIDString; ++_documentNavigationCount; }
    }
}

- (void)cefBridgeDidFailLoadWithErrorCode:(NSInteger)errorCode
                                errorText:(NSString *)errorText
                                failedURL:(NSString *)failedURL {
    // Ignore benign cancellations (ERR_ABORTED = -3) and TLS cert errors (-299..-200)
    // which are handled through onCertificateError -> CertificateWarning.
    if (errorCode == -3 || (errorCode <= -200 && errorCode >= -299)) { return; }
    NSString *detail = errorText.length > 0 ? errorText : [NSString stringWithFormat:@"CEF error %ld", (long)errorCode];
    NSString *message = failedURL.length > 0
        ? [NSString stringWithFormat:@"Failed to load %@: %@", failedURL, detail]
        : detail;
    @synchronized (self) {
        _lastNavigationError = message;
    }
    _isLoading = NO;
    CEFBridgeNotifyStateChange(self);
}

- (NSString *)documentVersion {
    @synchronized (self) {
        if (!_documentVersion) _documentVersion = NSUUID.UUID.UUIDString;
        return _documentVersion;
    }
}

- (NSUInteger)documentNavigationCount {
    @synchronized (self) { return _documentNavigationCount; }
}

- (NSInteger)mainFrameHTTPStatusCode { return _mainFrameHTTPStatusCode; }

- (void)cefBridgeUpdateCurrentTitle:(NSString *)title {
    _currentTitle = title ?: @"";
    CEFBridgeNotifyStateChange(self);
}

- (double)loadingProgress { return _loadingProgress; }

- (void)cefBridgeUpdateLoadingProgress:(double)progress {
    _loadingProgress = progress;
    CEFBridgeNotifyStateChange(self);
}

- (BOOL)hasActiveMediaAccess {
    @synchronized (self) { return _mediaAccessActive; }
}

- (void)cefBridgeUpdateMediaAccessActive:(BOOL)active {
    @synchronized (self) { _mediaAccessActive = active; }
}
@end
