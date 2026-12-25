import Foundation
import Network

/// Errors thrown by HTTPServer for unrecoverable startup conditions.
enum HTTPServerError: Error, CustomStringConvertible {
    case invalidPort(UInt16)

    var description: String {
        switch self {
        case .invalidPort(let port):
            return "Invalid HTTP server port: \(port)"
        }
    }
}

/// Embedded HTTP server for receiving CLI commands.
/// Uses raw NWListener since we want zero external dependencies for the server.
///
/// All `/v1/*` routes (except the unauth allowlist enforced by `AuthMiddleware`)
/// require a bearer token issued by the pairing flow. CORS headers are not
/// emitted — CLI fetch is not a browser.
final class HTTPServer: @unchecked Sendable {
    /// Maximum bytes accepted for HTTP request headers before parsing must complete.
    /// 64 KiB caps slow-loris pinning while leaving room for cookies and auth headers.
    /// Mirrors iOS and Android.
    static let maxHeaderBytes = 64 * 1024
    /// Maximum request body size accepted by the server (50 MiB).
    /// Larger bodies receive `413 Payload Too Large` and the connection is closed.
    /// Mirrors iOS and Android.
    static let maxBodyBytes = 50 * 1024 * 1024
    /// Maximum lifetime of a single HTTP connection from first byte to dispatch.
    /// Prevents slow-loris clients from pinning sockets indefinitely.
    static let requestTimeoutSeconds: Double = 30

    let port: UInt16
    let router: Router
    let pairingStore: PairingStore
    let deviceInfo: DeviceInfo
    private let lock = NSLock()
    private var listener: NWListener?
    private var bonjourService: NWListener.Service?
    /// macOS refused the advertisement (for example, Local Network access is
    /// not granted). Local control keeps serving without mDNS until restart.
    private var bonjourRefused = false
    var onBonjourStateChange: ((Bool) -> Void)? {
        get { lock.withLock { _onBonjourStateChange } }
        set { lock.withLock { _onBonjourStateChange = newValue } }
    }
    var onStateChange: ((Bool) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }
    /// Fired exactly when the underlying NWListener transitions to `.ready`.
    /// Used by ServerState to publish mDNS only after the socket is accepting
    /// connections — otherwise Bonjour announces a port that returns
    /// ECONNREFUSED for the brief window before `.ready` arrives.
    var onReady: (() -> Void)? {
        get { lock.withLock { _onReady } }
        set { lock.withLock { _onReady = newValue } }
    }
    /// Invoked on the main actor after a new pending pair request is recorded.
    var onPendingPairChanged: (@MainActor () -> Void)? {
        get { lock.withLock { _onPendingPairChanged } }
        set { lock.withLock { _onPendingPairChanged = newValue } }
    }
    private var _onBonjourStateChange: ((Bool) -> Void)?
    private var _onStateChange: ((Bool) -> Void)?
    private var _onReady: (() -> Void)?
    private var _onPendingPairChanged: (@MainActor () -> Void)?

    init(port: UInt16 = 8420, router: Router, pairingStore: PairingStore, deviceInfo: DeviceInfo) throws {
        // `UInt16` already constrains the upper bound (<= 65535); port 0 is
        // the wildcard / "any port" sentinel and is never something we want
        // to advertise via mDNS, so reject it explicitly rather than crashing
        // inside `NWEndpoint.Port(rawValue:)` later.
        guard port > 0 else { throw HTTPServerError.invalidPort(port) }
        self.port = port
        self.router = router
        self.pairingStore = pairingStore
        self.deviceInfo = deviceInfo
    }

    func configureBonjourService(
        name: String,
        type: String,
        txtRecord: NWTXTRecord
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard !bonjourRefused else { return }
        bonjourService = NWListener.Service(name: name, type: type, txtRecord: txtRecord)
        listener?.service = bonjourService
    }

    /// A DNS-SD refusal fails the whole NWListener. Drop only the advertisement
    /// and report whether the listener should be started again without it.
    private func withdrawRefusedBonjour(after error: NWError, from failed: NWListener) -> Bool {
        guard case .dns = error else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard bonjourService != nil, listener === failed else { return false }
        bonjourRefused = true
        bonjourService = nil
        listener = nil
        return true
    }

    func start() {
        // `port` was validated at construction (>0 and <= 65535 by type), so
        // `NWEndpoint.Port(rawValue:)` cannot fail — no force-unwrap needed.
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            print("[HTTPServer] Invalid port \(port) — refusing to start")
            onBonjourStateChange?(false)
            onStateChange?(false)
            return
        }

