import WebKit

/// Handles getConsoleMessages, getJSErrors, clearConsole.
/// Uses an injected bridge script to capture console output via WKScriptMessageHandler.
struct ConsoleHandler {
    let context: HandlerContext

    func register(on router: Router) {
        router.register("get-console-messages") { body in await getConsoleMessages(body) }
        router.register("get-js-errors") { body in await getJSErrors(body) }
        router.register("clear-console") { body in await clearConsole(body) }
    }

    @MainActor
    private func getConsoleMessages(_ body: [String: Any]) async -> [String: Any] {
        do {
            let target = try context.diagnosticTarget(body)
            let level = body["level"] as? String
            let since = NetworkHandler.parseSinceMillis(body["since"])
            let limit = max(0, body["limit"] as? Int ?? 100)
            let messages = target.buffer.console.filter { message in
                if let level, message["level"] as? String != level { return false }
                if let since {
                    guard let timestamp = message["timestamp"] as? String,
                          let millis = NetworkHandler.parseISO8601Millis(timestamp) else { return false }
                    return millis >= since
                }
                return true
            }
            let limited = Array(messages.suffix(limit))
            return successResponse(["messages": limited, "count": limited.count, "hasMore": messages.count > limit])
        } catch {
            return diagnosticErrorResponse(error)
        }
    }

    @MainActor
    private func getJSErrors(_ body: [String: Any]) async -> [String: Any] {
        do {
            let target = try context.diagnosticTarget(body)
            let errors = target.buffer.console.filter { $0["level"] as? String == "error" }.map {
                $0.merging(["type": "console-error"]) { existing, _ in existing }
            }
            return successResponse(["errors": errors, "count": errors.count])
        } catch {
            return diagnosticErrorResponse(error)
        }
    }

    @MainActor
    private func clearConsole(_ body: [String: Any]) async -> [String: Any] {
        do {
            let buffer = try context.diagnosticTarget(body).buffer
            let count = buffer.console.count
            buffer.console.removeAll()
            return successResponse(["cleared": count])
        } catch {
            return diagnosticErrorResponse(error)
        }
    }

    /// Returns the user script to inject at document start for console capture.
    /// Saves a private reference to postMessage, then masks window.webkit.messageHandlers
    /// so Google OAuth and similar services don't detect WKWebView.
    @MainActor
    static let bridgeScript: WKUserScript = {
        let js = """
        (function() {
            // Save private reference before masking â€” Google OAuth detects messageHandlers
            var _post = window.webkit.messageHandlers.kelpieConsole.postMessage.bind(
                window.webkit.messageHandlers.kelpieConsole
            );
            // Mask webkit.messageHandlers from page scripts
            try {
                Object.defineProperty(window.webkit, 'messageHandlers', {
                    get: function() { return undefined; },
                    configurable: false
                });
            } catch(e) {
                try { delete window.webkit.messageHandlers; } catch(e2) {}
            }

            var MAX_TEXT = 8192;
            var MAX_STACK = 4096;
            function clip(value, maxLen) {
                if (typeof value !== 'string') return value;
                return value.length > maxLen ? value.substring(0, maxLen) : value;
            }

            var _origConsole = {};
            ['log','warn','error','info','debug'].forEach(function(level) {
                _origConsole[level] = console[level];
                console[level] = function() {
                    var args = Array.from(arguments).map(function(a) {
                        try { return clip(typeof a === 'object' ? JSON.stringify(a) : String(a), MAX_TEXT); }
                        catch(e) { return clip(String(a), MAX_TEXT); }
                    });
                    var msg = {
                        level: level,
                        text: clip(args.join(' '), MAX_TEXT),
                        timestamp: new Date().toISOString(),
                        source: '',
                        line: 0,
                        column: 0,
                        stackTrace: null
                    };
                    try {
                        var stack = new Error().stack || '';
                        var lines = stack.split('\\n');
                        if (lines.length > 2) {
                            var match = lines[2].match(/(https?:\\/\\/[^:]+):?(\\d+)?:?(\\d+)?/);
                            if (match) {
                                msg.source = match[1] || '';
                                msg.line = parseInt(match[2]) || 0;
                                msg.column = parseInt(match[3]) || 0;
                            }
                            msg.stackTrace = clip(lines.slice(2).join('\\n'), MAX_STACK);
                        }
                    } catch(e) {}
                    _post(msg);
                    _origConsole[level].apply(console, arguments);
                };
            });
            window.addEventListener('error', function(e) {
                _post({
                    level: 'error',
                    type: 'uncaught-exception',
                    text: clip(e.message || String(e), MAX_TEXT),
                    source: e.filename || '',
                    line: e.lineno || 0,
                    column: e.colno || 0,
                    timestamp: new Date().toISOString(),
                    stackTrace: e.error ? clip(e.error.stack, MAX_STACK) : null
                });
            });
            window.addEventListener('unhandledrejection', function(e) {
                _post({
                    level: 'error',
                    type: 'unhandled-rejection',
                    text: clip('Unhandled Promise rejection: ' + (e.reason ? (e.reason.message || String(e.reason)) : 'unknown'), MAX_TEXT),
                    source: '',
                    line: 0,
                    column: 0,
                    timestamp: new Date().toISOString(),
                    stackTrace: e.reason ? clip(e.reason.stack, MAX_STACK) : null
                });
            });
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }()
}
