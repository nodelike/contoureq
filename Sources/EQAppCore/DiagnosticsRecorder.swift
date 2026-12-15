import EQCoreC
import Foundation

// MARK: - Structured Engine Events & State Snapshot

/// Typed Swift view of `EqEngineEventKind`.
public enum EngineEventKind: String, Codable, Equatable, Sendable {
    case started
    case stopped
    case deviceChanged = "device_changed"
    case rebuildScheduled = "rebuild_scheduled"
    case rebuildCompleted = "rebuild_completed"
    case overloadIgnored = "overload_ignored"
    case overloadBurst = "overload_burst"
    case silentTapRecovery = "silent_tap_recovery"
    case silentTapExhausted = "silent_tap_exhausted"
    case permissionWarning = "permission_warning"
    case stallRecovery = "stall_recovery"
    case serviceRestarted = "service_restarted"
    case sleep
    case wake
    case error
    case voiceExclusionChanged = "voice_exclusion_changed"
    case tapDesyncRecovery = "tap_desync_recovery"
    case tapDesyncExhausted = "tap_desync_exhausted"
    case voiceExclusionInPlace = "voice_exclusion_in_place"
    case voiceExclusionInPlaceFailed = "voice_exclusion_in_place_failed"
    case overloadSilentRecovery = "overload_silent_recovery"
    case overloadSilentExhausted = "overload_silent_exhausted"
    case overloadChopRecovery = "overload_chop_recovery"
    case overloadChopExhausted = "overload_chop_exhausted"
    case midSessionSilentRecovery = "mid_session_silent_recovery"
    case overloadRecovery = "overload_recovery"

    public init(_ cKind: EqEngineEventKind) {
        switch cKind {
        case EQ_EVENT_STARTED: self = .started
        case EQ_EVENT_STOPPED: self = .stopped
        case EQ_EVENT_DEVICE_CHANGED: self = .deviceChanged
        case EQ_EVENT_REBUILD_SCHEDULED: self = .rebuildScheduled
        case EQ_EVENT_REBUILD_COMPLETED: self = .rebuildCompleted
        case EQ_EVENT_OVERLOAD_IGNORED: self = .overloadIgnored
        case EQ_EVENT_OVERLOAD_BURST: self = .overloadBurst
        case EQ_EVENT_SILENT_TAP_RECOVERY: self = .silentTapRecovery
        case EQ_EVENT_SILENT_TAP_EXHAUSTED: self = .silentTapExhausted
        case EQ_EVENT_PERMISSION_WARNING: self = .permissionWarning
        case EQ_EVENT_STALL_RECOVERY: self = .stallRecovery
        case EQ_EVENT_SERVICE_RESTARTED: self = .serviceRestarted
        case EQ_EVENT_SLEEP: self = .sleep
        case EQ_EVENT_WAKE: self = .wake
        case EQ_EVENT_VOICE_EXCLUSION_CHANGED: self = .voiceExclusionChanged
        case EQ_EVENT_TAP_DESYNC_RECOVERY: self = .tapDesyncRecovery
        case EQ_EVENT_TAP_DESYNC_EXHAUSTED: self = .tapDesyncExhausted
        case EQ_EVENT_VOICE_EXCLUSION_IN_PLACE: self = .voiceExclusionInPlace
        case EQ_EVENT_VOICE_EXCLUSION_IN_PLACE_FAILED: self = .voiceExclusionInPlaceFailed
        case EQ_EVENT_OVERLOAD_SILENT_RECOVERY: self = .overloadSilentRecovery
        case EQ_EVENT_OVERLOAD_SILENT_EXHAUSTED: self = .overloadSilentExhausted
        case EQ_EVENT_OVERLOAD_CHOP_RECOVERY: self = .overloadChopRecovery
        case EQ_EVENT_OVERLOAD_CHOP_EXHAUSTED: self = .overloadChopExhausted
        case EQ_EVENT_MID_SESSION_SILENT_RECOVERY: self = .midSessionSilentRecovery
        case EQ_EVENT_OVERLOAD_RECOVERY: self = .overloadRecovery
        default: self = .error
        }
    }
}

/// One append-only JSONL record persisted to `events.jsonl` and cached in `state.json`.
public struct DiagnosticEvent: Codable, Equatable, Sendable {
    public let timestamp: String
    public let kind: EngineEventKind
    public let deviceUid: String
    public let bufferFrames: UInt32
    public let latencyMs: Double
    public let overloadCount: UInt64
    public let recoveryCount: UInt64
    public let detail: String

