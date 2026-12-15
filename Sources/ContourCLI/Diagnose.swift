import CoreAudio
import EQAppCore
import EQCoreC
import Foundation

// MARK: - Diagnostic Report Models

enum HealthVerdict: String, Encodable {
    case healthy = "HEALTHY"
    case warn = "WARN"
    case degraded = "DEGRADED"
}

struct DiagnosticFinding: Encodable {
    let severity: String
    let code: String
    let message: String
}

struct ProcessEntry: Encodable {
    let pid: Int32
    let elapsed: String
    let command: String
}

struct ProcessSnapshot: Encodable {
    let runningProcesses: [ProcessEntry]
    let statePidAlive: Bool?
    let stateAgeSeconds: Double?
    let stateIsStale: Bool
}

struct DefaultOutputTopology: Encodable {
    let deviceID: UInt32
    let name: String
    let uid: String
    let transport: String
    let isWireless: Bool
    let sampleRate: Double
    let bufferFrames: UInt32
    let runningSomewhere: Bool
    let outputLatencyFrames: UInt32
    let safetyOffsetFrames: UInt32
}

struct AudioProcessEntry: Encodable {
    let pid: Int32
    let bundleID: String
    let runningOutput: Bool
    let runningInput: Bool
    let inputDeviceIDs: [UInt32]
    let outputDeviceIDs: [UInt32]
    let isDuplexVoiceCandidate: Bool
}

struct CoreAudioTopology: Encodable {
    let defaultOutput: DefaultOutputTopology?
    let activeProcesses: [AudioProcessEntry]
}

struct UnifiedLogSummary: Encodable {
    let contourEQCount: Int
    let overloadCount: Int
    let deadlinePriorCount: Int
    let btAudioErrorCount: Int
    let rtaidSilentCount: Int
}

struct UnifiedLogSlice: Encodable {
    let window: String
    let matchedCount: Int
    let truncated: Bool
    let error: String?
    let summary: UnifiedLogSummary
    let lines: [String]
}

struct DiagnosticReport: Encodable {
    let generatedAt: String
    let logDirectory: String
    let verdict: HealthVerdict
    let findings: [DiagnosticFinding]
    let process: ProcessSnapshot
    let state: DiagnosticStateSnapshot?
    let recentEvents: [DiagnosticEvent]
    let coreAudio: CoreAudioTopology
    let unifiedLogs: UnifiedLogSlice
}

// MARK: - Read-only Diagnostic Orchestrator

enum DiagnosticRunner {
    private static let staleThresholdSeconds: Double = 45.0
    private static let maxLogLines = 60
    private static let logCommandTimeoutSeconds: TimeInterval = 10.0

