import WebKit

/// JavaScript bridge that intercepts XMLHttpRequest and fetch to capture network traffic.
/// Must be injected BEFORE ConsoleHandler.bridgeScript (which masks messageHandlers).
enum NetworkBridge {
    @MainActor
    static let bridgeScript: WKUserScript = {
        let js = """
        (function() {
            var _post = window.webkit.messageHandlers.kelpieNetwork.postMessage.bind(
                window.webkit.messageHandlers.kelpieNetwork
            );

            var _maxBodyCaptureBytes = 10000;
            var _maxCloneContentLength = 262144;

            function shouldCaptureBody(contentType, contentLength) {
                var lower = (contentType || '').toLowerCase();
                if (lower.indexOf('text/event-stream') !== -1) return false;
                if (contentLength > _maxCloneContentLength) return false;
                if (lower.indexOf('image/') === 0 || lower.indexOf('video/') === 0 ||
                    lower.indexOf('audio/') === 0 || lower.indexOf('font/') === 0 ||
                    lower.indexOf('application/octet-stream') !== -1 ||
                    lower.indexOf('application/wasm') !== -1 ||
                    lower.indexOf('application/pdf') !== -1 ||
                    lower.indexOf('application/zip') !== -1) {
                    return false;
                }
                return true;
            }

            function requestUrl(input) {
                try {
                    var url = new URL(input instanceof Request ? input.url : input, document.baseURI);
                    url.hash = '';
                    return url.href;
                } catch(e) { return ''; }
            }

            function requestMethod(method) {
                var upper = String(method).toUpperCase();
                return ['DELETE', 'GET', 'HEAD', 'OPTIONS', 'POST', 'PUT'].includes(upper) ? upper : String(method);
            }

            // --- XMLHttpRequest interception ---
            var origOpen = XMLHttpRequest.prototype.open;
            var origSend = XMLHttpRequest.prototype.send;
            var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;

            XMLHttpRequest.prototype.open = function(method, url) {
                this._mltv = { method: requestMethod(method), url: requestUrl(url), headers: {}, startTime: 0 };
                return origOpen.apply(this, arguments);
            };

            XMLHttpRequest.prototype.setRequestHeader = function(name, value) {
                if (this._mltv) this._mltv.headers[name] = value;
                return origSetHeader.apply(this, arguments);
            };

            XMLHttpRequest.prototype.send = function(body) {
                if (this._mltv) {
                    this._mltv.body = typeof body === 'string' ? body.substring(0, 10000) : null;
                    this._mltv.startTime = performance.timeOrigin + performance.now();
                }
                var self = this;
                var m = this._mltv;
                this.addEventListener('loadend', function() {
                    if (!m) return;
                    var duration = Math.round(performance.timeOrigin + performance.now() - m.startTime);
                    var rh = {};
                    (self.getAllResponseHeaders() || '').split('\\r\\n').forEach(function(l) {
                        var i = l.indexOf(': ');
                        if (i > 0) rh[l.substring(0, i).toLowerCase()] = l.substring(i + 2);
                    });
                    var ct = self.getResponseHeader('Content-Type') || '';
                    var cl = parseInt(self.getResponseHeader('Content-Length') || '0', 10) || 0;
                    var respText = ((self.responseType === '' || self.responseType === 'text') && shouldCaptureBody(ct, cl))
                        ? (self.responseText || '') : null;
                    try {
                        _post({
                            method: m.method,
                            url: m.url,
                            type: 'xhr',
                            started: m.startTime,
                            statusCode: self.status,
                            statusText: self.statusText,
                            failure: self.status === 0 ? 'XHR failed or was aborted' : null,
                            contentType: ct,
                            requestHeaders: m.headers,
                            responseHeaders: rh,
                            requestBody: m.body,
                            responseBody: respText !== null ? respText.substring(0, _maxBodyCaptureBytes) : null,
                            duration: duration,
                            size: cl || (respText !== null ? respText.length : 0)
                        });
                    } catch(e) {}
                    self._mltv = null;
                }, {once: true});
                return origSend.apply(this, arguments);
            };

            // --- fetch interception ---
            var origFetch = window.fetch;
            var _pendingFetches = 0;
            var _maxPendingFetches = 100;

            function readBoundedText(clone) {
                if (clone.body && typeof clone.body.getReader === 'function' && typeof TextDecoder === 'function') {
                    var reader = clone.body.getReader();
                    var decoder = new TextDecoder();
                    var text = '';
                    var totalBytes = 0;
                    function pump() {
                        return reader.read().then(function(chunk) {
                            if (chunk.done) {
                                text += decoder.decode();
                                return { text: text.substring(0, _maxBodyCaptureBytes), bytes: totalBytes };
                            }
                            if (chunk.value) {
                                totalBytes += chunk.value.byteLength;
                                text += decoder.decode(chunk.value, { stream: true });
                            }
                            if (text.length >= _maxBodyCaptureBytes) {
                                try { reader.cancel(); } catch(e) {}
                                return { text: text.substring(0, _maxBodyCaptureBytes), bytes: totalBytes };
                            }
                            return pump();
                        });
                    }
                    return pump();
                }
                return clone.text().then(function(text) {
                    return { text: text.substring(0, _maxBodyCaptureBytes), bytes: text.length };
                });
            }

            window.fetch = function(input, init) {
                if (_pendingFetches >= _maxPendingFetches) return origFetch.apply(this, arguments);
                _pendingFetches++;
                var startTime = performance.timeOrigin + performance.now();
                var method = requestMethod((init && init.method) || (input instanceof Request && input.method) || 'GET');
                var url = requestUrl(input);
                var reqHeaders = {};
                if (init && init.headers) {
                    if (init.headers instanceof Headers) {
                        init.headers.forEach(function(v, k) { reqHeaders[k] = v; });
                    } else if (typeof init.headers === 'object') {
                        Object.keys(init.headers).forEach(function(k) { reqHeaders[k] = init.headers[k]; });
                    }
                }
                var reqBody = (init && typeof init.body === 'string')
                    ? init.body.substring(0, 10000) : null;

                return origFetch.apply(this, arguments).then(function(response) {
                    _pendingFetches--;
                    var duration = Math.round(performance.timeOrigin + performance.now() - startTime);
                    var respHeaders = {};
                    response.headers.forEach(function(v, k) { respHeaders[k] = v; });
                    var ct = response.headers.get('content-type') || '';
                    var contentLength = parseInt(response.headers.get('content-length') || '0', 10) || 0;
                    if (!shouldCaptureBody(ct, contentLength)) {
                        try {
                            _post({
                                method: method, url: url, statusCode: response.status,
                                type: 'fetch', started: startTime, statusText: response.statusText,
                                contentType: ct, requestHeaders: reqHeaders,
                                responseHeaders: respHeaders, requestBody: reqBody,
                                responseBody: null, duration: duration,
                                size: contentLength
                            });
                        } catch(e) {}
                        return response;
                    }
                    var clone = response.clone();
                    readBoundedText(clone).then(function(result) {
                        try {
                            _post({
                                method: method, url: url, statusCode: response.status,
                                type: 'fetch', started: startTime, statusText: response.statusText,
                                contentType: ct, requestHeaders: reqHeaders,
                                responseHeaders: respHeaders, requestBody: reqBody,
                                responseBody: result.text,
                                duration: duration,
                                size: contentLength || result.bytes
                            });
                        } catch(e) {}
                    }).catch(function() {
                        try {
                            _post({
                                method: method, url: url, statusCode: response.status,
                                type: 'fetch', started: startTime, statusText: response.statusText,
                                contentType: ct, requestHeaders: reqHeaders,
                                responseHeaders: respHeaders, requestBody: reqBody,
                                responseBody: null, duration: duration,
                                size: contentLength
                            });
                        } catch(e) {}
                    });
                    return response;
                }, function(err) {
                    _pendingFetches--;
                    try {
                        _post({
                            method: method, url: url, type: 'fetch', started: startTime, statusCode: 0,
                            failure: err && err.message || 'Fetch failed',
                            duration: Math.round(performance.timeOrigin + performance.now() - startTime)
                        });
                    } catch(e) {}
                    throw err;
                });
            };
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }()
}