    public init(
        timestamp: String,
        kind: EngineEventKind,
        deviceUid: String,
        bufferFrames: UInt32,
        latencyMs: Double,
        overloadCount: UInt64,
        recoveryCount: UInt64,
        detail: String
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.deviceUid = deviceUid
        self.bufferFrames = bufferFrames
        self.latencyMs = latencyMs.isFinite ? latencyMs : 0
        self.overloadCount = overloadCount
        self.recoveryCount = recoveryCount
        self.detail = detail
    }

    public init(_ cEvent: EqEngineEvent) {
        let date = Date(timeIntervalSince1970: Double(cEvent.timestamp_ms) / 1000.0)
        self.init(
            timestamp: DiagnosticsTimestamp.format(date),
            kind: EngineEventKind(cEvent.kind),
            deviceUid: string(fromCCharArray: cEvent.device_uid),
            bufferFrames: cEvent.buffer_frames,
            latencyMs: cEvent.latency_ms,
            overloadCount: cEvent.overload_count,
            recoveryCount: cEvent.recovery_count,
            detail: string(fromCCharArray: cEvent.detail)
        )
    }
}

/// Atomically persisted live engine snapshot written to `state.json`.
public struct DiagnosticStateSnapshot: Codable, Equatable, Sendable {
    public struct DeviceInfo: Codable, Equatable, Sendable {
        public let uid: String
        public let name: String
        public let connection: String
        public let sampleRate: Double
        public let isVirtual: Bool

        public init(uid: String, name: String, connection: String, sampleRate: Double, isVirtual: Bool) {
            self.uid = uid
            self.name = name
            self.connection = connection
            self.sampleRate = sampleRate.isFinite ? sampleRate : 0
            self.isVirtual = isVirtual
        }
    }

    public struct LatencyInfo: Codable, Equatable, Sendable {
        public let sampleRate: Double
        public let requestedBufferFrames: Int
        public let effectiveBufferFrames: Int
        public let outputMs: Double
        public let totalMs: Double

        public init(
            sampleRate: Double,
            requestedBufferFrames: Int,
            effectiveBufferFrames: Int,
            outputMs: Double,
            totalMs: Double
        ) {
            self.sampleRate = sampleRate.isFinite ? sampleRate : 0
            self.requestedBufferFrames = requestedBufferFrames
            self.effectiveBufferFrames = effectiveBufferFrames
            self.outputMs = outputMs.isFinite ? outputMs : 0
            self.totalMs = totalMs.isFinite ? totalMs : 0
        }
    }

    public struct HealthInfo: Codable, Equatable, Sendable {
        public let callbacks: UInt64
        public let nonzeroCallbacks: UInt64
        public let abruptZeroDropouts: UInt64
        public let overloadCount: UInt64
        public let recoveryCount: UInt64
        public let silentRecoveryCount: UInt64
        public let desyncRecoveryCount: UInt64
        public let signalActive: Bool
        public let inputPeakDb: Float
        public let outputPeakDb: Float
        public let clippingPrevented: Bool
        public let excludedVoiceProcessCount: UInt32
        public let excludedVoiceProcesses: String

        enum CodingKeys: String, CodingKey {
            case callbacks
            case nonzeroCallbacks
            case abruptZeroDropouts
            case overloadCount
            case recoveryCount
            case silentRecoveryCount
            case desyncRecoveryCount
            case signalActive
            case inputPeakDb
            case outputPeakDb
            case clippingPrevented
            case excludedVoiceProcessCount
            case excludedVoiceProcesses
        }