    static func run(window: String, tail: Int, asJSON: Bool) {
        let report = collect(window: window, tail: tail)
        if asJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(report)
                if let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            } catch {
                FileHandle.standardError.write(
                    Data("ContourEQ: could not encode diagnostic report: \(error.localizedDescription)\n".utf8)
                )
                exit(1)
            }
        } else {
            print(renderHumanSummary(report))
        }
    }

    static func collect(window: String, tail: Int) -> DiagnosticReport {
        let now = Date()
        let logDir = DiagnosticsRecorder.defaultLogDirectory()
        let state = DiagnosticsRecorder.readState(from: logDir)
        let recentEvents = DiagnosticsRecorder.readRecentEvents(limit: tail, from: logDir)
        let processSnapshot = inspectProcesses(state: state, now: now)
        let topology = inspectCoreAudioTopology()
        let unifiedLogs = inspectUnifiedLogs(window: window)
        let (verdict, findings) = evaluateHealth(
            process: processSnapshot,
            state: state,
            events: recentEvents,
            window: window,
            now: now,
            topology: topology,
            logs: unifiedLogs
        )

        return DiagnosticReport(
            generatedAt: DiagnosticsTimestamp.format(now),
            logDirectory: logDir.path,
            verdict: verdict,
            findings: findings,
            process: processSnapshot,
            state: state,
            recentEvents: recentEvents,
            coreAudio: topology,
            unifiedLogs: unifiedLogs
        )
    }

    // MARK: - Process & State Inspection

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private static func inspectProcesses(state: DiagnosticStateSnapshot?, now: Date) -> ProcessSnapshot {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let output = runCommand(executable: "/bin/ps", arguments: ["-axo", "pid=,etime=,comm="], timeout: 3.0).stdout
        var running: [ProcessEntry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 3, let pid = Int32(parts[0]), pid != selfPid else { continue }
            let elapsed = String(parts[1])
            let command = String(parts[2])
            let basename = URL(fileURLWithPath: command).lastPathComponent
            if basename == "ContourEQ" {
                running.append(ProcessEntry(pid: pid, elapsed: elapsed, command: command))
            }
        }

        let statePidAlive = state.map { isProcessAlive($0.pid) }
        var stateAge: Double?
        if let updatedAt = state?.updatedAt, let updatedDate = DiagnosticsTimestamp.parse(updatedAt) {
            stateAge = max(0, now.timeIntervalSince(updatedDate))
        }
        let isStale: Bool
        if let state {
            if statePidAlive == false && state.status != "stopped" {
                isStale = true
            } else if statePidAlive == true, state.status != "stopped", let age = stateAge, age > staleThresholdSeconds {
                isStale = true
            } else {
                isStale = false
            }
        } else {
            isStale = false
        }

        return ProcessSnapshot(
            runningProcesses: running,
            statePidAlive: statePidAlive,
            stateAgeSeconds: stateAge,
            stateIsStale: isStale
        )
    }

    // MARK: - Read-only CoreAudio Topology

    private static func propAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func getProp<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        as type: T.Type = T.self
    ) -> T? {
        var addr = propAddress(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        let raw = UnsafeMutableRawPointer(pointer)
        memset(raw, 0, Int(size))
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw) == noErr else {
            return nil
        }
        return pointer.pointee
    }

    private static func getPropString(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = propAddress(selector, scope: scope)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr,
              let cf = value?.takeRetainedValue()
        else {
            return nil
        }
        return cf as String
    }

    private static func getObjectList(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var addr = propAddress(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = ids.withUnsafeMutableBytes { buf in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buf.baseAddress!)
        }
        guard status == noErr else { return [] }
        let actualCount = Int(size) / MemoryLayout<AudioObjectID>.size
        return Array(ids.prefix(actualCount))
    }

    private static func fourCC(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        guard bytes.allSatisfy({ (32..<127).contains($0) }) else { return "unknown" }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    private static func inspectCoreAudioTopology() -> CoreAudioTopology {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let defaultOut: DefaultOutputTopology?
        if let deviceID: AudioObjectID = getProp(system, kAudioHardwarePropertyDefaultOutputDevice),
           deviceID != kAudioObjectUnknown
        {
            let name = getPropString(deviceID, kAudioObjectPropertyName) ?? "Unknown"
            let uid = getPropString(deviceID, kAudioDevicePropertyDeviceUID) ?? ""
            let transportRaw: UInt32 = getProp(deviceID, kAudioDevicePropertyTransportType) ?? 0
            let sampleRate: Double = getProp(deviceID, kAudioDevicePropertyNominalSampleRate) ?? 0
            let bufferFrames: UInt32 = getProp(deviceID, kAudioDevicePropertyBufferFrameSize) ?? 0
            let runningSomewhere: UInt32 = getProp(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0
            let outputLatency: UInt32 =
                getProp(deviceID, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput) ?? 0
            let safetyOffset: UInt32 =
                getProp(deviceID, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput) ?? 0

            defaultOut = DefaultOutputTopology(
                deviceID: deviceID,
                name: name,
                uid: uid,
                transport: fourCC(transportRaw),
                isWireless: eq_transport_is_wireless(transportRaw),
                sampleRate: sampleRate.isFinite ? sampleRate : 0,
                bufferFrames: bufferFrames,
                runningSomewhere: runningSomewhere != 0,
                outputLatencyFrames: outputLatency,
                safetyOffsetFrames: safetyOffset
            )
        } else {
            defaultOut = nil
        }

        let processIDs = getObjectList(system, kAudioHardwarePropertyProcessObjectList)
        var processes: [AudioProcessEntry] = []
        let targetID = defaultOut?.deviceID ?? kAudioObjectUnknown
        for proc in processIDs {
            let pid: pid_t = getProp(proc, kAudioProcessPropertyPID) ?? -1
            let bundleID = getPropString(proc, kAudioProcessPropertyBundleID) ?? ""
            let runOut: UInt32 = getProp(proc, kAudioProcessPropertyIsRunningOutput) ?? 0
            let runIn: UInt32 = getProp(proc, kAudioProcessPropertyIsRunningInput) ?? 0
            let inDevices = getObjectList(proc, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            let outDevices = getObjectList(proc, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            var activity = EqProcessAudioActivity(
                process_object_id: proc,
                is_self: bundleID == "com.nodelike.contoureq",
                running_input: runIn != 0,
                running_output: runOut != 0,
                has_input_device: !inDevices.isEmpty,
                outputs_to_target: targetID != kAudioObjectUnknown && outDevices.contains(targetID),
                target_in_input_scope: targetID != kAudioObjectUnknown && inDevices.contains(targetID)
            )
            let isDuplexCandidate = eq_process_is_duplex_voice_candidate(&activity)
            if runOut != 0 || runIn != 0 || !outDevices.isEmpty || !inDevices.isEmpty {
                processes.append(
                    AudioProcessEntry(
                        pid: pid,
                        bundleID: bundleID.isEmpty ? "(pid:\(pid))" : bundleID,
                        runningOutput: runOut != 0,
                        runningInput: runIn != 0,
                        inputDeviceIDs: inDevices,
                        outputDeviceIDs: outDevices,
                        isDuplexVoiceCandidate: isDuplexCandidate
                    )
                )
            }
        }
        processes.sort { lhs, rhs in
            if lhs.runningOutput != rhs.runningOutput { return lhs.runningOutput && !rhs.runningOutput }
            if lhs.runningInput != rhs.runningInput { return lhs.runningInput && !rhs.runningInput }
            return lhs.pid < rhs.pid
        }

        return CoreAudioTopology(defaultOutput: defaultOut, activeProcesses: processes)
    }

    // MARK: - Unified Logs

    private static func inspectUnifiedLogs(window: String) -> UnifiedLogSlice {
        let predicate =
            "subsystem == \"com.nodelike.contoureq\" OR "
            + "(process == \"coreaudiod\" AND ("
            + "eventMessage CONTAINS[c] \"overload\" OR "
            + "eventMessage CONTAINS \"RTAID\" OR "
            + "eventMessage CONTAINS \"HALS_MultiTap\" OR "
            + "eventMessage CONTAINS \"_DuckClientVolumeScalar\" OR "
            + "eventMessage CONTAINS \"Deadline is prior to Start time\" OR "
            + "eventMessage CONTAINS \"BTAudio\""
            + "))"

        let result = runCommand(
            executable: "/usr/bin/log",
            arguments: ["show", "--style", "compact", "--last", window, "--predicate", predicate],
            timeout: logCommandTimeoutSeconds
        )

        if let error = result.error {
            return UnifiedLogSlice(
                window: window,
                matchedCount: 0,
                truncated: false,
                error: error,
                summary: UnifiedLogSummary(
                    contourEQCount: 0,
                    overloadCount: 0,
                    deadlinePriorCount: 0,
                    btAudioErrorCount: 0,
                    rtaidSilentCount: 0
                ),
                lines: []
            )
        }

        let allLines = result.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.hasPrefix("Filtering the log data") && !$0.hasPrefix("Timestamp") }

        var contourCount = 0
        var overloadCount = 0
        var deadlineCount = 0
        var btAudioErrorCount = 0
        var rtaidSilentCount = 0

        for line in allLines {
            if line.contains("com.nodelike.contoureq") { contourCount += 1 }
            if line.localizedCaseInsensitiveContains("overload") { overloadCount += 1 }
            if line.contains("Deadline is prior to Start time") { deadlineCount += 1 }
            if line.contains("BTAudio") && (line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("fail")) {
                btAudioErrorCount += 1
            }
            if line.contains("RTAID")
                && (line.contains("rms:-120") || line.contains("rms:[-120")
                    || line.contains("peaks:-240") || line.contains("peaks:[-240"))
            {
                rtaidSilentCount += 1
            }
        }

        let truncated = allLines.count > maxLogLines
        let tailLines = truncated ? Array(allLines.suffix(maxLogLines)) : allLines

        return UnifiedLogSlice(
            window: window,
            matchedCount: allLines.count,
            truncated: truncated,
            error: nil,
            summary: UnifiedLogSummary(
                contourEQCount: contourCount,
                overloadCount: overloadCount,
                deadlinePriorCount: deadlineCount,
                btAudioErrorCount: btAudioErrorCount,
                rtaidSilentCount: rtaidSilentCount
            ),
            lines: tailLines
        )
    }

    private struct CommandOutput {
        let stdout: String
        let error: String?
    }

    private static func runCommand(executable: String, arguments: [String], timeout: TimeInterval) -> CommandOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let group = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        do {
            try process.run()
        } catch {
            return CommandOutput(stdout: "", error: "Failed to run \(executable): \(error.localizedDescription)")
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        if exitSemaphore.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 1.0)
            return CommandOutput(stdout: "", error: "\(executable) timed out after \(Int(timeout))s")
        }

        _ = group.wait(timeout: .now() + 2.0)
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let errText = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return CommandOutput(
                stdout: stdout,
                error: errText?.isEmpty == false ? errText : "\(executable) exited with code \(process.terminationStatus)"
            )
        }
        return CommandOutput(stdout: stdout, error: nil)
    }

    // MARK: - Automated Health Verdict

    private static func evaluateHealth(
        process: ProcessSnapshot,
        state: DiagnosticStateSnapshot?,
        events: [DiagnosticEvent],
        window: String,
        now: Date,
        topology: CoreAudioTopology,
        logs: UnifiedLogSlice
    ) -> (HealthVerdict, [DiagnosticFinding]) {
        var findings: [DiagnosticFinding] = []

        func add(_ severity: String, _ code: String, _ message: String) {
            findings.append(DiagnosticFinding(severity: severity, code: code, message: message))
        }

        let appRunning = !process.runningProcesses.isEmpty || process.statePidAlive == true

        if !appRunning {
            if let state, state.status == "running" {
                add(
                    "degraded",
                    "stale_dead_process",
                    "state.json reports status='running' for PID \(state.pid), but that process is no longer alive."
                )
            } else {
                add(
                    "warn",
                    "process_not_running",
                    "ContourEQ is not currently running."
                )
            }
        } else if process.stateIsStale {
            let ageText = process.stateAgeSeconds.map { "\(Int($0.rounded()))s" } ?? "unknown"
            add(
                "warn",
                "state_stale",
                "ContourEQ state.json is stale (last updated \(ageText) ago)."
            )
        }

        if let state, appRunning {
            switch state.status {
            case "error", "no_permission":
                let detail = state.lastError.isEmpty ? state.status : state.lastError
                add("degraded", "engine_\(state.status)", "Engine status is '\(state.status)': \(detail)")
            case "recovering":
                add("warn", "engine_recovering", "Engine is currently recovering/rebuilding the tap.")
            default:
                break
            }

            if state.health.excludedVoiceProcessCount > 0 {
                let bypassed = state.health.excludedVoiceProcesses.isEmpty
                    ? "\(state.health.excludedVoiceProcessCount) process(es)"
                    : state.health.excludedVoiceProcesses
                add(
                    "info",
                    "voice_call_bypass_active",
                    "Active duplex voice/VPIO call bypassed directly to hardware to preserve volume and AEC: \(bypassed)."
                )
            }

            if state.status == "running", let defaultOut = topology.defaultOutput {
                let contourPids = Set(process.runningProcesses.map(\.pid) + [state.pid])
                let activeOthers = topology.activeProcesses.filter { proc in
                    let bypassedVoice = state.health.excludedVoiceProcessCount > 0 && proc.isDuplexVoiceCandidate
                    return proc.runningOutput
                        && !bypassedVoice
                        && !contourPids.contains(proc.pid)
                        && proc.bundleID != "com.nodelike.contoureq"
                        && (proc.outputDeviceIDs.isEmpty || proc.outputDeviceIDs.contains(defaultOut.deviceID))
                }
                if !activeOthers.isEmpty {
                    let names = activeOthers.map(\.bundleID).joined(separator: ", ")
                    if state.health.callbacks > 0 && state.health.nonzeroCallbacks == 0 {
                        add(
                            "degraded",
                            "wedged_silent_tap",
                            "ContourEQ is running with 0 non-zero callbacks (\(state.health.callbacks) total) while [\(names)] has runningOutput=1 on '\(defaultOut.name)'."
                        )
                    } else if !state.health.signalActive {
                        add(
                            "warn",
                            "silent_signal_while_output_active",
                            "Tap signal is currently inactive while [\(names)] has runningOutput=1 on '\(defaultOut.name)' (either an idle silent browser stream or a wedged tap)."
                        )
                    }
                }
            }
        }

        if let defaultOut = topology.defaultOutput, defaultOut.isWireless {
            let stateBuffer = state?.latency.effectiveBufferFrames ?? 0
            if (defaultOut.bufferFrames > 0 && defaultOut.bufferFrames < EQ_WIRELESS_MIN_BUFFER_FRAMES)
                || (stateBuffer > 0 && stateBuffer < EQ_WIRELESS_MIN_BUFFER_FRAMES)
            {
                add(
                    "warn",
                    "low_wireless_buffer",
                    "Wireless output '\(defaultOut.name)' (\(defaultOut.transport)) is below the \(EQ_WIRELESS_MIN_BUFFER_FRAMES)-frame floor (HAL=\(defaultOut.bufferFrames), engine=\(stateBuffer))."
                )
            }
        }

        let windowedEvents = DiagnosticsWindow.filter(events, window: window, referenceDate: now)

        let recentExhausted = windowedEvents.filter { $0.kind == .silentTapExhausted }
        if !recentExhausted.isEmpty {
            add(
                "degraded",
                "silent_tap_exhausted",
                "Silent-tap recovery exhausted \(recentExhausted.count) time(s) in the last \(window)."
            )
        }

        let recentDesyncExhausted = windowedEvents.filter { $0.kind == .tapDesyncExhausted }
        if !recentDesyncExhausted.isEmpty {
            add(
                "degraded",
                "tap_desync_exhausted",
                "Tap-desync recovery exhausted \(recentDesyncExhausted.count) time(s) in the last \(window)."
            )
        }

        let recentOverloadSilentExhausted = windowedEvents.filter { $0.kind == .overloadSilentExhausted }
        if !recentOverloadSilentExhausted.isEmpty {
            add(
                "degraded",
                "overload_silent_exhausted",
                "Post-overload silent-tap recovery exhausted \(recentOverloadSilentExhausted.count) time(s) in the last \(window)."
            )
        }

        let recentOverloadChopExhausted = windowedEvents.filter { $0.kind == .overloadChopExhausted }
        if !recentOverloadChopExhausted.isEmpty {
            add(
                "degraded",
                "overload_chop_exhausted",
                "Post-overload tap-chopping recovery exhausted \(recentOverloadChopExhausted.count) time(s) in the last \(window)."
            )
        }

        let recentBursts = windowedEvents.filter { $0.kind == .overloadBurst }
        if !recentBursts.isEmpty {
            add(
                "warn",
                "recent_overload_burst",
                "Recorded \(recentBursts.count) overload burst event(s) in the last \(window)."
            )
        }

        let recentOverloadRecoveries = windowedEvents.filter { $0.kind == .overloadRecovery }
        if !recentOverloadRecoveries.isEmpty {
            add(
                "warn",
                "recent_overload_recovery",
                "Triggered \(recentOverloadRecoveries.count) automatic active-playback overload recovery rebuild(s) in the last \(window)."
            )
        }

        let recentSilentRecoveries = windowedEvents.filter { $0.kind == .silentTapRecovery }
        if !recentSilentRecoveries.isEmpty {
            add(
                "warn",
                "recent_silent_tap_recovery",
                "Triggered \(recentSilentRecoveries.count) automatic silent-tap recovery rebuild(s) in the last \(window)."
            )
        }

        let recentDesyncRecoveries = windowedEvents.filter { $0.kind == .tapDesyncRecovery }
        if !recentDesyncRecoveries.isEmpty {
            add(
                "warn",
                "recent_tap_desync_recovery",
                "Triggered \(recentDesyncRecoveries.count) automatic tap-desync recovery rebuild(s) in the last \(window)."
            )
        }

        let recentOverloadSilentRecoveries = windowedEvents.filter { $0.kind == .overloadSilentRecovery }
        if !recentOverloadSilentRecoveries.isEmpty {
            add(
                "warn",
                "recent_overload_silent_recovery",
                "Triggered \(recentOverloadSilentRecoveries.count) automatic post-overload silent-tap recovery rebuild(s) in the last \(window)."
            )
        }

        let recentOverloadChopRecoveries = windowedEvents.filter { $0.kind == .overloadChopRecovery }
        if !recentOverloadChopRecoveries.isEmpty {
            add(
                "warn",
                "recent_overload_chop_recovery",
                "Triggered \(recentOverloadChopRecoveries.count) automatic post-overload tap-chopping recovery rebuild(s) in the last \(window)."
            )
        }

        let recentMidSessionSilentRecoveries = windowedEvents.filter { $0.kind == .midSessionSilentRecovery }
        if !recentMidSessionSilentRecoveries.isEmpty {
            add(
                "warn",
                "recent_mid_session_silent_recovery",
                "Triggered \(recentMidSessionSilentRecoveries.count) automatic mid-session silent-tap recovery rebuild(s) in the last \(window)."
            )
        }

        let recentInPlaceRejected = windowedEvents.filter { $0.kind == .voiceExclusionInPlaceFailed }
        if !recentInPlaceRejected.isEmpty {
            add(
                "warn",
                "voice_exclusion_in_place_rejected",
                "Core Audio rejected \(recentInPlaceRejected.count) in-place tap exclusion update(s) in the last \(window); "
                    + "the tap was rebuilt instead (brief un-EQ'd gap)."
            )
        }

        if logs.summary.deadlinePriorCount > 0 {
            add(
                "warn",
                "coreaudio_deadline_prior",
                "coreaudiod logged 'Deadline is prior to Start time' \(logs.summary.deadlinePriorCount) time(s) in the last \(logs.window)."
            )
        }

        if logs.summary.btAudioErrorCount > 0 {
            add(
                "warn",
                "btaudio_errors",
                "coreaudiod logged \(logs.summary.btAudioErrorCount) BTAudio error(s) in the last \(logs.window)."
            )
        }

        let verdict: HealthVerdict
        if findings.contains(where: { $0.severity == "degraded" }) {
            verdict = .degraded
        } else if findings.contains(where: { $0.severity == "warn" }) {
            verdict = .warn
        } else {
            verdict = .healthy
        }

        if findings.isEmpty {
            add("info", "ok", "No anomalies detected.")
        }

        return (verdict, findings)
    }

    // MARK: - Human-Readable Renderer

    private static func renderHumanSummary(_ report: DiagnosticReport) -> String {
        var lines: [String] = []
        lines.append("ContourEQ Diagnostics [\(report.verdict.rawValue)] (\(report.generatedAt))")
        lines.append("Log directory: \(report.logDirectory)")
        lines.append("")

        lines.append("Findings:")
        for finding in report.findings {
            lines.append("  [\(finding.severity.uppercased())] \(finding.code): \(finding.message)")
        }
        lines.append("")

        lines.append("Process & Engine State:")
        if report.process.runningProcesses.isEmpty {
            lines.append("  Running ContourEQ processes: none")
        } else {
            for proc in report.process.runningProcesses {
                lines.append("  Process: pid=\(proc.pid) elapsed=\(proc.elapsed) cmd=\(proc.command)")
            }
        }
        if let state = report.state {
            let ageStr = report.process.stateAgeSeconds.map { String(format: "%.1fs ago", $0) } ?? "unknown"
            let aliveStr = report.process.statePidAlive.map { $0 ? "alive" : "dead" } ?? "unknown"
            lines.append("  State file: pid=\(state.pid) (\(aliveStr)), version=\(state.appVersion), updated=\(ageStr)\(report.process.stateIsStale ? " [STALE]" : "")")
            lines.append("  Status: \(state.status) | signalActive=\(state.health.signalActive)")
            if let dev = state.device {
                lines.append("  Device: \(dev.name) (\(dev.connection), \(Int(dev.sampleRate.rounded())) Hz) uid=\(dev.uid)")
            }
            lines.append(
                String(
                    format: "  Buffer/Latency: req=%d eff=%d fr | out=%.2f ms total=%.2f ms",
                    state.latency.requestedBufferFrames,
                    state.latency.effectiveBufferFrames,
                    state.latency.outputMs,
                    state.latency.totalMs
                )
            )
            lines.append(
                "  Health: cb=\(state.health.callbacks) nonzero=\(state.health.nonzeroCallbacks) "
                + "dropouts=\(state.health.abruptZeroDropouts) "
                + "overloads=\(state.health.overloadCount) recoveries=\(state.health.recoveryCount) "
                + "silentRecoveries=\(state.health.silentRecoveryCount) "
                + "desyncRecoveries=\(state.health.desyncRecoveryCount) "
                + "excludedVoice=\(state.health.excludedVoiceProcessCount)"
                + (state.health.excludedVoiceProcesses.isEmpty ? "" : " (\(state.health.excludedVoiceProcesses))")
            )
            lines.append(
                String(
                    format: "  Profile: %@ (%@) mode=%@ bypass=%@ preamp=%+.1f dB",
                    state.profile.name,
                    state.profile.id,
                    state.profile.headroomMode,
                    state.profile.isBypassed ? "on" : "off",
                    state.profile.effectivePreampDb
                )
            )
            if !state.lastError.isEmpty {
                lines.append("  Last error: \(state.lastError)")
            }
        } else {
            lines.append("  State file: not found")
        }
        lines.append("")

        lines.append("CoreAudio Topology:")
        if let out = report.coreAudio.defaultOutput {
            lines.append(
                "  Default output: \(out.name) [id=\(out.deviceID), transport=\(out.transport)\(out.isWireless ? " wireless" : "")]"
            )
            lines.append(
                "    uid=\(out.uid) rate=\(Int(out.sampleRate.rounded())) Hz buffer=\(out.bufferFrames) fr "
                + "runningSomewhere=\(out.runningSomewhere) outLatency=\(out.outputLatencyFrames) fr safety=\(out.safetyOffsetFrames) fr"
            )
        } else {
            lines.append("  Default output: unavailable")
        }
        if report.coreAudio.activeProcesses.isEmpty {
            lines.append("  Active audio processes: none")
        } else {
            lines.append("  Active audio processes (\(report.coreAudio.activeProcesses.count)):")
            for proc in report.coreAudio.activeProcesses {
                let inDevices = proc.inputDeviceIDs.map(String.init).joined(separator: ",")
                let outDevices = proc.outputDeviceIDs.map(String.init).joined(separator: ",")
                lines.append(
                    "    pid=\(proc.pid) \(proc.bundleID) runOut=\(proc.runningOutput ? 1 : 0) "
                    + "runIn=\(proc.runningInput ? 1 : 0) inDevices=[\(inDevices)] outDevices=[\(outDevices)]"
                    + (proc.isDuplexVoiceCandidate ? " [duplex-voice]" : "")
                )
            }
        }
        lines.append("")

        lines.append("Recent Flight-Recorder Events (\(report.recentEvents.count)):")
        if report.recentEvents.isEmpty {
            lines.append("  (none)")
        } else {
            for event in report.recentEvents {
                lines.append(
                    "  \(event.timestamp) [\(event.kind.rawValue)] buf=\(event.bufferFrames) "
                    + "ovl=\(event.overloadCount) rec=\(event.recoveryCount) \(event.detail)"
                )
            }
        }
        lines.append("")

        lines.append(
            "Unified Logs (last \(report.unifiedLogs.window), matched=\(report.unifiedLogs.matchedCount)"
            + "\(report.unifiedLogs.truncated ? ", showing last \(report.unifiedLogs.lines.count)" : "")):"
        )
        if let err = report.unifiedLogs.error {
            lines.append("  (unavailable: \(err))")
        } else {
            let s = report.unifiedLogs.summary
            lines.append(
                "  Summary: contoureq=\(s.contourEQCount) overloads=\(s.overloadCount) "
                + "deadlinePrior=\(s.deadlinePriorCount) btAudioErrors=\(s.btAudioErrorCount) rtaidSilent=\(s.rtaidSilentCount)"
            )
            if report.unifiedLogs.lines.isEmpty {
                lines.append("  (no matching log entries)")
            } else {
                for logLine in report.unifiedLogs.lines.suffix(20) {
                    lines.append("  \(logLine)")
                }
            }
        }

        return lines.joined(separator: "\n")
    }
}