        let newListener: NWListener
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            newListener = try NWListener(using: params, on: endpointPort)
        } catch {
            print("[HTTPServer] Failed to create listener: \(error)")
            onBonjourStateChange?(false)
            return
        }

        lock.lock()
        listener = newListener
        let svc = bonjourService
        lock.unlock()

        newListener.service = svc
        newListener.serviceRegistrationUpdateHandler = { [weak self] change in
            guard let self else { return }
            switch change {
            case .add(let endpoint):
                print("[mDNS] Advertising: \(endpoint)")
                self.onBonjourStateChange?(true)
            case .remove(let endpoint):
                print("[mDNS] Removed: \(endpoint)")
                self.onBonjourStateChange?(false)
            @unknown default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener else { return }
            switch state {
            case .ready:
                print("[HTTPServer] Listening on port \(self.port)")
                self.onStateChange?(true)
                self.onReady?()
            case .failed(let error):
                print("[HTTPServer] Listener failed: \(error)")
                self.onBonjourStateChange?(false)
                if self.withdrawRefusedBonjour(after: error, from: newListener) {
                    print("[HTTPServer] mDNS advertisement refused; serving without it")
                    newListener.cancel()
                    self.start()
                    return
                }
                self.onStateChange?(false)
            case .cancelled:
                // A listener replaced after a refused advertisement is no longer the server.
                guard self.lock.withLock({ self.listener === newListener }) else { return }
                self.onBonjourStateChange?(false)
                self.onStateChange?(false)
            default:
                break
            }
        }
        newListener.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        lock.lock()
        let current = listener
        listener = nil
        bonjourService = nil
        lock.unlock()
        // Clear the Bonjour service first so the mDNS withdrawal goes out
        // before the listener is cancelled — clients should stop seeing the
        // advertised endpoint slightly before the socket disappears.
        current?.service = nil
        current?.cancel()
        onBonjourStateChange?(false)
        onStateChange?(false)
    }

    private struct ReceiveState {
        var buffer = Data()
        var bodyStart: Data.Index?
        var expectedContentLength: Int?
        let deadline: Date
    }

    private static let headerSeparatorData = Data("\r\n\r\n".utf8)

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        let state = ReceiveState(deadline: Date().addingTimeInterval(Self.requestTimeoutSeconds))
        receiveData(connection: connection, state: state)
    }

    /// Recursively drains `connection` into `state.buffer`, enforcing header-byte,
    /// body-byte, and overall-deadline limits without rescanning parsed headers.
    private func receiveData(connection: NWConnection, state: ReceiveState) {
        if Date() >= state.deadline {
            send408AndClose(connection: connection)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            var next = state
            if let content { next.buffer.append(content) }
            if isComplete || error != nil {
                Task { await self.processRequest(connection: connection, data: next.buffer) }
                return
            }
            self.continueReceive(connection: connection, state: next)
        }
    }

    private func continueReceive(connection: NWConnection, state: ReceiveState) {
        if let bodyStart = state.bodyStart, let contentLength = state.expectedContentLength {
            checkBodyProgress(connection: connection, state: state, bodyStart: bodyStart, contentLength: contentLength)
            return
        }
        let separator = state.buffer.range(of: Self.headerSeparatorData)
        if separator == nil, state.buffer.count > Self.maxHeaderBytes {
            send431HeaderAndClose(connection: connection)
            return
        }
        guard let headerEnd = separator else {
            receiveData(connection: connection, state: state)
            return
        }
        let headerBytes = state.buffer.distance(from: state.buffer.startIndex, to: headerEnd.lowerBound)
        if headerBytes > Self.maxHeaderBytes {
            send431HeaderAndClose(connection: connection)
            return
        }
        let headerString = String(data: state.buffer[..<headerEnd.lowerBound], encoding: .utf8) ?? ""
        switch parseContentLength(headerString) {
        case .valid(let contentLength):
            if contentLength > Self.maxBodyBytes {
                send413BodyAndClose(connection: connection)
                return
            }
            var next = state
            next.bodyStart = headerEnd.upperBound
            next.expectedContentLength = contentLength
            if next.buffer.count < headerBytes + 4 + contentLength {
                next.buffer.reserveCapacity(headerBytes + 4 + contentLength)
            }
            checkBodyProgress(connection: connection, state: next, bodyStart: headerEnd.upperBound, contentLength: contentLength)
        case .missing:
            let requestLine = headerString.components(separatedBy: "\r\n").first ?? ""
            if requestLine.hasPrefix("POST ") {
                send411AndClose(connection: connection)
            } else {
                Task { await self.processRequest(connection: connection, data: state.buffer) }
            }
        case .malformed:
            send400AndClose(connection: connection, message: "Malformed Content-Length")
        }
    }

    private func checkBodyProgress(
        connection: NWConnection,
        state: ReceiveState,
        bodyStart: Data.Index,
        contentLength: Int
    ) {
        let received = state.buffer.distance(from: bodyStart, to: state.buffer.endIndex)
        if received > contentLength || received > Self.maxBodyBytes {
            send413BodyAndClose(connection: connection)
            return
        }
        if received >= contentLength {
            Task { await self.processRequest(connection: connection, data: state.buffer) }
        } else {
            receiveData(connection: connection, state: state)
        }
    }

    private enum ContentLengthParseResult {
        case valid(Int)
        case missing
        case malformed
    }

    /// Strictly parses the `Content-Length` header. Rejects negatives,
    /// non-integer values, and trailing garbage. RFC 7230 §3.3.2 requires
    /// a non-negative decimal — `Int("-1")` parses successfully and used to
    /// pass through as a body-size of -1, making `bodyReceived >= -1` always
    /// true and short-circuiting the read loop.
    private func parseContentLength(_ headers: String) -> ContentLengthParseResult {
        for line in headers.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let parsed = Int(value) else {
                return .malformed
            }
            return .valid(parsed)
        }
        return .missing
    }

    private func send408AndClose(connection: NWConnection) {
        sendErrorAndClose(connection: connection, status: 408, code: "REQUEST_TIMEOUT", message: "Request timed out before completion")
    }

    private func send411AndClose(connection: NWConnection) {
        sendErrorAndClose(connection: connection, status: 411, code: "LENGTH_REQUIRED", message: "Content-Length header is required")
    }

    private func send413BodyAndClose(connection: NWConnection) {
        let mb = Self.maxBodyBytes / (1024 * 1024)
        sendErrorAndClose(connection: connection, status: 413, code: "PAYLOAD_TOO_LARGE", message: "Request body exceeds \(mb) MB limit")
    }

    private func send431HeaderAndClose(connection: NWConnection) {
        let kb = Self.maxHeaderBytes / 1024
        sendErrorAndClose(connection: connection, status: 431, code: "REQUEST_HEADER_FIELDS_TOO_LARGE", message: "Request headers exceed \(kb) KB limit")
    }

    private func send400AndClose(connection: NWConnection, message: String) {
        sendErrorAndClose(connection: connection, status: 400, code: "BAD_REQUEST", message: message)
    }

    private func sendErrorAndClose(connection: NWConnection, status: Int, code: String, message: String) {
        let response = PairingHTTPResponse.error(status: status, code: code, message: message)
        connection.send(content: response.render(), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func processRequest(connection: NWConnection, data: Data) async {
        let sourceAddress = HTTPRequestParser.formatSourceAddress(connection.endpoint)
        guard let parsed = HTTPRequestParser.parse(data: data, sourceAddress: sourceAddress) else {
            await send(connection: connection, response: PairingHTTPResponse.malformed())
            return
        }

        let decision = await AccountPairingAuthorization(store: pairingStore).evaluate(parsed)
        switch decision {
        case let .reject(status, code, message):
            await send(
                connection: connection,
                response: PairingHTTPResponse.error(status: status, code: code, message: message)
            )
        case .unauthenticated:
            await routeUnauthenticated(parsed: parsed, connection: connection)
        case let .authenticated(clientId, computerKey):
            await routeAuthenticated(parsed: parsed, clientId: clientId, computerKey: computerKey, connection: connection)
        }
    }

    private func routeUnauthenticated(parsed: ParsedHTTPRequest, connection: NWConnection) async {
        let pairEndpoints = PairEndpoints(store: pairingStore, onPendingChanged: onPendingPairChanged)
        switch (parsed.method, parsed.path) {
        case ("POST", "/v1/pair"):
            let result = AccountPairingAuthorization.handles(parsed.body)
                ? await AccountPairingAuthorization(store: pairingStore).handlePost(body: parsed.body, sourceAddress: parsed.sourceAddress)
                : pairEndpoints.handlePairPost(body: parsed.body, sourceAddress: parsed.sourceAddress)
            await send(
                connection: connection,
                response: PairingHTTPResponse.json(status: result.status, json: result.json, noStore: true)
            )
        case ("GET", "/v1/pair/status"):
            let result = pairEndpoints.handlePairStatus(query: parsed.query, sourceAddress: parsed.sourceAddress)
            await send(
                connection: connection,
                response: PairingHTTPResponse.json(status: result.status, json: result.json, noStore: true)
            )
        case ("GET", "/v1/get-device-info"), ("POST", "/v1/get-device-info"):
            let result = pairEndpoints.handleGetDeviceInfo(
                name: deviceInfo.name,
                platform: deviceInfo.platform,
                version: deviceInfo.version,
                sourceAddress: parsed.sourceAddress
            )
            await send(
                connection: connection,
                response: PairingHTTPResponse.json(status: result.status, json: result.json)
            )
        case ("GET", "/health"):
            await send(connection: connection, response: PairingHTTPResponse.healthOk())
        default:
            await send(
                connection: connection,
                response: PairingHTTPResponse.error(status: 404, code: "NOT_FOUND", message: "Not found")
            )
        }
    }

    private func routeAuthenticated(parsed: ParsedHTTPRequest, clientId: String, computerKey: String?, connection: NWConnection) async {
        let pairEndpoints = PairEndpoints(store: pairingStore, onPendingChanged: nil)
        switch (parsed.method, parsed.path) {
        case ("DELETE", "/v1/pair"):
            let result = pairEndpoints.handlePairDelete(authenticatedClientId: clientId, computerKey: computerKey)
            await send(
                connection: connection,
                response: PairingHTTPResponse.json(status: result.status, json: result.json, noStore: true)
            )
        case ("GET", "/debug/coordinate-calibration"):
            if let page = coordinateCalibrationPage() {
                await send(
                    connection: connection,
                    response: PairingHTTPResponse(
                        status: 200, body: page, contentType: "text/html; charset=utf-8", noStore: false
                    )
                )
            } else {
                await send(
                    connection: connection,
                    response: PairingHTTPResponse.error(
                        status: 500, code: "WEBVIEW_ERROR", message: "Coordinate calibration page missing"
                    )
                )
            }
        default:
            if parsed.path == "/mcp" {
                await handleMCP(parsed: parsed, connection: connection)
            } else if parsed.method == "POST", parsed.path.hasPrefix("/v1/") {
                await handlePOSTv1(parsed: parsed, connection: connection)
            } else {
                await send(
                    connection: connection,
                    response: PairingHTTPResponse.error(status: 404, code: "NOT_FOUND", message: "Not found")
                )
            }
        }
    }

    private func handleMCP(parsed: ParsedHTTPRequest, connection: NWConnection) async {
        if let refusal = BrowserMCPTransport.refusal(parsed) {
            await send(connection: connection, response: refusal)
            return
        }
        guard let body = parseJSON(parsed.body) else {
            await send(connection: connection, response: PairingHTTPResponse.error(
                status: 400, code: "INVALID_JSON", message: "Invalid JSON-RPC body"
            ))
            return
        }
        let result = await router.browserMCP(body)
        let response = result.isEmpty
            ? PairingHTTPResponse(status: 202, body: Data(), contentType: "application/json")
            : PairingHTTPResponse.json(status: 200, json: result)
        await send(connection: connection, response: response)
    }

    private func handlePOSTv1(parsed: ParsedHTTPRequest, connection: NWConnection) async {
        let method = String(parsed.path.dropFirst("/v1/".count))
        guard let jsonBody = parseJSON(parsed.body) else {
            await send(
                connection: connection,
                response: PairingHTTPResponse.error(
                    status: 400, code: "INVALID_JSON", message: "Request body is not valid JSON"
                )
            )
            return
        }
        let (code, result) = await router.handle(method: method, body: jsonBody)
        await send(connection: connection, response: PairingHTTPResponse.json(status: code, json: result))
    }

    private func parseJSON(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return [:] }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private func coordinateCalibrationPage() -> Data? {
        if let url = KelpieResources.bundle.url(forResource: "coordinate-calibration", withExtension: "html") {
            return try? Data(contentsOf: url)
        }
        if let url = KelpieResources.bundle.url(
            forResource: "coordinate-calibration",
            withExtension: "html",
            subdirectory: "Resources"
        ) {
            return try? Data(contentsOf: url)
        }
        return nil
    }

    private func send(connection: NWConnection, response: PairingHTTPResponse) async {
        connection.send(content: response.render(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