        public init(
            callbacks: UInt64,
            nonzeroCallbacks: UInt64,
            abruptZeroDropouts: UInt64 = 0,
            overloadCount: UInt64,
            recoveryCount: UInt64,
            silentRecoveryCount: UInt64,
            desyncRecoveryCount: UInt64 = 0,
            signalActive: Bool,
            inputPeakDb: Float,
            outputPeakDb: Float,
            clippingPrevented: Bool,
            excludedVoiceProcessCount: UInt32 = 0,
            excludedVoiceProcesses: String = ""
        ) {
            self.callbacks = callbacks
            self.nonzeroCallbacks = nonzeroCallbacks
            self.abruptZeroDropouts = abruptZeroDropouts
            self.overloadCount = overloadCount
            self.recoveryCount = recoveryCount
            self.silentRecoveryCount = silentRecoveryCount
            self.desyncRecoveryCount = desyncRecoveryCount
            self.signalActive = signalActive
            self.inputPeakDb = inputPeakDb.isFinite ? inputPeakDb : EngineTelemetry.silenceDb
            self.outputPeakDb = outputPeakDb.isFinite ? outputPeakDb : EngineTelemetry.silenceDb
            self.clippingPrevented = clippingPrevented
            self.excludedVoiceProcessCount = excludedVoiceProcessCount
            self.excludedVoiceProcesses = excludedVoiceProcesses
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            callbacks = try c.decode(UInt64.self, forKey: .callbacks)
            nonzeroCallbacks = try c.decode(UInt64.self, forKey: .nonzeroCallbacks)
            abruptZeroDropouts = try c.decodeIfPresent(UInt64.self, forKey: .abruptZeroDropouts) ?? 0
            overloadCount = try c.decode(UInt64.self, forKey: .overloadCount)
            recoveryCount = try c.decode(UInt64.self, forKey: .recoveryCount)
            silentRecoveryCount = try c.decode(UInt64.self, forKey: .silentRecoveryCount)
            desyncRecoveryCount = try c.decodeIfPresent(UInt64.self, forKey: .desyncRecoveryCount) ?? 0
            signalActive = try c.decode(Bool.self, forKey: .signalActive)
            let inDb = try c.decode(Float.self, forKey: .inputPeakDb)
            let outDb = try c.decode(Float.self, forKey: .outputPeakDb)
            inputPeakDb = inDb.isFinite ? inDb : EngineTelemetry.silenceDb
            outputPeakDb = outDb.isFinite ? outDb : EngineTelemetry.silenceDb
            clippingPrevented = try c.decode(Bool.self, forKey: .clippingPrevented)
            excludedVoiceProcessCount = try c.decodeIfPresent(UInt32.self, forKey: .excludedVoiceProcessCount) ?? 0
            excludedVoiceProcesses = try c.decodeIfPresent(String.self, forKey: .excludedVoiceProcesses) ?? ""
        }
    }

    public struct ProfileInfo: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let headroomMode: String
        public let isBypassed: Bool
        public let effectivePreampDb: Float

        public init(id: String, name: String, headroomMode: String, isBypassed: Bool, effectivePreampDb: Float) {
            self.id = id
            self.name = name
            self.headroomMode = headroomMode
            self.isBypassed = isBypassed
            self.effectivePreampDb = effectivePreampDb.isFinite ? effectivePreampDb : 0
        }
    }

    public let pid: Int32
    public let appVersion: String
    public let updatedAt: String
    public let status: String
    public let lastError: String
    public let device: DeviceInfo?
    public let latency: LatencyInfo
    public let health: HealthInfo
    public let profile: ProfileInfo
    public var recentEvents: [DiagnosticEvent]

    public init(
        pid: Int32,
        appVersion: String,
        updatedAt: String,
        status: String,
        lastError: String,
        device: DeviceInfo?,
        latency: LatencyInfo,
        health: HealthInfo,
        profile: ProfileInfo,
        recentEvents: [DiagnosticEvent] = []
    ) {
        self.pid = pid
        self.appVersion = appVersion
        self.updatedAt = updatedAt
        self.status = status
        self.lastError = lastError
        self.device = device
        self.latency = latency
        self.health = health
        self.profile = profile
        self.recentEvents = recentEvents
    }
}

public enum DiagnosticsTimestamp {
    public static func format(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func parse(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}

/// Parses `--window` durations (e.g. `30s`, `5m`, `1h`, `2d`) and filters flight-recorder events.
public enum DiagnosticsWindow {
    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        let multiplier: Double
        let numericPart: Substring
        switch trimmed.last {
        case "s":
            multiplier = 1
            numericPart = trimmed.dropLast()
        case "m":
            multiplier = 60
            numericPart = trimmed.dropLast()
        case "h":
            multiplier = 3_600
            numericPart = trimmed.dropLast()
        case "d":
            multiplier = 86_400
            numericPart = trimmed.dropLast()
        default:
            multiplier = 1
            numericPart = trimmed[...]
        }

        guard !numericPart.isEmpty,
              let value = Double(numericPart),
              value.isFinite,
              value > 0
        else {
            return nil
        }
        return value * multiplier
    }

    public static func filter(
        _ events: [DiagnosticEvent],
        window: String,
        referenceDate: Date = Date()
    ) -> [DiagnosticEvent] {
        guard let seconds = parseDuration(window) else { return events }
        let cutoff = referenceDate.addingTimeInterval(-seconds)
        return events.filter { event in
            guard let date = DiagnosticsTimestamp.parse(event.timestamp) else { return false }
            return date >= cutoff
        }
    }
}

// MARK: - Rolling Flight Recorder

/// Persists `events.jsonl` (with size rotation to `events.1.jsonl`) and atomic `state.json`
/// snapshots on a dedicated background serial queue so `@MainActor` never blocks on disk IO.
public final class DiagnosticsRecorder: @unchecked Sendable {
    public static let defaultMaxEventsFileBytes: UInt64 = 512 * 1024
    public static let maxRecentEvents = 30
    public static let logDirEnvironmentKey = "CONTOUREQ_LOG_DIR"

