import EQAppCore
import EQCoreC
import Foundation
import XCTest

final class DiagnosticsRecorderTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContourEQDiagnosticsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func sampleState(status: String = "running", callbacks: UInt64 = 1200) -> DiagnosticStateSnapshot {
        DiagnosticStateSnapshot(
            pid: 4242,
            appVersion: "0.2.0",
            updatedAt: "2026-12-01T02:36:57.151Z",
            status: status,
            lastError: "",
            device: .init(
                uid: "bt-sa-d40m2",
                name: "SA-D40M2",
                connection: "bluetooth",
                sampleRate: 44_100,
                isVirtual: false
            ),
            latency: .init(
                sampleRate: 44_100,
                requestedBufferFrames: 64,
                effectiveBufferFrames: 512,
                outputMs: 236.10,
                totalMs: 247.71
            ),
            health: .init(
                callbacks: callbacks,
                nonzeroCallbacks: callbacks > 0 ? callbacks - 5 : 0,
                overloadCount: 1,
                recoveryCount: 0,
                silentRecoveryCount: 0,
                signalActive: true,
                inputPeakDb: -12.5,
                outputPeakDb: -13.0,
                clippingPrevented: false
            ),
            profile: .init(
                id: "flat",
                name: "Flat",
                headroomMode: "clean",
                isBypassed: false,
                effectivePreampDb: 0
            )
        )
    }

    private func sampleEvent(index: Int, kind: EngineEventKind = .overloadIgnored, detail: String? = nil) -> DiagnosticEvent {
        DiagnosticEvent(
            timestamp: String(format: "2026-12-01T02:36:%02d.000Z", index % 60),
            kind: kind,
            deviceUid: "bt-sa-d40m2",
            bufferFrames: 512,
            latencyMs: 247.71,
            overloadCount: UInt64(index),
            recoveryCount: 0,
            detail: detail ?? "event-\(index)"
        )
    }

    func testStateJsonAtomicWriteAndRoundTripDecoding() throws {
        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        let initial = sampleState(status: "running", callbacks: 100)
        recorder.writeState(initial)
        recorder.flush()

        let decoded1 = DiagnosticsRecorder.readState(from: tempDir)
        XCTAssertEqual(decoded1, initial)

        // Subsequent write atomically replaces state.json with updated values.
        let updated = sampleState(status: "stopped", callbacks: 500)
        recorder.writeState(updated)
        recorder.flush()

        let decoded2 = DiagnosticsRecorder.readState(from: tempDir)
        XCTAssertEqual(decoded2, updated)
    }

    func testEventsJsonlAppendAndSizeRotation() throws {
        // Small threshold triggers deterministic rotation into events.1.jsonl while retaining
        // >= 5 recent events across events.1.jsonl + events.jsonl.
        let limitBytes: UInt64 = 1_200
        let recorder = DiagnosticsRecorder(directoryURL: tempDir, maxEventsFileBytes: limitBytes)
        let padding = String(repeating: "x", count: 80)

        for i in 1...10 {
            recorder.recordEvent(sampleEvent(index: i, detail: "entry-\(i)-\(padding)"))
        }
        recorder.flush()

        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.eventsFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.rotatedEventsFileURL.path))

        let currentSize = try FileManager.default.attributesOfItem(atPath: recorder.eventsFileURL.path)[.size] as? UInt64 ?? 0
        let rotatedSize = try FileManager.default.attributesOfItem(atPath: recorder.rotatedEventsFileURL.path)[.size] as? UInt64 ?? 0
        XCTAssertGreaterThan(currentSize, 0)
        XCTAssertLessThanOrEqual(currentSize, limitBytes)
        XCTAssertGreaterThan(rotatedSize, 0)
        XCTAssertLessThanOrEqual(rotatedSize, limitBytes)

        // Reader merges events.1.jsonl + events.jsonl in chronological order.
        let tail = DiagnosticsRecorder.readRecentEvents(limit: 5, from: tempDir)
        XCTAssertEqual(tail.count, 5)
        XCTAssertEqual(tail.map(\.overloadCount), [6, 7, 8, 9, 10])
    }

    func testRecentEventsRingCappedAtThirtyInStateJson() throws {
        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        let baseState = sampleState()
        recorder.writeState(baseState)

        for i in 1...45 {
            recorder.recordEvent(sampleEvent(index: i, kind: i == 45 ? .overloadBurst : .overloadIgnored))
        }
        recorder.flush()

        let state = try XCTUnwrap(DiagnosticsRecorder.readState(from: tempDir))
        XCTAssertEqual(state.recentEvents.count, DiagnosticsRecorder.maxRecentEvents)
        XCTAssertEqual(state.recentEvents.first?.overloadCount, 16)
        XCTAssertEqual(state.recentEvents.last?.overloadCount, 45)
        XCTAssertEqual(state.recentEvents.last?.kind, .overloadBurst)
    }

    func testDefaultLogDirectoryRespectsEnvironmentOverride() {
        let custom = DiagnosticsRecorder.defaultLogDirectory(
            environment: [DiagnosticsRecorder.logDirEnvironmentKey: tempDir.path]
        )
        XCTAssertEqual(custom.standardizedFileURL.path, tempDir.standardizedFileURL.path)

        let fallback = DiagnosticsRecorder.defaultLogDirectory(environment: [:])
        XCTAssertTrue(fallback.path.hasSuffix("/Library/Logs/ContourEQ"))
    }

    func testVoiceExclusionEventAndHealthFieldsRoundTripAndLegacyDecode() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_VOICE_EXCLUSION_CHANGED), .voiceExclusionChanged)
        XCTAssertEqual(EngineEventKind(EQ_EVENT_VOICE_EXCLUSION_IN_PLACE), .voiceExclusionInPlace)
        XCTAssertEqual(EngineEventKind(EQ_EVENT_VOICE_EXCLUSION_IN_PLACE_FAILED), .voiceExclusionInPlaceFailed)
        XCTAssertEqual(EngineEventKind.voiceExclusionInPlace.rawValue, "voice_exclusion_in_place")
        XCTAssertEqual(EngineEventKind.voiceExclusionInPlaceFailed.rawValue, "voice_exclusion_in_place_failed")
        XCTAssertEqual(EngineEventKind.voiceExclusionChanged.rawValue, "voice_exclusion_changed")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        let withVoice = DiagnosticStateSnapshot(
            pid: 4242,
            appVersion: "0.2.0",
            updatedAt: "2026-12-12T02:30:37.400Z",
            status: "running",
            lastError: "",
            device: .init(
                uid: "BuiltInSpeakerDevice",
                name: "MacBook Pro Speakers",
                connection: "built_in",
                sampleRate: 48_000,
                isVirtual: false
            ),
            latency: .init(
                sampleRate: 48_000,
                requestedBufferFrames: 64,
                effectiveBufferFrames: 64,
                outputMs: 18.0,
                totalMs: 20.3
            ),
            health: .init(
                callbacks: 1000,
                nonzeroCallbacks: 900,
                overloadCount: 0,
                recoveryCount: 1,
                silentRecoveryCount: 0,
                signalActive: false,
                inputPeakDb: -120,
                outputPeakDb: -120,
                clippingPrevented: false,
                excludedVoiceProcessCount: 1,
                excludedVoiceProcesses: "net.whatsapp.WhatsApp (97168)"
            ),
            profile: .init(
                id: "macbook-pro-speakers",
                name: "MacBook Pro Speakers",
                headroomMode: "punch",
                isBypassed: false,
                effectivePreampDb: -3.0
            )
        )
        recorder.writeState(withVoice)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .voiceExclusionChanged,
            detail: "Bypassing active voice/duplex call directly to hardware: net.whatsapp.WhatsApp (97168)"
        ))
        recorder.flush()

        let decoded = try XCTUnwrap(DiagnosticsRecorder.readState(from: tempDir))
        XCTAssertEqual(decoded.health.excludedVoiceProcessCount, 1)
        XCTAssertEqual(decoded.health.excludedVoiceProcesses, "net.whatsapp.WhatsApp (97168)")
        XCTAssertEqual(decoded.recentEvents.last?.kind, .voiceExclusionChanged)

        // Legacy state.json without excludedVoiceProcessCount/excludedVoiceProcesses decodes cleanly.
        let legacyJSON = """
        {
          "appVersion": "0.2.0",
          "device": {"connection": "built_in", "isVirtual": false, "name": "MacBook Pro Speakers", "sampleRate": 48000, "uid": "BuiltInSpeakerDevice"},
          "health": {"callbacks": 10, "clippingPrevented": false, "inputPeakDb": -120, "nonzeroCallbacks": 5, "outputPeakDb": -120, "overloadCount": 0, "recoveryCount": 0, "signalActive": true, "silentRecoveryCount": 0},
          "lastError": "",
          "latency": {"effectiveBufferFrames": 64, "outputMs": 18, "requestedBufferFrames": 64, "sampleRate": 48000, "totalMs": 20.3},
          "pid": 123,
          "profile": {"effectivePreampDb": 0, "headroomMode": "clean", "id": "flat", "isBypassed": false, "name": "Flat"},
          "recentEvents": [],
          "status": "running",
          "updatedAt": "2026-12-11T21:00:00.000Z"
        }
        """
        let legacyDecoded = try JSONDecoder().decode(DiagnosticStateSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.health.excludedVoiceProcessCount, 0)
        XCTAssertEqual(legacyDecoded.health.excludedVoiceProcesses, "")
        XCTAssertEqual(legacyDecoded.health.abruptZeroDropouts, 0)
        XCTAssertEqual(legacyDecoded.health.desyncRecoveryCount, 0)
    }

    func testTapDesyncEventsAndHealthMetricsRoundTrip() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_TAP_DESYNC_RECOVERY), .tapDesyncRecovery)
        XCTAssertEqual(EngineEventKind.tapDesyncRecovery.rawValue, "tap_desync_recovery")
        XCTAssertEqual(EngineEventKind(EQ_EVENT_TAP_DESYNC_EXHAUSTED), .tapDesyncExhausted)
        XCTAssertEqual(EngineEventKind.tapDesyncExhausted.rawValue, "tap_desync_exhausted")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        let snapshot = DiagnosticStateSnapshot(
            pid: 5151,
            appVersion: "0.2.0",
            updatedAt: "2026-12-14T23:00:00.000Z",
            status: "running",
            lastError: "",
            device: .init(
                uid: "bt-sa-d40m2",
                name: "SA-D40M2",
                connection: "bluetooth",
                sampleRate: 44_100,
                isVirtual: false
            ),
            latency: .init(
                sampleRate: 44_100,
                requestedBufferFrames: 64,
                effectiveBufferFrames: 512,
                outputMs: 236.1,
                totalMs: 247.7
            ),
            health: .init(
                callbacks: 10_000,
                nonzeroCallbacks: 9_800,
                abruptZeroDropouts: 7,
                overloadCount: 0,
                recoveryCount: 2,
                silentRecoveryCount: 0,
                desyncRecoveryCount: 2,
                signalActive: true,
                inputPeakDb: -14.2,
                outputPeakDb: -15.0,
                clippingPrevented: false
            ),
            profile: .init(
                id: "flat",
                name: "Flat",
                headroomMode: "clean",
                isBypassed: false,
                effectivePreampDb: 0
            )
        )
        recorder.writeState(snapshot)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .tapDesyncRecovery,
            detail: "Mid-session tap desync detected; recovery attempt 1/3"
        ))
        recorder.recordEvent(sampleEvent(
            index: 2,
            kind: .tapDesyncExhausted,
            detail: "Tap desync recovery exhausted after 3 attempts"
        ))
        recorder.flush()

        let decoded = try XCTUnwrap(DiagnosticsRecorder.readState(from: tempDir))
        XCTAssertEqual(decoded.health.abruptZeroDropouts, 7)
        XCTAssertEqual(decoded.health.desyncRecoveryCount, 2)
        XCTAssertEqual(decoded.recentEvents.map(\.kind), [.tapDesyncRecovery, .tapDesyncExhausted])
    }

    func testDiagnosticsWindowDurationParsingAndEventFiltering() throws {
        XCTAssertEqual(DiagnosticsWindow.parseDuration("30s"), 30)
        XCTAssertEqual(DiagnosticsWindow.parseDuration("2m"), 120)
        XCTAssertEqual(DiagnosticsWindow.parseDuration("1h"), 3_600)
        XCTAssertEqual(DiagnosticsWindow.parseDuration("2d"), 172_800)
        XCTAssertEqual(DiagnosticsWindow.parseDuration("45"), 45)
        XCTAssertNil(DiagnosticsWindow.parseDuration(""))
        XCTAssertNil(DiagnosticsWindow.parseDuration("0m"))
        XCTAssertNil(DiagnosticsWindow.parseDuration("-5m"))
        XCTAssertNil(DiagnosticsWindow.parseDuration("abc"))

        let now = try XCTUnwrap(DiagnosticsTimestamp.parse("2026-12-14T23:30:00.000Z"))
        let staleExhausted = DiagnosticEvent(
            timestamp: "2026-12-14T23:10:00.000Z", // 20m old: outside 2m window
            kind: .silentTapExhausted,
            deviceUid: "bt-sa-d40m2",
            bufferFrames: 512,
            latencyMs: 247.7,
            overloadCount: 0,
            recoveryCount: 2,
            detail: "historical exhaustion"
        )
        let staleDesync = DiagnosticEvent(
            timestamp: "2026-12-14T23:27:59.000Z", // 2m01s old: just outside 2m window
            kind: .tapDesyncExhausted,
            deviceUid: "bt-sa-d40m2",
            bufferFrames: 512,
            latencyMs: 247.7,
            overloadCount: 0,
            recoveryCount: 3,
            detail: "just outside window"
        )
        let boundaryEvent = DiagnosticEvent(
            timestamp: "2026-12-14T23:28:00.000Z", // exactly 2m old: included
            kind: .tapDesyncRecovery,
            deviceUid: "bt-sa-d40m2",
            bufferFrames: 512,
            latencyMs: 247.7,
            overloadCount: 0,
            recoveryCount: 1,
            detail: "boundary recovery"
        )
        let freshEvent = DiagnosticEvent(
            timestamp: "2026-12-14T23:29:30.000Z", // 30s old: included
            kind: .started,
            deviceUid: "bt-sa-d40m2",
            bufferFrames: 512,
            latencyMs: 247.7,
            overloadCount: 0,
            recoveryCount: 0,
            detail: "fresh start"
        )

        let all = [staleExhausted, staleDesync, boundaryEvent, freshEvent]
        let filtered2m = DiagnosticsWindow.filter(all, window: "2m", referenceDate: now)
        XCTAssertEqual(filtered2m.map(\.detail), ["boundary recovery", "fresh start"])
        XCTAssertFalse(filtered2m.contains(where: { $0.kind == .silentTapExhausted || $0.kind == .tapDesyncExhausted }))

        let filtered30m = DiagnosticsWindow.filter(all, window: "30m", referenceDate: now)
        XCTAssertEqual(filtered30m.count, 4)
    }

    func testOverloadSilentRecoveryAndExhaustedEventMappingAndPersistence() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_OVERLOAD_SILENT_RECOVERY), .overloadSilentRecovery)
        XCTAssertEqual(EngineEventKind(EQ_EVENT_OVERLOAD_SILENT_EXHAUSTED), .overloadSilentExhausted)
        XCTAssertEqual(EngineEventKind.overloadSilentRecovery.rawValue, "overload_silent_recovery")
        XCTAssertEqual(EngineEventKind.overloadSilentExhausted.rawValue, "overload_silent_exhausted")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .overloadIgnored,
            detail: "Overload blip ignored (1/3 in 2000 ms window); watching tap signal"
        ))
        recorder.recordEvent(sampleEvent(
            index: 2,
            kind: .overloadSilentRecovery,
            detail: "Post-overload silent tap detected; recovery attempt 1/2"
        ))
        recorder.recordEvent(sampleEvent(
            index: 3,
            kind: .overloadSilentExhausted,
            detail: "Post-overload silent tap recovery exhausted after 2 attempts"
        ))
        recorder.flush()

        let events = DiagnosticsRecorder.readRecentEvents(limit: 10, from: tempDir)
        XCTAssertEqual(
            events.map(\.kind),
            [.overloadIgnored, .overloadSilentRecovery, .overloadSilentExhausted]
        )
        XCTAssertTrue(events[0].detail.contains("watching tap signal"))
        XCTAssertTrue(events[1].detail.contains("1/2"))
        XCTAssertTrue(events[2].detail.contains("exhausted"))
    }

    func testOverloadChopRecoveryAndExhaustedEventMappingAndPersistence() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_OVERLOAD_CHOP_RECOVERY), .overloadChopRecovery)
        XCTAssertEqual(EngineEventKind(EQ_EVENT_OVERLOAD_CHOP_EXHAUSTED), .overloadChopExhausted)
        XCTAssertEqual(EngineEventKind.overloadChopRecovery.rawValue, "overload_chop_recovery")
        XCTAssertEqual(EngineEventKind.overloadChopExhausted.rawValue, "overload_chop_exhausted")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .overloadChopRecovery,
            detail: "Post-overload tap chopping detected; recovery attempt 1/2 (dropouts=+94, total=96)"
        ))
        recorder.recordEvent(sampleEvent(
            index: 2,
            kind: .overloadChopExhausted,
            detail: "Post-overload tap chopping recovery exhausted after 2 attempts; halting automatic retries until clean playback resumes (dropouts=+94, total=284)"
        ))
        recorder.flush()

        let events = DiagnosticsRecorder.readRecentEvents(limit: 10, from: tempDir)
        XCTAssertEqual(events.map(\.kind), [.overloadChopRecovery, .overloadChopExhausted])
        XCTAssertTrue(events[0].detail.contains("dropouts=+94"))
        XCTAssertTrue(events[1].detail.contains("exhausted"))
    }

    func testMidSessionSilentRecoveryEventMappingAndPersistence() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_MID_SESSION_SILENT_RECOVERY), .midSessionSilentRecovery)
        XCTAssertEqual(EngineEventKind.midSessionSilentRecovery.rawValue, "mid_session_silent_recovery")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .midSessionSilentRecovery,
            detail: "Mid-session abrupt silent tap detected; recovery attempt 1/3 (onset_dropouts=+1, silent_ticks=2, total=13)"
        ))
        recorder.flush()

        let events = DiagnosticsRecorder.readRecentEvents(limit: 10, from: tempDir)
        XCTAssertEqual(events.map(\.kind), [.midSessionSilentRecovery])
        XCTAssertTrue(events[0].detail.contains("onset_dropouts=+1"))
    }

    func testOverloadRecoveryEventMappingAndPersistence() throws {
        XCTAssertEqual(EngineEventKind(EQ_EVENT_OVERLOAD_RECOVERY), .overloadRecovery)
        XCTAssertEqual(EngineEventKind.overloadRecovery.rawValue, "overload_recovery")

        let recorder = DiagnosticsRecorder(directoryURL: tempDir)
        recorder.recordEvent(sampleEvent(
            index: 1,
            kind: .overloadRecovery,
            detail: "Active-playback overload detected; scheduling debounced tap recovery (debounce 350 ms, settle 250 ms)"
        ))
        recorder.flush()

        let events = DiagnosticsRecorder.readRecentEvents(limit: 10, from: tempDir)
        XCTAssertEqual(events.map(\.kind), [.overloadRecovery])
        XCTAssertTrue(events[0].detail.contains("debounce 350 ms"))
    }
}
