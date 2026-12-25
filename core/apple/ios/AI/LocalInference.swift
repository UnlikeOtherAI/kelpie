@_implementationOnly import KelpieNative
import Foundation

/// The same bounded, cancellable GGUF runtime used by Android and Windows,
/// with automatic idle, background, and OS memory-pressure unloading for iOS.
final class LocalInference: @unchecked Sendable {
    private static let instance = KelpieProfileValue<LocalInference>()
    static var shared: LocalInference { instance.get { LocalInference() } }
    static let idleUnloadSeconds: TimeInterval = 5 * 60

    private let engine = kelpie_local_create()
    private let queue = DispatchQueue(label: "kelpie.local-inference", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var loadedState = false
    private var activeInferences = 0
    private var idleUnloadWorkItem: DispatchWorkItem?

    var isLoaded: Bool {
        stateLock.withLock { loadedState }
    }

    deinit {
        cancelIdleUnloadTimer()
        kelpie_local_destroy(engine)
    }

    func cancel() { kelpie_local_cancel(engine) }

    func execute(_ operation: String, body: [String: Any] = [:], request: InferenceRequest? = nil) async -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let input = String(data: data, encoding: .utf8) else {
            return errorResponse(code: "INVALID_PARAM", message: "Invalid inference parameters")
        }
        if operation == "infer" {
            stateLock.withLock {
                activeInferences += 1
                idleUnloadWorkItem?.cancel()
                idleUnloadWorkItem = nil
            }
        } else if operation == "load" || operation == "unload" {
            cancelIdleUnloadTimer()
        }

        let result: [String: Any] = await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let raw = kelpie_local_execute_owned(engine, operation, input, request?.handle) else {
                    continuation.resume(returning: errorResponse(code: "AI_UNAVAILABLE", message: "Local inference is unavailable"))
                    return
                }
                defer { kelpie_ai_free_string(raw) }
                let parsed = (try? JSONSerialization.jsonObject(with: Data(String(cString: raw).utf8))) as? [String: Any]
                continuation.resume(returning: parsed ?? errorResponse(code: "AI_INFERENCE_FAILED", message: "Invalid inference result"))
            }
        }

        var shouldScheduleIdleUnload = false
        stateLock.withLock {
            if operation == "infer" {
                activeInferences = max(0, activeInferences - 1)
                shouldScheduleIdleUnload = loadedState && activeInferences == 0
            } else if operation == "load" {
                loadedState = result["loaded"] as? Bool ?? (result["success"] as? Bool == true)
                shouldScheduleIdleUnload = loadedState && activeInferences == 0
            } else if operation == "unload" {
                loadedState = false
            } else if operation == "status", let loaded = result["loaded"] as? Bool {
                loadedState = loaded
            }
        }
        if shouldScheduleIdleUnload { scheduleIdleUnloadTimer() }
        return result
    }

    func load(_ body: [String: Any]) async -> [String: Any] {
        guard let path = body["model"] as? String else {
            return errorResponse(code: "MISSING_PARAM", message: "model is required")
        }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value else {
            return errorResponse(code: "MODEL_NOT_FOUND", message: "Select an existing GGUF model file")
        }
        #if targetEnvironment(simulator)
        // The simulator has no iOS process memory budget; os_proc_available_memory returns zero.
        let availableMemory = ProcessInfo.processInfo.physicalMemory / 2
        #else
        let availableMemory = UInt64(os_proc_available_memory())
        #endif
        if size * 3 / 2 + 256 * 1024 * 1024 > availableMemory {
            return errorResponse(code: "MODEL_MEMORY_LIMIT", message: "Use a smaller GGUF model or a LAN inference endpoint")
        }
        let profile = KelpieStorage.profileID
        let endpointService = OpenAIEndpointService.shared
        let result = await execute("load", body: body)
        guard profile == KelpieStorage.profileID else { return errorResponse(code: "BROWSER_CLOSED", message: "Browser profile was retired") }
        if result["success"] as? Bool == true {
            await endpointService.clearActive()
            await MainActor.run { AIState.shared.activateNative(model: path) }
        }
        return result
    }

    /// Unload the native GGUF model when idle (backgrounding or idle timer).
    func unloadIfIdle() async {
        let shouldUnload = stateLock.withLock { loadedState && activeInferences == 0 }
        guard shouldUnload else { return }
        _ = await execute("unload")
        await MainActor.run {
            if AIState.shared.backend == "native" {
                AIState.shared.activatePlatform()
            }
        }
    }

    /// Respond to iOS memory warnings and Jetsam pressure notifications.
    func handleMemoryPressure(critical: Bool) async {
        let loaded = stateLock.withLock { loadedState }
        guard loaded else { return }
        if critical {
            await unloadImmediately()
        } else {
            await unloadIfIdle()
        }
    }

    /// Cancel any in-flight local inference and release model memory immediately.
    func unloadImmediately() async {
        cancelIdleUnloadTimer()
        let loaded = stateLock.withLock { loadedState || activeInferences > 0 }
        guard loaded else { return }
        cancel()
        _ = await execute("unload")
        await MainActor.run {
            if AIState.shared.backend == "native" {
                AIState.shared.activatePlatform()
            }
        }
    }

    private func scheduleIdleUnloadTimer() {
        let work = DispatchWorkItem { [weak self] in
            Task { await self?.unloadIfIdle() }
        }
        stateLock.withLock {
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = work
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.idleUnloadSeconds, execute: work)
    }

    private func cancelIdleUnloadTimer() {
        stateLock.withLock {
            idleUnloadWorkItem?.cancel()
            idleUnloadWorkItem = nil
        }
    }

    func importModel(_ url: URL) async throws -> String {
        let directory = KelpieStorage.documentsDirectory.appendingPathComponent("local-models", isDirectory: true)
        return try await Task.detached {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(UUID().uuidString + ".gguf")
            do {
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                guard try input.read(upToCount: 4) == Data("GGUF".utf8) else {
                    throw NSError(domain: "LocalInference", code: 1, userInfo: [NSLocalizedDescriptionKey: "Select a GGUF model file"])
                }
                try FileManager.default.copyItem(at: url, to: file)
                try FileProtection.setComplete(at: file)
                return file.path
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        }.value
    }
}
