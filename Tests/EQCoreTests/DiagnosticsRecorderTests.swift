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
    }
}