    public let directoryURL: URL
    public let maxEventsFileBytes: UInt64

    public var stateFileURL: URL {
        directoryURL.appendingPathComponent("state.json", isDirectory: false)
    }

    public var eventsFileURL: URL {
        directoryURL.appendingPathComponent("events.jsonl", isDirectory: false)
    }

    public var rotatedEventsFileURL: URL {
        directoryURL.appendingPathComponent("events.1.jsonl", isDirectory: false)
    }

    private let queue = DispatchQueue(label: "com.nodelike.contoureq.diagnostics", qos: .utility)
    private var recentEvents: [DiagnosticEvent] = []
    private var latestSnapshot: DiagnosticStateSnapshot?

    public static func defaultLogDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment[logDirEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty
        {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ContourEQ", isDirectory: true)
    }

    public init(
        directoryURL: URL? = nil,
        maxEventsFileBytes: UInt64 = DiagnosticsRecorder.defaultMaxEventsFileBytes
    ) {
        self.directoryURL = directoryURL ?? Self.defaultLogDirectory()
        self.maxEventsFileBytes = max(maxEventsFileBytes, 1)
    }

    /// Appends one structured event to `events.jsonl` (rotating to `events.1.jsonl` if needed)
    /// and updates `state.json` with the latest ring buffer of recent events.
    public func recordEvent(_ event: DiagnosticEvent, updatedState: DiagnosticStateSnapshot? = nil) {
        queue.async { [self] in
            ensureDirectory()
            appendEventLine(event)

            recentEvents.append(event)
            if recentEvents.count > Self.maxRecentEvents {
                recentEvents.removeFirst(recentEvents.count - Self.maxRecentEvents)
            }

            if var snapshot = updatedState ?? latestSnapshot {
                snapshot.recentEvents = recentEvents
                latestSnapshot = snapshot
                writeStateFile(snapshot)
            }
        }
    }

    /// Atomically writes `state.json`, stamping the recorder's current `recentEvents` ring buffer.
    public func writeState(_ snapshot: DiagnosticStateSnapshot) {
        queue.async { [self] in
            ensureDirectory()
            var stamped = snapshot
            stamped.recentEvents = recentEvents
            latestSnapshot = stamped
            writeStateFile(stamped)
        }
    }

    /// Waits until all queued diagnostic writes have completed on disk.
    public func flush() {
        queue.sync {}
    }

    // MARK: - Read helpers (used by CLI --diagnose and tests)

    public static func readState(from directory: URL = defaultLogDirectory()) -> DiagnosticStateSnapshot? {
        let url = directory.appendingPathComponent("state.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DiagnosticStateSnapshot.self, from: data)
    }

    public static func readRecentEvents(
        limit: Int = maxRecentEvents,
        from directory: URL = defaultLogDirectory()
    ) -> [DiagnosticEvent] {
        guard limit > 0 else { return [] }
        let rotatedURL = directory.appendingPathComponent("events.1.jsonl", isDirectory: false)
        let currentURL = directory.appendingPathComponent("events.jsonl", isDirectory: false)

        let decoder = JSONDecoder()
        func parseFile(_ url: URL) -> [DiagnosticEvent] {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
            return text.split(whereSeparator: \.isNewline).compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(DiagnosticEvent.self, from: data)
            }
        }

        let current = parseFile(currentURL)
        if current.count >= limit {
            return Array(current.suffix(limit))
        }
        let rotated = parseFile(rotatedURL)
        let combined = rotated + current
        return Array(combined.suffix(limit))
    }

    // MARK: - Private IO (always on `queue`)

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    private func appendEventLine(_ event: DiagnosticEvent) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(event) else { return }
        data.append(0x0A) // newline

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: eventsFileURL.path),
           let existingSize = attrs[.size] as? UInt64,
           existingSize > 0,
           existingSize + UInt64(data.count) > maxEventsFileBytes
        {
            try? fm.removeItem(at: rotatedEventsFileURL)
            try? fm.moveItem(at: eventsFileURL, to: rotatedEventsFileURL)
        }

        if fm.fileExists(atPath: eventsFileURL.path) {
            if let handle = try? FileHandle(forWritingTo: eventsFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: eventsFileURL, options: .atomic)
        }
    }

    private func writeStateFile(_ snapshot: DiagnosticStateSnapshot) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: stateFileURL, options: .atomic)
    }
}
