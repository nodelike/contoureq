import CoreAudio
import EQCoreC
import XCTest

final class TapEnginePolicyTests: XCTestCase {

    // MARK: - Wireless transport classification & buffer floor

    func testWirelessTransportClassification() {
        XCTAssertTrue(eq_transport_is_wireless(kAudioDeviceTransportTypeBluetooth))
        XCTAssertTrue(eq_transport_is_wireless(kAudioDeviceTransportTypeBluetoothLE))
        XCTAssertTrue(eq_transport_is_wireless(kAudioDeviceTransportTypeAirPlay))

        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeBuiltIn))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeUSB))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeHDMI))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeDisplayPort))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeThunderbolt))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypePCI))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeVirtual))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeAggregate))
        XCTAssertFalse(eq_transport_is_wireless(kAudioDeviceTransportTypeUnknown))
    }

    func testWirelessDevicesEnforce512FrameMinimumFloor() {
        XCTAssertEqual(EQ_WIRELESS_MIN_BUFFER_FRAMES, 512)

        for transport in [
            kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAirPlay,
        ] {
            // SA-D40M2-style range (14..1024): 64/128/256 all clamp up to 512.
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 14, 1024), 512)
            XCTAssertEqual(eq_engine_effective_buffer_frames(128, transport, 14, 1024), 512)
            XCTAssertEqual(eq_engine_effective_buffer_frames(256, transport, 14, 1024), 512)
            XCTAssertEqual(eq_engine_effective_buffer_frames(512, transport, 14, 1024), 512)
            // Requests above the floor are preserved up to device max.
            XCTAssertEqual(eq_engine_effective_buffer_frames(1024, transport, 14, 1024), 1024)
            XCTAssertEqual(eq_engine_effective_buffer_frames(2048, transport, 14, 1024), 1024)
            // Hardware max below 512 is still respected.
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 14, 256), 256)
            // Missing HAL range (0..0) still enforces wireless floor.
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 0, 0), 512)
            // Zero target defaults cleanly and respects wireless floor.
            XCTAssertEqual(eq_engine_effective_buffer_frames(0, transport, 14, 1024), 512)
        }
    }

    func testWiredDevicesPreserveLowLatencyBufferTargets() {
        for transport in [
            kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeBuiltIn,
            kAudioDeviceTransportTypeHDMI,
            kAudioDeviceTransportTypeDisplayPort,
            kAudioDeviceTransportTypeThunderbolt,
        ] {
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 14, 4096), 64)
            XCTAssertEqual(eq_engine_effective_buffer_frames(128, transport, 14, 4096), 128)
            XCTAssertEqual(eq_engine_effective_buffer_frames(256, transport, 14, 4096), 256)
            // Hardware min/max still clamp wired devices.
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 128, 4096), 128)
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 0, 0), 64)
            // Zero target defaults to 64.
            XCTAssertEqual(eq_engine_effective_buffer_frames(0, transport, 14, 4096), 64)
            // Inverted/malformed HAL range does not trap.
            XCTAssertEqual(eq_engine_effective_buffer_frames(64, transport, 2048, 512), 512)
        }
    }

    // MARK: - Overload recovery backoff & stability reset

    func testOverloadBackoffEscalatesAndResetsAfterStablePeriod() {
        var backoff = EqOverloadBackoff()
        eq_overload_backoff_reset(&backoff)

        // First overload recovers quickly after the 150 ms burst debounce.
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, 10_000), 150)
        eq_overload_backoff_record_recovery(&backoff, 10_150)

        // Immediate consecutive overloads back off: 2s -> 4s -> 8s -> 16s -> 30s -> 30s.
        let expectedCooldowns: [Int64] = [2_000, 4_000, 8_000, 16_000, 30_000, 30_000]
        var now: Int64 = 10_150
        for cooldown in expectedCooldowns {
            let overloadAt = now + 50
            let delay = eq_overload_backoff_next_delay_ms(&backoff, overloadAt)
            XCTAssertEqual(delay, cooldown - 50, "expected cooldown \(cooldown) ms")
            now = overloadAt + delay
            eq_overload_backoff_record_recovery(&backoff, now)
        }

        // Overload right before 30 s stability window still enforces 30 s cap.
        let almostStable = now + 29_900
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, almostStable), 150)
        XCTAssertEqual(backoff.consecutive_count, 5)

        // Once 30 s passes without an overload, backoff resets cleanly to immediate 150 ms recovery.
        let afterStable = now + 30_000
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, afterStable), 150)
        XCTAssertEqual(backoff.consecutive_count, 0)
        eq_overload_backoff_record_recovery(&backoff, afterStable + 150)

        // Next rapid overload starts back at the 2 s first backoff step.
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, afterStable + 650), 1_500)
    }

    func testOverloadBackoffRespectsMinimumDebounceWhenCooldownElapsed() {
        var backoff = EqOverloadBackoff()
        eq_overload_backoff_reset(&backoff)
        eq_overload_backoff_record_recovery(&backoff, 1_000)

        // 5 s elapsed (> 2 s cooldown, < 30 s reset): still applies 150 ms burst debounce,
        // and does not reset consecutive_count.
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, 6_000), 150)
        XCTAssertEqual(backoff.consecutive_count, 1)

        // Defensive: non-monotonic timestamp never underflows.
        XCTAssertEqual(eq_overload_backoff_next_delay_ms(&backoff, 500), 2_000)
    }

    // MARK: - Latency estimation (no Bluetooth A2DP double counting)

    func testBluetoothA2DPLatencyIsNotDoubleCounted() {
        // Live SA-D40M2 metrics: 44.1 kHz, 9900-frame A2DP output latency mirrored onto aggregate input.
        var bt512 = EqLatencyInput(
            sample_rate: 44_100,
            buffer_frames: 512,
            output_device_latency: 9_900,
            output_stream_latency: 0,
            output_safety_offset: 0,
            target_input_latency: 9_900,
            aggregate_input_latency: 9_900,
            tap_stream_latency: 0,
            aggregate_input_safety_offset: 0
        )
        let est512 = eq_engine_compute_latency(&bt512)
        // Output: (9900 + 512) / 44100 = 236.10 ms; Total: (10412 + 512) / 44100 = 247.71 ms.
        XCTAssertEqual(est512.output_latency_ms, 10_412.0 * 1000.0 / 44_100.0, accuracy: 0.01)
        XCTAssertEqual(est512.estimated_total_latency_ms, 10_924.0 * 1000.0 / 44_100.0, accuracy: 0.01)
        XCTAssertLessThan(est512.estimated_total_latency_ms, 255.0)

        // Even if target_input_latency reports 0 while aggregate mirrors output_device_latency:
        bt512.target_input_latency = 0
        let estMirrored = eq_engine_compute_latency(&bt512)
        XCTAssertEqual(estMirrored.estimated_total_latency_ms, est512.estimated_total_latency_ms, accuracy: 0.001)
    }

    func testWiredDacAndBuiltInSpeakerLatencyStayAccurate() {
        // Wired USB DAC (e.g. AP6 @ 44.1 kHz, 64 frames): ~4.74 ms total (131 out + 78 capture frames).
        var dac = EqLatencyInput(
            sample_rate: 44_100,
            buffer_frames: 64,
            output_device_latency: 20,
            output_stream_latency: 0,
            output_safety_offset: 47,
            target_input_latency: 0,
            aggregate_input_latency: 0,
            tap_stream_latency: 0,
            aggregate_input_safety_offset: 14
        )
        let dacEst = eq_engine_compute_latency(&dac)
        XCTAssertEqual(dacEst.output_latency_ms, 131.0 * 1000.0 / 44_100.0, accuracy: 0.01)
        XCTAssertEqual(dacEst.estimated_total_latency_ms, 209.0 * 1000.0 / 44_100.0, accuracy: 0.01)

        // Genuine extra tap latency above mirrored device latency is preserved.
        var extraTap = EqLatencyInput(
            sample_rate: 48_000,
            buffer_frames: 128,
            output_device_latency: 100,
            output_stream_latency: 0,
            output_safety_offset: 0,
            target_input_latency: 0,
            aggregate_input_latency: 300,
            tap_stream_latency: 32,
            aggregate_input_safety_offset: 16
        )
        let extraEst = eq_engine_compute_latency(&extraTap)
        // Output: 228 frames; Capture: 128 + (300 - 100) + 32 + 16 = 376 frames; Total: 604 frames.
        XCTAssertEqual(extraEst.output_latency_ms, 228.0 * 1000.0 / 48_000.0, accuracy: 0.01)
        XCTAssertEqual(extraEst.estimated_total_latency_ms, 604.0 * 1000.0 / 48_000.0, accuracy: 0.01)

        // Invalid sample rates fail safely to 0 without NaN/Inf.
        var badRate = dac
        badRate.sample_rate = 0
        let zeroEst = eq_engine_compute_latency(&badRate)
        XCTAssertEqual(zeroEst.output_latency_ms, 0)
        XCTAssertEqual(zeroEst.estimated_total_latency_ms, 0)
    }

    // MARK: - Burst-threshold overload detection (2026-12-01 02:36:57 regression)

    func testSingleBenignOverloadDoesNotTriggerRebuild() {
        XCTAssertEqual(EQ_OVERLOAD_BURST_THRESHOLD, 3)
        XCTAssertEqual(EQ_OVERLOAD_BURST_WINDOW_MS, 2000)
        XCTAssertEqual(EQ_REBUILD_SETTLE_MS, 250)
        XCTAssertEqual(EQ_SILENT_RECOVERY_SETTLE_MS, 500)
        XCTAssertEqual(EQ_SILENT_RECOVERY_MAX_ATTEMPTS, 2)

        // Reproduces 2026-12-01 02:36:57.151: a single benign Bluetooth volume-ramp
        // overload blip (lateness=8, safety_violation_sample_gap=0) MUST NOT rebuild.
        var burst = EqOverloadBurst()
        eq_overload_burst_reset(&burst)

        XCTAssertFalse(eq_overload_burst_record(&burst, 10_000))
        XCTAssertEqual(burst.count, 1)

        // A second isolated blip still does not tear down a healthy tap.
        XCTAssertFalse(eq_overload_burst_record(&burst, 10_500))
        XCTAssertEqual(burst.count, 2)
    }

    func testThreeOverloadsWithinTwoSecondsTriggerBurstAndResetWindow() {
        var burst = EqOverloadBurst()
        eq_overload_burst_reset(&burst)

        XCTAssertFalse(eq_overload_burst_record(&burst, 10_000))
        XCTAssertFalse(eq_overload_burst_record(&burst, 11_000))
        // Third event exactly at the 2000 ms boundary triggers the burst and resets the window.
        XCTAssertTrue(eq_overload_burst_record(&burst, 12_000))
        XCTAssertEqual(burst.count, 0)

        // A subsequent single event starts a fresh window and does not immediately re-trigger.
        XCTAssertFalse(eq_overload_burst_record(&burst, 12_100))
        XCTAssertEqual(burst.count, 1)
    }

    func testOverloadsSpacedBeyondTwoSecondsNeverTriggerBurst() {
        var burst = EqOverloadBurst()
        eq_overload_burst_reset(&burst)

        // Three blips spaced 2001 ms apart fall outside the 2000 ms burst window.
        XCTAssertFalse(eq_overload_burst_record(&burst, 10_000))
        XCTAssertFalse(eq_overload_burst_record(&burst, 12_001))
        XCTAssertFalse(eq_overload_burst_record(&burst, 14_002))
        XCTAssertEqual(burst.count, 1)

        // Two close blips followed by a third after the first expires still only has 2 in window.
        eq_overload_burst_reset(&burst)
        XCTAssertFalse(eq_overload_burst_record(&burst, 20_000))
        XCTAssertFalse(eq_overload_burst_record(&burst, 21_500))
        XCTAssertFalse(eq_overload_burst_record(&burst, 22_001))
        XCTAssertEqual(burst.count, 2)
        // A fourth event within 2000 ms of 21_500 now completes 3-in-window.
        XCTAssertTrue(eq_overload_burst_record(&burst, 23_400))
    }

    // MARK: - Post-rebuild silent-tap recovery & idle browser safety

    func testRecentSignalWindowMatchesSampleRateAndBufferSize() {
        // 44.1 kHz @ 512 frames -> ~86.13 callbacks/s -> 5s window is ceil(430.66) = 431 callbacks.
        XCTAssertTrue(eq_tap_has_recent_signal(1_000, 100, 1_000, 44_100, 512))
        XCTAssertTrue(eq_tap_has_recent_signal(1_431, 100, 1_000, 44_100, 512))
        XCTAssertFalse(eq_tap_has_recent_signal(1_432, 100, 1_000, 44_100, 512))
        // Zero non-zero callbacks in the session is never recent signal.
        XCTAssertFalse(eq_tap_has_recent_signal(1_000, 0, 1_000, 44_100, 512))
        // Relaxed-atomic skew where last_signal_callback > callbacks counts as active.
        XCTAssertTrue(eq_tap_has_recent_signal(1_000, 1, 1_001, 44_100, 512))
    }

    func testPostRebuildWedgedSilentTapRecoversBoundedAndStopsAfterMaxAttempts() {
        // Reproduces 2026-12-01 02:36:57: Spotify was actively playing before rebuild,
        // then the new tap muted Spotify and delivered pure silence forever.
        var policy = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&policy)

        // Prior session had active audio -> latches ever_had_signal = true.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, true, true), EQ_SILENT_ACTION_NONE)
        XCTAssertTrue(policy.ever_had_signal)

        // Rebuild starts while outgoing session had recent non-zero signal.
        eq_silent_tap_prepare_rebuild(&policy, true, false)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertTrue(policy.expect_signal)

        // Attempt 1: 2 watchdog ticks (4s) of silence while Spotify plays triggers recovery.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_RECOVER)
        XCTAssertEqual(policy.recovery_attempts, 1)

        // Silent recovery rebuild preserves expect_signal even though the wedged session was silent.
        eq_silent_tap_prepare_rebuild(&policy, false, true)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertTrue(policy.expect_signal)

        // Attempt 2: 2 more watchdog ticks triggers the second (final) recovery attempt.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_RECOVER)
        XCTAssertEqual(policy.recovery_attempts, 2)

        // After attempt 2 rebuild, still silent: reports exhaustion once and NEVER loops rebuilds
        // and NEVER falsely emits the System Audio Recording permission warning.
        eq_silent_tap_prepare_rebuild(&policy, false, true)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_EXHAUSTED)
        for _ in 0..<10 {
            XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        }
        XCTAssertEqual(policy.recovery_attempts, UInt32(EQ_SILENT_RECOVERY_MAX_ATTEMPTS))
        XCTAssertFalse(policy.permission_warned)
    }

    func testSilentOutgoingSessionWithIdleBrowserNeverLoopsRebuilds() {
        // User paused Spotify; Zen browser keeps an open silent output stream (runOut=1).
        var policy = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&policy)

        // Audio played earlier in the process lifetime.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, true, true), EQ_SILENT_ACTION_NONE)
        XCTAssertTrue(policy.ever_had_signal)

        // Rebuild happens while audio was paused (had_recent_signal = false).
        eq_silent_tap_prepare_rebuild(&policy, false, false)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertFalse(policy.expect_signal)

        // Even with Zen holding runOut=1 for many ticks, never rebuild and never warn permission.
        for _ in 0..<10 {
            XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        }
        XCTAssertEqual(policy.recovery_attempts, 0)
        XCTAssertFalse(policy.permission_warned)
    }

    func testSilentRecoveryAttemptsResetWhenSignalResumesOrDeviceChanges() {
        var policy = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&policy)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, true, true), EQ_SILENT_ACTION_NONE)

        // Trigger 1 silent recovery attempt.
        eq_silent_tap_prepare_rebuild(&policy, true, false)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_RECOVER)
        XCTAssertEqual(policy.recovery_attempts, 1)

        // Non-zero signal resumes -> resets recovery_attempts and expect_signal cleanly.
        eq_silent_tap_prepare_rebuild(&policy, false, true)
        eq_silent_tap_on_session_live(&policy)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, true, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(policy.recovery_attempts, 0)
        XCTAssertFalse(policy.expect_signal)

        // Exhaust attempts, then simulate user device change / start -> resets attempts.
        eq_silent_tap_prepare_rebuild(&policy, true, false)
        _ = eq_silent_tap_evaluate(&policy, false, true)
        _ = eq_silent_tap_evaluate(&policy, false, true)
        XCTAssertEqual(policy.recovery_attempts, 1)
        eq_silent_tap_reset_attempts(&policy)
        XCTAssertEqual(policy.recovery_attempts, 0)
    }

    func testPermissionWarningOnlyEmittedWhenEverHadSignalIsFalse() {
        var policy = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&policy)
        eq_silent_tap_on_start(&policy)

        // Fresh launch, never seen signal: emits permission warning on tick 3 (once).
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_WARN_PERMISSION)
        XCTAssertTrue(policy.permission_warned)
        // Does not spam on subsequent ticks.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)

        // Once signal is seen, permission warning will never fire again in this process lifetime.
        XCTAssertEqual(eq_silent_tap_evaluate(&policy, true, true), EQ_SILENT_ACTION_NONE)
        XCTAssertTrue(policy.ever_had_signal)
        eq_silent_tap_on_start(&policy)
        for _ in 0..<6 {
            XCTAssertEqual(eq_silent_tap_evaluate(&policy, false, true), EQ_SILENT_ACTION_NONE)
        }
        XCTAssertFalse(policy.permission_warned)
    }

    // MARK: - Duplex voice / VPIO call process detection & exclusion hysteresis

    private func desiredVoiceIDs(_ policy: EqVoiceExclusionPolicy) -> [UInt32] {
        var copy = policy
        var buf = [UInt32](repeating: 0, count: Int(EQ_MAX_EXCLUDED_VOICE_PROCESSES))
        let count = eq_voice_exclusion_desired_ids(&copy, &buf, buf.count)
        return Array(buf.prefix(count))
    }

    func testDuplexVoiceCandidateClassifier() {
        // Active VoIP/VPIO call (WhatsApp, FaceTime, Zoom, Teams, Discord, WebRTC browser):
        // running input + output, real mic input device, outputting to target device.
        var call = EqProcessAudioActivity(
            process_object_id: 56_800,
            is_self: false,
            running_input: true,
            running_output: true,
            has_input_device: true,
            outputs_to_target: true,
            target_in_input_scope: true
        )
        XCTAssertTrue(eq_process_is_duplex_voice_candidate(&call))

        // Own process is never classified as an external voice call.
        var own = call
        own.is_self = true
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&own))

        // Another Process Tap client reports running_input=1 & running_output=1,
        // but has NO real hardware input device (inDevs == []). Must NOT match.
        var otherTap = call
        otherTap.has_input_device = false
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&otherTap))

        // Normal playback (Spotify, YouTube, WhatsApp voice note): running_input=0.
        var playbackOnly = call
        playbackOnly.running_input = false
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&playbackOnly))

        // Recording-only app (Voice Memos, OBS without monitoring): running_output=0.
        var captureOnly = call
        captureOnly.running_output = false
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&captureOnly))

        // Duplex call routed to a different output device does not need exclusion on this target.
        var otherDevice = call
        otherDevice.outputs_to_target = false
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&otherDevice))

        // Unknown/zero process object ID is rejected safely.
        var zeroId = call
        zeroId.process_object_id = 0
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&zeroId))
    }

    /// Builds the activity record exactly as `collectDuplexVoiceProcesses` does from the HAL lists.
    private func activity(
        id: UInt32 = 168,
        target: UInt32,
        inputs: [UInt32],
        outputs: [UInt32],
        runningInput: Bool = true,
        runningOutput: Bool = true,
        isSelf: Bool = false
    ) -> EqProcessAudioActivity {
        EqProcessAudioActivity(
            process_object_id: id,
            is_self: isSelf,
            running_input: runningInput,
            running_output: runningOutput,
            has_input_device: !inputs.isEmpty,
            outputs_to_target: outputs.contains(target),
            target_in_input_scope: inputs.contains(target)
        )
    }

    /// Device lists below are the ones observed live on macOS 26.6 (mic = 80, Bluetooth
    /// output-only SA-D40M2 = 128, BlackHole 2ch duplex = 92).
    func testHexDictationIsNotAVoiceCall() {
        // Hex while dictating: mic capture plus a plain output-only AUHAL for its feedback chime.
        var hexDictating = activity(target: 128, inputs: [80], outputs: [128])
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&hexDictating))

        // Hex idle: mic held open, no output.
        var hexIdle = activity(target: 128, inputs: [80], outputs: [], runningOutput: false)
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&hexIdle))

        // Any recorder that monitors through the speaker (DAW, OBS, QuickTime) looks the same.
        var monitor = activity(target: 128, inputs: [80], outputs: [128])
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&monitor))

        // Capture from a virtual device (BlackHole) while playing to the target.
        var virtualMic = activity(target: 128, inputs: [92], outputs: [128])
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&virtualMic))
    }

    func testVoiceProcessingCallIsExcluded() {
        // Real VPIO: the output device is opened as the echo-cancellation reference, so it
        // shows up in the input scope next to the mic.
        var vpio = activity(target: 128, inputs: [80, 128], outputs: [128])
        XCTAssertTrue(eq_process_is_duplex_voice_candidate(&vpio))

        // VPIO on a duplex headset or interface where mic and speaker are one device.
        var vpioCombo = activity(target: 92, inputs: [92], outputs: [92])
        XCTAssertTrue(eq_process_is_duplex_voice_candidate(&vpioCombo))

        // VPIO call routed to another output device does not touch this tap.
        var elsewhere = activity(target: 85, inputs: [80, 128], outputs: [128])
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&elsewhere))

        // ContourEQ itself is never excluded, whatever its device lists say.
        var own = activity(target: 128, inputs: [80, 128], outputs: [128], isSelf: true)
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&own))

        // Another tap client: running input with no input device at all.
        var otherTap = activity(target: 128, inputs: [], outputs: [128])
        XCTAssertFalse(eq_process_is_duplex_voice_candidate(&otherTap))
    }

    private func strategy(live: Bool, rejected: Bool, applied: [UInt32], desired: [UInt32]) -> EqTapExclusionUpdate {
        eq_tap_exclusion_update_strategy(live, rejected, applied, applied.count, desired, desired.count)
    }

    func testTapExclusionUpdateStrategy() {
        // Same set (order and duplicates ignored): nothing to do, no rebuild.
        XCTAssertEqual(strategy(live: true, rejected: false, applied: [], desired: []), EQ_TAP_EXCLUSION_UPDATE_NONE)
        XCTAssertEqual(
            strategy(live: true, rejected: false, applied: [170, 168], desired: [168, 170, 168]),
            EQ_TAP_EXCLUSION_UPDATE_NONE)
        XCTAssertEqual(strategy(live: false, rejected: true, applied: [168], desired: [168]), EQ_TAP_EXCLUSION_UPDATE_NONE)

        // Call starts or ends on a live tap: rewrite the description in place.
        XCTAssertEqual(strategy(live: true, rejected: false, applied: [], desired: [168]), EQ_TAP_EXCLUSION_UPDATE_IN_PLACE)
        XCTAssertEqual(strategy(live: true, rejected: false, applied: [168], desired: []), EQ_TAP_EXCLUSION_UPDATE_IN_PLACE)
        XCTAssertEqual(
            strategy(live: true, rejected: false, applied: [168], desired: [168, 170]), EQ_TAP_EXCLUSION_UPDATE_IN_PLACE)

        // No live tap, or Core Audio already refused an in-place write this session: rebuild.
        XCTAssertEqual(strategy(live: false, rejected: false, applied: [], desired: [168]), EQ_TAP_EXCLUSION_UPDATE_REBUILD)
        XCTAssertEqual(strategy(live: true, rejected: true, applied: [168], desired: []), EQ_TAP_EXCLUSION_UPDATE_REBUILD)

        // Zero ids are ignored, so they never force a change.
        XCTAssertEqual(strategy(live: true, rejected: false, applied: [0], desired: []), EQ_TAP_EXCLUSION_UPDATE_NONE)
    }

    func testVoiceExclusionLifecycleEnterFlickerHoldAndExit() {
        XCTAssertEqual(EQ_VOICE_CALL_ENTER_DEBOUNCE_MS, 150)
        XCTAssertEqual(EQ_VOICE_CALL_EXIT_HOLD_MS, 1500)

        var policy = EqVoiceExclusionPolicy()
        eq_voice_exclusion_reset(&policy)
        var nextCheckMs: Int64 = 0

        // Idle: no change.
        XCTAssertEqual(eq_voice_exclusion_evaluate(&policy, nil, 0, 1_000, &nextCheckMs), EQ_VOICE_EXCLUSION_NO_CHANGE)
        XCTAssertEqual(nextCheckMs, 0)

        // Call starts (WhatsApp = 56800) -> immediate ENTER action.
        var whatsapp: [UInt32] = [56_800]
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &whatsapp, whatsapp.count, 2_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_ENTER
        )
        XCTAssertEqual(desiredVoiceIDs(policy), [56_800])

        // Engine rebuilds tap excluding WhatsApp and marks it applied.
        eq_voice_exclusion_mark_applied(&policy, &whatsapp, whatsapp.count)
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &whatsapp, whatsapp.count, 2_300, &nextCheckMs),
            EQ_VOICE_EXCLUSION_NO_CHANGE
        )

        // VPIO start/stop flicker (60 ms gap, matching live coreaudiod incident logs):
        // stays in WAIT_EXIT_HOLD and resumes cleanly with zero rebuilds.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 3_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, Int64(EQ_VOICE_CALL_EXIT_HOLD_MS))
        XCTAssertEqual(desiredVoiceIDs(policy), [56_800])

        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 3_060, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, Int64(EQ_VOICE_CALL_EXIT_HOLD_MS) - 60)

        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &whatsapp, whatsapp.count, 3_100, &nextCheckMs),
            EQ_VOICE_EXCLUSION_NO_CHANGE
        )
        XCTAssertEqual(nextCheckMs, 0)

        // Call ends cleanly at t=10_000: holds until t=11_500, then emits EXIT.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 10_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, 1_500)

        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 11_499, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, 1)

        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 11_500, &nextCheckMs),
            EQ_VOICE_EXCLUSION_EXIT
        )
        XCTAssertEqual(desiredVoiceIDs(policy), [])

        // Engine rebuilds back to full system tap and marks empty applied.
        eq_voice_exclusion_mark_applied(&policy, nil, 0)
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 11_800, &nextCheckMs),
            EQ_VOICE_EXCLUSION_NO_CHANGE
        )
    }

    func testTransientNonAppliedVoiceBlipDoesNotEnterExitHold() {
        var policy = EqVoiceExclusionPolicy()
        eq_voice_exclusion_reset(&policy)
        var nextCheckMs: Int64 = 0

        // Brief duplex blip observed, enter debounce armed, never applied yet.
        var blip: [UInt32] = [777]
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &blip, blip.count, 1_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_ENTER
        )
        XCTAssertEqual(desiredVoiceIDs(policy), [777])

        // Blip ends before enter debounce fires -> dropped immediately, no rebuild, no exit hold.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 1_080, &nextCheckMs),
            EQ_VOICE_EXCLUSION_NO_CHANGE
        )
        XCTAssertEqual(desiredVoiceIDs(policy), [])
    }

    func testMultipleSimultaneousVoiceCallsAndPreservedExitHold() {
        var policy = EqVoiceExclusionPolicy()
        eq_voice_exclusion_reset(&policy)
        var nextCheckMs: Int64 = 0

        // Call 1 (WhatsApp = 200) active and applied.
        var call1: [UInt32] = [200]
        eq_voice_exclusion_mark_applied(&policy, &call1, call1.count)

        // Call 1 goes inactive at t=5_000 (enters exit-hold), while Call 2 (Zoom = 100) starts at t=5_200.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 5_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        var call2: [UInt32] = [100]
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &call2, call2.count, 5_200, &nextCheckMs),
            EQ_VOICE_EXCLUSION_ENTER
        )
        // Sorted deterministically: [100, 200] (200 still in exit-hold until t=6_500).
        XCTAssertEqual(desiredVoiceIDs(policy), [100, 200])

        // Engine rebuilds applying [100, 200]; mark_applied preserves 200's inactive_since_ms (5_000).
        var both: [UInt32] = [200, 100, 100, 0]
        eq_voice_exclusion_mark_applied(&policy, &both, both.count)

        // At t=6_000, 200 still has 500 ms remaining in hold.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &call2, call2.count, 6_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, 500)

        // At t=6_500, 200 expires -> EXIT rebuilding to [100] only.
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &call2, call2.count, 6_500, &nextCheckMs),
            EQ_VOICE_EXCLUSION_EXIT
        )
        XCTAssertEqual(desiredVoiceIDs(policy), [100])

        // Non-monotonic timestamp while in hold never underflows or prematurely exits.
        eq_voice_exclusion_mark_applied(&policy, &call2, call2.count)
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 7_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, nil, 0, 6_500, &nextCheckMs),
            EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD
        )
        XCTAssertEqual(nextCheckMs, Int64(EQ_VOICE_CALL_EXIT_HOLD_MS))
    }

    func testVoiceExclusionCapsAtMaxExcludedProcesses() {
        var policy = EqVoiceExclusionPolicy()
        eq_voice_exclusion_reset(&policy)
        var many = (1...UInt32(EQ_MAX_EXCLUDED_VOICE_PROCESSES + 8)).map { $0 }
        var nextCheckMs: Int64 = 0

        XCTAssertEqual(
            eq_voice_exclusion_evaluate(&policy, &many, many.count, 1_000, &nextCheckMs),
            EQ_VOICE_EXCLUSION_ENTER
        )
        let desired = desiredVoiceIDs(policy)
        XCTAssertEqual(desired.count, Int(EQ_MAX_EXCLUDED_VOICE_PROCESSES))
        XCTAssertEqual(desired.first, 1)
        XCTAssertEqual(desired.last, UInt32(EQ_MAX_EXCLUDED_VOICE_PROCESSES))
    }

    // MARK: - Mid-session HALS_MultiTap cursor-desync recovery policy

    func testTapDesyncPolicyConstantsMatchSpecification() {
        XCTAssertEqual(EQ_TAP_DESYNC_LOUD_LINEAR, 0.01, accuracy: 1e-6)
        XCTAssertEqual(EQ_TAP_DESYNC_WINDOW_TICKS, 6)
        XCTAssertEqual(EQ_TAP_DESYNC_MIN_TICKS, 3)
        XCTAssertEqual(EQ_TAP_DESYNC_MAX_NONZERO_RATIO, 0.35, accuracy: 1e-9)
        XCTAssertEqual(EQ_TAP_DESYNC_MIN_DROPOUTS, 2)
        XCTAssertEqual(EQ_TAP_DESYNC_MAX_RETRIES, 3)
        XCTAssertEqual(EQ_TAP_DESYNC_HEALTHY_RATIO, 0.50, accuracy: 1e-9)
        XCTAssertEqual(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS, 5)
    }

    func testTapDesyncSparse031PercentPatternTriggersWithin12Seconds() {
        // Reproduces live Spotify/Bluetooth SA-D40M2 desync delta:
        // +8 nonzero out of +2,584 callbacks in 30s (~0.31%, ~172 cb/tick at 2s/tick),
        // with occasional loud blips slamming abruptly to exact 0.0f every 5-8s.
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 50_000
        var nz: UInt64 = 49_900
        var dropouts: UInt64 = 0
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // Blip on tick 1 (2s), silence on ticks 2-3 (4s, 6s), blip on tick 4 (8s) -> RECOVER <= 12s.
        let ticks4: [(UInt64, UInt64, UInt64)] = [
            (172, 1, 1),
            (172, 0, 0),
            (172, 0, 0),
            (172, 1, 1),
        ]
        var triggeredAtTick: Int?
        for (idx, step) in ticks4.enumerated() {
            cb += step.0
            nz += step.1
            dropouts += step.2
            let action = eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true)
            if action == EQ_TAP_DESYNC_ACTION_RECOVER {
                triggeredAtTick = idx + 1
                break
            }
            XCTAssertEqual(action, EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(triggeredAtTick, 4)
        XCTAssertEqual(policy.retries, 1)

        // Worst-case sparse spacing inside 12s window: blip on tick 1 and tick 6 (10s apart) -> RECOVER at tick 6 (12s).
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        let ticks6: [(UInt64, UInt64, UInt64)] = [
            (172, 1, 1),
            (172, 0, 0),
            (172, 0, 0),
            (172, 0, 0),
            (172, 0, 0),
            (172, 1, 1),
        ]
        var sparseTrigger: Int?
        for (idx, step) in ticks6.enumerated() {
            cb += step.0
            nz += step.1
            dropouts += step.2
            let action = eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true)
            if action == EQ_TAP_DESYNC_ACTION_RECOVER {
                sparseTrigger = idx + 1
                break
            }
            XCTAssertEqual(action, EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(sparseTrigger, 6)
    }

    func testTapDesyncDenser257PercentPatternTriggersWithin6Seconds() {
        // Reproduces live Spotify/Bluetooth SA-D40M2 desync delta:
        // +198 nonzero out of +7,709 callbacks in 89s (~2.57%, ~173 cb/tick, ~4-5 nz/tick with abrupt dropouts).
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 100_000
        var nz: UInt64 = 99_000
        var dropouts: UInt64 = 10
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // Tick 1 (2s): below MIN_TICKS (3) -> NONE.
        cb += 173; nz += 4; dropouts += 3
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)

        // Tick 2 (4s): below MIN_TICKS (3) -> NONE.
        cb += 173; nz += 5; dropouts += 4
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)

        // Tick 3 (6s): window_count == 3, ratio = 13/519 (~2.50%) < 35%, dropouts = 10 >= 2 -> RECOVER.
        cb += 173; nz += 4; dropouts += 3
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.retries, 1)
    }

    func testTapDesyncZeroFalsePositivesOnPausedMusicSinglePauseAndNotificationChimes() {
        // 1. Paused Spotify / idle browser (other_process_playing=true, 0% nonzero, 0 dropouts).
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 1_000
        var nz: UInt64 = 1_000
        var dropouts: UInt64 = 0
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<20 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }

        // 2. Normal continuous music (95-100% nonzero, including quiet passages).
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for tick in 0..<30 {
            cb += 172
            nz += (tick % 5 == 0) ? 165 : 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }

        // 3. Single abrupt user pause (1 dropout then silence while app keeps runOut=1).
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        cb += 172; nz += 20; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        for _ in 0..<10 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }

        // 4. Smooth notification chimes (fades smoothly -> 0 abrupt dropouts) or single hard beep (1 dropout).
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for tick in 0..<12 {
            cb += 172
            nz += (tick % 3 == 0) ? 12 : 0
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        // Single hard beep -> 1 dropout -> still NONE.
        cb += 172; nz += 3; dropouts += 1
        for _ in 0..<6 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)
    }

    func testTapDesyncRetryCapEmitsExhaustedOnceAndHealthyPlaybackResetsBudget() {
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 10_000
        var nz: UInt64 = 10_000
        var dropouts: UInt64 = 0

        func runDesyncEpisode() -> EqTapDesyncAction {
            var last = EQ_TAP_DESYNC_ACTION_NONE
            for _ in 0..<Int(EQ_TAP_DESYNC_MIN_TICKS) {
                cb += 172; nz += 4; dropouts += 2
                last = eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true)
            }
            return last
        }

        // 3 bounded recovery attempts; simulate rebuild session-live handoff between each.
        for attempt in 1...Int(EQ_TAP_DESYNC_MAX_RETRIES) {
            eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
            XCTAssertEqual(runDesyncEpisode(), EQ_TAP_DESYNC_ACTION_RECOVER)
            XCTAssertEqual(policy.retries, UInt32(attempt))
            // Stale pre-rebuild callbacks before next session live must not contaminate.
            cb += 50; nz += 1; dropouts += 1
        }

        // 4th episode hits retry cap and emits EXHAUSTED exactly once.
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        XCTAssertEqual(runDesyncEpisode(), EQ_TAP_DESYNC_ACTION_EXHAUSTED)
        XCTAssertTrue(policy.exhausted_reported)

        // Continued desync must NOT spam EXHAUSTED or RECOVER.
        for _ in 0..<12 {
            cb += 172; nz += 4; dropouts += 2
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }

        // 10s (5 ticks) of continuous clean playback resets retry budget and exhaustion latch.
        for tick in 1...Int(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
            if tick < Int(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) {
                XCTAssertEqual(policy.retries, UInt32(EQ_TAP_DESYNC_MAX_RETRIES))
            }
        }
        XCTAssertEqual(policy.retries, 0)
        XCTAssertFalse(policy.exhausted_reported)

        // Fresh mid-session desync transitioning straight out of 100% healthy playback
        // drops the 6-tick rolling nonzero ratio below 35% on tick 4 (8s <= 12s) and recovers.
        var recoveredOnTick: Int?
        for tick in 1...Int(EQ_TAP_DESYNC_WINDOW_TICKS) {
            cb += 172; nz += 4; dropouts += 2
            let action = eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true)
            if action == EQ_TAP_DESYNC_ACTION_RECOVER {
                recoveredOnTick = tick
                break
            }
            XCTAssertEqual(action, EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(recoveredOnTick, 4)
        XCTAssertEqual(policy.retries, 1)
    }

    func testTapDesyncPauseOrStallClearsWindowWithoutResettingRetries() {
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 1_000
        var nz: UInt64 = 500
        var dropouts: UInt64 = 0
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // Two ticks with 1 dropout accumulate in window.
        cb += 172; nz += 1; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.window_count, 2)

        // Playback stops -> clears rolling window so old dropout cannot combine with later activity.
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, false), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.window_count, 0)

        // Single blip after resume is alone in a fresh window -> NONE.
        cb += 172; nz += 1; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.window_count, 1)

        // Stalled callbacks (cb_delta == 0) also clear the rolling window cleanly.
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.window_count, 0)
    }

    // MARK: - Post-Overload Silent-Tap & Chopping Watch Policy

    func testOverloadWatchExactLiveWedgeReproTriggersRecoveryInTwoTicks() {
        // Reproduces live 2026-12-15 19:08:30 incident: MacBook Pro Speakers @ 48 kHz, 64-frame buffer
        // (750 cb/s), Spotify actively playing, single SafetyViolation overload (1/3 ignored by burst),
        // then HALS_MultiTap wedges to 100% digital silence while Spotify still has runningOutput=1.
        var burst = EqOverloadBurst()
        eq_overload_burst_reset(&burst)
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)
        var silent = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&silent)
        eq_silent_tap_on_start(&silent)

        var cb: UInt64 = 75_000
        let nz: UInt64 = 75_000
        var dropouts: UInt64 = 0
        let lastSignalCallback: UInt64 = 74_990 // active 13ms before overload

        eq_overload_watch_on_session_live(&watch, 0, 0, 0)
        XCTAssertTrue(
            eq_tap_has_recent_signal_within_ms(
                cb, nz, lastSignalCallback, 48_000, 64, Int64(EQ_OVERLOAD_RECENT_SIGNAL_MS)
            )
        )

        // Single overload ignored by burst guard (1/3).
        XCTAssertFalse(eq_overload_burst_record(&burst, 10_000))
        XCTAssertEqual(burst.count, 1)

        // Arms post-overload watch window.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        XCTAssertTrue(watch.armed)

        // Tick 1 (~1s post-overload): 750 callbacks, 0 nonzero, 1 initial loud->zero dropout on wedge onset.
        cb += 750
        dropouts += 1
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertTrue(watch.armed)
        XCTAssertEqual(watch.silent_ticks, 1)
        XCTAssertEqual(watch.chop_ticks, 0)

        // Tick 2 (~2s post-overload): second consecutive silent tick -> triggers 500ms settle recovery!
        cb += 750
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
        XCTAssertFalse(watch.armed)
        XCTAssertFalse(watch.last_trigger_was_chop)
        XCTAssertEqual(watch.retries, 1)

        // Verify handoff into EqSilentTapPolicy confirms rebuilt tap resumes signal.
        eq_silent_tap_reset_attempts(&silent)
        eq_silent_tap_prepare_rebuild(&silent, true, false)
        eq_silent_tap_on_session_live(&silent)
        XCTAssertTrue(silent.expect_signal)
        XCTAssertEqual(eq_silent_tap_evaluate(&silent, true, true), EQ_SILENT_ACTION_NONE)
        XCTAssertFalse(silent.expect_signal)
    }

    func testOverloadWatchExact20261215ChoppingIncidentRecoversInOneTickAcrossDutyCycles() {
        // Reproduces live 2026-12-15 20:37:56 incident:
        // ContourEQ (64 fr = 750 cb/s) tapping Spotify (512 fr = 93.75 Hz) hits a single SafetyViolation
        // overload (1/3 ignored by burst), causing 94 abrupt loud->zero dropouts/sec.
        // Must recover on tick 1 (~1s) at BOTH low duty cycle (25% nonzero) and high duty cycles
        // (62.5% and 87.5% nonzero — torn/"fata hua" audio), and NEVER disarm as healthy.
        let dutyCycles: [(name: String, nzPerTick: UInt64)] = [
            ("25% low duty cycle", 188),
            ("62.5% torn audio", 469),
            ("87.5% high duty cycle torn audio", 656),
        ]

        for scenario in dutyCycles {
            var burst = EqOverloadBurst()
            eq_overload_burst_reset(&burst)
            var watch = EqOverloadWatchPolicy()
            eq_overload_watch_reset(&watch)

            var cb: UInt64 = 120_000
            var nz: UInt64 = 119_500
            var dropouts: UInt64 = 2
            eq_overload_watch_on_session_live(&watch, 0, 0, 0)

            // Single overload ignored by burst guard (1/3).
            XCTAssertFalse(eq_overload_burst_record(&burst, 20_000), scenario.name)
            XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true), scenario.name)
            XCTAssertTrue(watch.armed, scenario.name)

            // Tick 1 (1s): 750 callbacks, scenario duty cycle nonzero, 94 abrupt-zero dropouts -> immediate RECOVER!
            cb += 750
            nz += scenario.nzPerTick
            dropouts += 94
            XCTAssertEqual(
                eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true),
                EQ_OVERLOAD_WATCH_ACTION_RECOVER,
                scenario.name
            )
            XCTAssertFalse(watch.armed, scenario.name)
            XCTAssertTrue(watch.last_trigger_was_chop, scenario.name)
            XCTAssertEqual(watch.retries, 1, scenario.name)
            XCTAssertEqual(watch.healthy_ticks, 0, scenario.name)
        }
    }

    func testOverloadWatchModeratePostOverloadChoppingRecoversOnTickTwoAndNeverDisarmsHealthy() {
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)
        var cb: UInt64 = 30_000
        var nz: UInt64 = 29_500
        var dropouts: UInt64 = 0

        // Moderate post-overload chopping: 5 dropouts/s at 75% nonzero -> recovers on tick 2 (2s).
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))

        cb += 750; nz += 562; dropouts += 5
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertTrue(watch.armed)
        XCTAssertEqual(watch.chop_ticks, 1)
        XCTAssertEqual(watch.healthy_ticks, 0)

        cb += 750; nz += 562; dropouts += 5
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
        XCTAssertFalse(watch.armed)
        XCTAssertTrue(watch.last_trigger_was_chop)
        XCTAssertEqual(watch.retries, 1)

        // Sub-chop torn stream (2 dropouts/tick >= HEALTHY_MAX_DROPOUTS(1) at 80% nonzero) must NEVER
        // increment healthy_ticks to disarm early or increment reset_healthy_ticks to reset retries.
        eq_overload_watch_on_session_live(&watch, cb, nz, dropouts)
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        for tick in 1...Int(EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
            cb += 750; nz += 600; dropouts += 2
            XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
            XCTAssertEqual(watch.healthy_ticks, 0)
            if tick < Int(EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
                XCTAssertTrue(watch.armed)
            }
        }
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 1)

        // In disarmed observer, 2 dropouts/tick at 85% nonzero also must NEVER advance reset_healthy_ticks.
        for _ in 0..<(Int(EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS) + 3) {
            cb += 1_500; nz += 1_275; dropouts += 2
            eq_overload_watch_observe_playback(&watch, cb, nz, dropouts, true)
            XCTAssertEqual(watch.reset_healthy_ticks, 0)
            XCTAssertEqual(watch.retries, 1)
        }
    }

    func testOverloadWatchBenignVolumeDownBlipDisarmsAndChimeDoesNotMaskWedge() {
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)
        var cb: UInt64 = 10_000
        var nz: UInt64 = 10_000
        var dropouts: UInt64 = 0

        // 1. Benign Volume-Down overload: music keeps playing (>= 50% nonzero, 0-1 dropouts for 3 ticks)
        //    -> disarms cleanly in 3 ticks with 0 rebuilds.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        for tick in 1...Int(EQ_OVERLOAD_WATCH_HEALTHY_TICKS) {
            cb += 750
            nz += 700 // 93.3% nonzero
            dropouts += (tick == 1) ? 1 : 0 // single abrupt glitch on tick 1 is still <= HEALTHY_MAX_DROPOUTS (1)
            XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
            if tick < Int(EQ_OVERLOAD_WATCH_HEALTHY_TICKS) {
                XCTAssertTrue(watch.armed)
            }
        }
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 0)

        // 2. Brief 0.9s systemsoundserverd notification chime straddling ticks 1-2 while Spotify is wedged
        //    silent (60% then 30%, then 2 silent ticks) must NOT disarm early and still recovers on tick 4.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        cb += 750; nz += 450 // 60% during chime start -> healthy_ticks=1
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertTrue(watch.armed)

        cb += 750; nz += 225 // 30% during chime tail -> resets healthy_ticks=0
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertTrue(watch.armed)

        cb += 750 // 0% -> silent_ticks=1
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertTrue(watch.armed)

        cb += 750 // 0% -> silent_ticks=2 -> RECOVER!
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
        XCTAssertFalse(watch.armed)
        XCTAssertFalse(watch.last_trigger_was_chop)
        XCTAssertEqual(watch.retries, 1)
    }

    func testOverloadWatchDoesNotArmWhenPausedOrSignalStale() {
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)

        // No signal seen at all in session (idle browser tab with runningOutput=1).
        XCTAssertFalse(
            eq_tap_has_recent_signal_within_ms(5_000, 0, 0, 48_000, 64, Int64(EQ_OVERLOAD_RECENT_SIGNAL_MS))
        )
        XCTAssertFalse(eq_overload_watch_on_overload(&watch, 5_000, 0, 0, false))
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, 5_750, 0, 0, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertEqual(watch.retries, 0)

        // Signal ended > 2s before the overload (48 kHz / 64 frames = 750 cb/s -> 2s = 1500 callbacks).
        XCTAssertTrue(
            eq_tap_has_recent_signal_within_ms(5_000, 1_000, 3_500, 48_000, 64, Int64(EQ_OVERLOAD_RECENT_SIGNAL_MS))
        )
        XCTAssertFalse(
            eq_tap_has_recent_signal_within_ms(5_000, 1_000, 3_499, 48_000, 64, Int64(EQ_OVERLOAD_RECENT_SIGNAL_MS))
        )
        XCTAssertFalse(eq_overload_watch_on_overload(&watch, 5_000, 1_000, 0, false))
        XCTAssertFalse(watch.armed)
    }

    func testOverloadWatchPauseStallSecondOverloadAndSparseDesyncInteraction() {
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)
        var cb: UInt64 = 20_000
        var nz: UInt64 = 20_000
        var dropouts: UInt64 = 0

        // 1. User pauses right after overload (other_process_playing=false) -> disarms immediately, 0 rebuilds.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        cb += 750; dropouts += 1
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, false), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 0)

        // 2. Callback stall (cb_delta == 0) does NOT count as silent or trigger false recovery; expires at window.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        for _ in 0..<Int(EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
            XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        }
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 0)

        // 3. Second ignored overload while already armed refreshes elapsed window without losing silent_ticks.
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        cb += 750
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
        XCTAssertEqual(watch.silent_ticks, 1)
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, false))
        XCTAssertEqual(watch.elapsed_ticks, 0)
        XCTAssertEqual(watch.silent_ticks, 1)
        cb += 750
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
        XCTAssertEqual(watch.retries, 1)

        // 4. Ultra-sparse tap-desync blips (nz_delta > 0, < 50%, 1 dropout/tick < CHOP_DROPOUTS)
        //    expire cleanly after window so EqTapDesyncPolicy owns it.
        eq_overload_watch_reset(&watch)
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        for tick in 1...Int(EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
            cb += 750
            nz += 10 // 1.3% sparse blips
            dropouts += (tick % 2 == 0) ? 1 : 0
            XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_NONE)
            if tick < Int(EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
                XCTAssertTrue(watch.armed)
            }
        }
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 0)
    }

    func testOverloadWatchRetryExhaustionAndResetOnHealthyPlaybackOrDeviceChange() {
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)
        var cb: UInt64 = 1_000
        var nz: UInt64 = 1_000
        var dropouts: UInt64 = 0

        func runSilentOverloadEpisode() -> EqOverloadWatchAction {
            XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
            var action = EQ_OVERLOAD_WATCH_ACTION_NONE
            for _ in 0..<Int(EQ_OVERLOAD_WATCH_SILENT_TICKS) {
                cb += 750
                action = eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true)
            }
            return action
        }

        // Bounded retries up to EQ_OVERLOAD_WATCH_MAX_RETRIES (2).
        for attempt in 1...Int(EQ_OVERLOAD_WATCH_MAX_RETRIES) {
            eq_overload_watch_on_session_live(&watch, cb, nz, dropouts)
            XCTAssertEqual(runSilentOverloadEpisode(), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
            XCTAssertEqual(watch.retries, UInt32(attempt))
            cb += 50; nz += 50
        }

        // Next episode hits cap -> EXHAUSTED once and latches exhausted_reported (also verified on chop trigger).
        eq_overload_watch_on_session_live(&watch, cb, nz, dropouts)
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        cb += 750; nz += 500; dropouts += 40
        XCTAssertEqual(eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true), EQ_OVERLOAD_WATCH_ACTION_EXHAUSTED)
        XCTAssertTrue(watch.last_trigger_was_chop)
        XCTAssertTrue(watch.exhausted_reported)

        // While exhausted, further overloads do not arm or spam events.
        XCTAssertFalse(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        XCTAssertFalse(watch.armed)

        // Sustained healthy playback via watchdog observer resets retry budget and exhaustion latch.
        eq_overload_watch_on_session_live(&watch, cb, nz, dropouts)
        for tick in 1...Int(EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS) {
            cb += 1_500; nz += 1_450
            eq_overload_watch_observe_playback(&watch, cb, nz, dropouts, true)
            if tick < Int(EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS) {
                XCTAssertEqual(watch.retries, UInt32(EQ_OVERLOAD_WATCH_MAX_RETRIES))
                XCTAssertTrue(watch.exhausted_reported)
            }
        }
        XCTAssertEqual(watch.retries, 0)
        XCTAssertFalse(watch.exhausted_reported)

        // Can arm and recover again after healthy reset.
        XCTAssertEqual(runSilentOverloadEpisode(), EQ_OVERLOAD_WATCH_ACTION_RECOVER)
        XCTAssertEqual(watch.retries, 1)

        // observe_playback is a no-op while armed (must never disturb 1s watch baseline).
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        let baselineCb = watch.last_callbacks
        eq_overload_watch_observe_playback(&watch, cb + 1_500, nz + 1_500, dropouts, true)
        XCTAssertEqual(watch.last_callbacks, baselineCb)

        // Full reset (device change / stop / wake) clears armed state, retries, and exhaustion.
        eq_overload_watch_reset(&watch)
        XCTAssertFalse(watch.armed)
        XCTAssertEqual(watch.retries, 0)
        XCTAssertFalse(watch.exhausted_reported)
    }

    // MARK: - Duty-Cycle-Independent Chopping in EqTapDesyncPolicy

    func testTapDesyncDutyCycleIndependentChoppingFastAndSustainedAndHealthyGuard() {
        // Verify single-source-of-truth chopping constants in eq_core.h.
        XCTAssertEqual(EQ_OVERLOAD_WATCH_CHOP_FAST_DROPOUTS, 10)
        XCTAssertEqual(EQ_OVERLOAD_WATCH_CHOP_DROPOUTS, 4)
        XCTAssertEqual(EQ_OVERLOAD_WATCH_CHOP_TICKS, 2)
        XCTAssertEqual(EQ_OVERLOAD_WATCH_HEALTHY_MAX_DROPOUTS, 1)
        XCTAssertEqual(EQ_TAP_DESYNC_CHOP_FAST_DROPOUTS, 20)
        XCTAssertEqual(EQ_TAP_DESYNC_CHOP_DROPOUTS_PER_TICK, 8)
        XCTAssertEqual(EQ_TAP_DESYNC_CHOP_TICKS, 2)
        XCTAssertEqual(EQ_TAP_DESYNC_HEALTHY_MAX_DROPOUTS, 1)

        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 50_000
        var nz: UInt64 = 50_000
        var dropouts: UInt64 = 0
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // 1. Severe overload-less chopping at 87.5% nonzero (>= 20 dropouts in 2s tick) -> RECOVER on tick 1 (~2s).
        cb += 1_500; nz += 1_312; dropouts += 20
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.last_trigger, EQ_TAP_DESYNC_TRIGGER_CHOP)
        XCTAssertTrue(eq_tap_desync_should_arm_silent_verify(&policy))
        XCTAssertEqual(policy.retries, 1)
        XCTAssertEqual(policy.healthy_ticks, 0)

        // 2. Moderate overload-less chopping at 62.5% nonzero (10 dropouts per 2s tick) -> RECOVER on tick 2 (~4s).
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        cb += 1_500; nz += 938; dropouts += 10
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.chop_ticks, 1)
        XCTAssertEqual(policy.healthy_ticks, 0)

        cb += 1_500; nz += 938; dropouts += 10
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.last_trigger, EQ_TAP_DESYNC_TRIGGER_CHOP)
        XCTAssertTrue(eq_tap_desync_should_arm_silent_verify(&policy))
        XCTAssertEqual(policy.retries, 2)

        // 3. Chopped ticks with >= 2 dropouts (below chop trigger) at 80% nonzero MUST NOT increment
        //    healthy_ticks or reset the retry counter!
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<(Int(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) + 3) {
            cb += 1_500; nz += 1_200; dropouts += 2
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
            XCTAssertEqual(policy.healthy_ticks, 0)
            XCTAssertEqual(policy.retries, 2)
        }

        // 4. Pause or stall clears chop_ticks cleanly so isolated bursts cannot combine across pauses.
        cb += 1_500; nz += 1_000; dropouts += 10
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.chop_ticks, 1)
        cb += 1_500
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, false), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.chop_ticks, 0)

        // 5. Third recovery uses the final retry; 4th triggers single-shot EXHAUSTED shared across chop & sparse paths.
        cb += 1_500; nz += 1_000; dropouts += 188 // 94 dropouts/s x 2s
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.retries, UInt32(EQ_TAP_DESYNC_MAX_RETRIES))

        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        cb += 1_500; nz += 1_000; dropouts += 25
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_EXHAUSTED)
        XCTAssertTrue(policy.exhausted_reported)

        // Continued chopping does NOT spam EXHAUSTED.
        cb += 1_500; nz += 1_000; dropouts += 25
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)

        // Clean playback (0 or 1 dropout/tick, >= 50% nonzero) for 5 ticks resets retries & exhaustion.
        for tick in 1...Int(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) {
            cb += 1_500; nz += 1_450; dropouts += (tick == 1) ? 1 : 0
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)
        XCTAssertFalse(policy.exhausted_reported)
    }

    func testTapDesyncRecoversFromWriterOverloadAbruptSilentWedge() {
        // Verify single-source-of-truth constants in eq_core.h.
        XCTAssertEqual(EQ_TAP_DESYNC_SILENCE_ARM_HEALTHY_TICKS, 1)
        XCTAssertEqual(EQ_TAP_DESYNC_ABRUPT_SILENCE_TICKS, 2)

        // 1. Exact reproduction of the 00:09:56 Spotify PageFaultsOnIOThread incident:
        //    sustained active Spotify playback on SA-D40M2 (512 fr @ 44.1 kHz, ~172 cb/2s tick)
        //    -> mid-tick peer writer overload causes 1 abrupt loud-to-zero dropout with ZERO
        //       ContourEQ aggregate overload -> 100% digital silence while runOut=1.
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        var cb: UInt64 = 2_997_000
        var nz: UInt64 = 2_996_500
        var dropouts: UInt64 = 11
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // Clean streaming ticks (3 x 2s = 6s).
        for _ in 0..<3 {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertTrue(policy.had_active_playback)

        // Transition tick containing the writer overload at t=00:09:56.305: partial audio + 1 abrupt cut.
        cb += 172; nz += 110; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertTrue(policy.abrupt_silence_armed)
        XCTAssertEqual(policy.abrupt_silence_ticks, 0)

        // Pure-silence tick 1 (~2s silent): wait one more tick to avoid track-gap false positives.
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertEqual(policy.abrupt_silence_ticks, 1)

        // Pure-silence tick 2 (~4s silent): triggers mid-session abrupt-silence recovery.
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.last_trigger, EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE)
        XCTAssertEqual(policy.abrupt_silence_onset_dropouts, 1)
        XCTAssertFalse(eq_tap_desync_should_arm_silent_verify(&policy))
        XCTAssertEqual(policy.retries, 1)

        // After rebuild succeeds and music flows cleanly for 5 healthy ticks, retries reset cleanly.
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<Int(EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)
        XCTAssertTrue(policy.had_active_playback)

        // 2. Tick-boundary variant: abrupt dropout arrives on the first pure-silence tick itself.
        cb += 172; dropouts += 1 // nz_delta == 0, dropout_delta == 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertTrue(policy.abrupt_silence_armed)
        XCTAssertEqual(policy.abrupt_silence_ticks, 1)

        cb += 172 // 2nd pure-silence tick
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.last_trigger, EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE)
        XCTAssertEqual(policy.abrupt_silence_onset_dropouts, 1)
        XCTAssertFalse(eq_tap_desync_should_arm_silent_verify(&policy))
        XCTAssertEqual(policy.retries, 1)
    }

    func testTapDesyncAbruptSilenceAntiLoopAndNegativeScenarios() {
        var cb: UInt64 = 10_000
        var nz: UInt64 = 10_000
        var dropouts: UInt64 = 0

        // 1. Genuine user pause with smooth fade-out (dropout_delta = 0) + runningOutput drops to 0 -> 0 rebuilds.
        var policy = EqTapDesyncPolicy()
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<3 {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        cb += 172; nz += 80 // smooth fade-out
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        for _ in 0..<10 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, false), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)

        // 2. Genuine user pause with smooth fade-out (dropout_delta = 0) + idle browser tab keeps runOut=1 -> 0 rebuilds
        //    (including a later isolated notification beep with 1 dropout!).
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<3 {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        cb += 172; nz += 90 // smooth fade-out, 0 abrupt dropouts
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        for _ in 0..<15 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertFalse(policy.had_active_playback)
        // Isolated hard beep after smooth pause -> must NOT false-trigger.
        cb += 172; nz += 3; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        for _ in 0..<10 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)

        // 3. STRICT ANTI-LOOP INVARIANT: hard-cut pause (dropout_delta = 1) after active music while an idle tab
        //    keeps runOut=1 forever -> at most 1 silent recovery, ZERO retry loop from EITHER EqTapDesyncPolicy
        //    OR EqSilentTapPolicy (even when last signal was < 5s ago!).
        eq_tap_desync_reset(&policy)
        var silent = EqSilentTapPolicy()
        eq_silent_tap_reset_all(&silent)
        eq_silent_tap_on_start(&silent)
        eq_silent_tap_on_session_live(&silent)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)

        // Active music plays first.
        for _ in 0..<2 {
            cb += 172; nz += 172
            XCTAssertEqual(eq_silent_tap_evaluate(&silent, true, true), EQ_SILENT_ACTION_NONE)
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        // Hard-cut pause near end of tick (~4.1s before tick 2 silence fires, inside 5s recent window).
        cb += 172; nz += 165; dropouts += 1
        let lastSignalCallback = cb - 7
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_RECOVER)
        XCTAssertEqual(policy.last_trigger, EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE)

        // Verify raw recent-signal check would have been true (~4.1s < 5s), and that
        // eq_tap_desync_should_arm_silent_verify suppresses arming EqSilentTapPolicy.expect_signal!
        XCTAssertTrue(eq_tap_has_recent_signal(cb, 500, lastSignalCallback, 44_100, 512))
        let shouldVerify = eq_tap_desync_should_arm_silent_verify(&policy)
        XCTAssertFalse(shouldVerify)
        eq_silent_tap_prepare_rebuild(&silent, shouldVerify, false)
        XCTAssertFalse(silent.expect_signal)

        // Simulate rebuilt session coming live while system remains genuinely silent with runOut=1 forever.
        eq_silent_tap_on_session_live(&silent)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<30 {
            cb += 172
            XCTAssertEqual(eq_silent_tap_evaluate(&silent, false, true), EQ_SILENT_ACTION_NONE)
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 1)
        XCTAssertEqual(silent.recovery_attempts, 0)
        XCTAssertFalse(policy.exhausted_reported)
        XCTAssertFalse(silent.exhaustion_reported)

        // 4. Idle browser tab that NEVER had active audio -> 0 rebuilds forever.
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<30 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)

        // 5. Short track gap (1-2s silence between songs even after hard-cut track end) -> 0 rebuilds.
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        for _ in 0..<2 {
            cb += 172; nz += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        cb += 172; nz += 120; dropouts += 1 // track ends abruptly
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172 // 2s silence gap between tracks
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172; nz += 140 // next song starts cleanly -> disarms cleanly
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertFalse(policy.abrupt_silence_armed)
        XCTAssertEqual(policy.abrupt_silence_ticks, 0)
        XCTAssertEqual(policy.retries, 0)

        // 6. Transient single glitch mid-song, followed by clean playback, then smooth pause + idle tab -> 0 rebuilds.
        cb += 172; nz += 171; dropouts += 1 // transient 1-frame glitch
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertTrue(policy.abrupt_silence_armed)
        cb += 172; nz += 172 // clean audio immediately disarms
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertFalse(policy.abrupt_silence_armed)
        cb += 172; nz += 60 // smooth fade-out
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        for _ in 0..<10 {
            cb += 172
            XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        }
        XCTAssertEqual(policy.retries, 0)

        // 7. Hard-cut pause where player drops runningOutput to 0 immediately -> 0 rebuilds.
        eq_tap_desync_reset(&policy)
        eq_tap_desync_on_session_live(&policy, cb, nz, dropouts)
        cb += 172; nz += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172; nz += 100; dropouts += 1
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, true), EQ_TAP_DESYNC_ACTION_NONE)
        cb += 172
        XCTAssertEqual(eq_tap_desync_evaluate(&policy, cb, nz, dropouts, false), EQ_TAP_DESYNC_ACTION_NONE)
        XCTAssertFalse(policy.abrupt_silence_armed)
        XCTAssertFalse(policy.had_active_playback)
        XCTAssertEqual(policy.retries, 0)
    }

    func testActiveOverloadAndSubBufferZeroRunConstants() {
        XCTAssertEqual(EQ_ABRUPT_ZERO_THRESHOLD, 0.01, accuracy: 1e-6)
        XCTAssertEqual(EQ_ABRUPT_ZERO_MIN_RUN_FRAMES, 16)
        XCTAssertEqual(EQ_ABRUPT_ZERO_QUIET_DECAY_FRAMES, 64)
        XCTAssertEqual(EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS, 350)
        XCTAssertEqual(EQ_OVERLOAD_ACTIVE_COOLDOWN_MS, 10_000)
    }

    func testActivePlaybackOverloadPolicyDebounceCoalesceCooldownAndReset() {
        var policy = EqOverloadPolicy()
        eq_overload_policy_reset(&policy)

        var delayMs: Int64 = -1

        // 1. Idle overload (no recent signal) does NOT trigger active-playback single-overload rebuild.
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, false, 1_000, &delayMs),
            EQ_OVERLOAD_ACTION_IGNORE_IDLE
        )
        XCTAssertEqual(delayMs, 0)
        XCTAssertFalse(policy.active_debounce_pending)
        XCTAssertFalse(policy.has_active_recovery)

        // 2. Single active-playback overload schedules a debounced rebuild (350 ms).
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 2_000, &delayMs),
            EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY
        )
        XCTAssertEqual(delayMs, Int64(EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS))
        XCTAssertTrue(policy.active_debounce_pending)
        XCTAssertTrue(policy.has_active_recovery)
        XCTAssertEqual(policy.last_active_recovery_ms, 2_000)

        // 3. Additional overloads during the 350 ms debounce window coalesce into the single rebuild
        //    (even if signal briefly dropped to false right after the first overload).
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 2_050, &delayMs),
            EQ_OVERLOAD_ACTION_COALESCED
        )
        XCTAssertEqual(delayMs, 0)
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, false, 2_250, &delayMs),
            EQ_OVERLOAD_ACTION_COALESCED
        )
        XCTAssertEqual(delayMs, 0)
        XCTAssertTrue(policy.active_debounce_pending)

        // 4. Debounce fires / teardownAudio cancels pending flag while preserving 10s cooldown.
        eq_overload_policy_cancel_pending(&policy)
        XCTAssertFalse(policy.active_debounce_pending)
        XCTAssertTrue(policy.has_active_recovery)
        XCTAssertEqual(policy.last_active_recovery_ms, 2_000)

        // 5. Second active overload inside the 10s cooldown is suppressed into overload_watch (no storm).
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 5_000, &delayMs),
            EQ_OVERLOAD_ACTION_COOLDOWN_WATCH
        )
        XCTAssertEqual(delayMs, 0)
        XCTAssertFalse(policy.active_debounce_pending)

        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 11_999, &delayMs),
            EQ_OVERLOAD_ACTION_COOLDOWN_WATCH
        )
        XCTAssertEqual(delayMs, 0)

        // Non-monotonic timestamp defensively stays in cooldown.
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 1_500, &delayMs),
            EQ_OVERLOAD_ACTION_COOLDOWN_WATCH
        )
        XCTAssertEqual(delayMs, 0)

        // Idle overload inside cooldown still returns IGNORE_IDLE.
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, false, 6_000, &delayMs),
            EQ_OVERLOAD_ACTION_IGNORE_IDLE
        )
        XCTAssertEqual(delayMs, 0)

        // 6. Active overload once 10s cooldown elapses schedules a debounced rebuild again.
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 12_000, &delayMs),
            EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY
        )
        XCTAssertEqual(delayMs, Int64(EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS))
        XCTAssertEqual(policy.last_active_recovery_ms, 12_000)

        // 7. Full reset (device switch / stop / sleep / wake) clears both pending state and cooldown.
        eq_overload_policy_reset(&policy)
        XCTAssertFalse(policy.active_debounce_pending)
        XCTAssertFalse(policy.has_active_recovery)
        XCTAssertEqual(
            eq_overload_policy_evaluate(&policy, true, 12_100, &delayMs),
            EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY
        )
        XCTAssertEqual(delayMs, Int64(EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS))
    }

    func testCooldownOverloadFallsBackToOverloadWatchForSubBufferChopping() {
        // End-to-end check: if a second active overload arrives inside the 10s cooldown window and
        // wedges Bluetooth 512-frame audio into a sub-buffer phase tear (100% nonzero callbacks,
        // +86 sub-buffer zero-run dropouts/sec), EqOverloadPolicy suppresses immediate thrashing
        // into COOLDOWN_WATCH, and EqOverloadWatchPolicy recovers in 1 second.
        var activePolicy = EqOverloadPolicy()
        eq_overload_policy_reset(&activePolicy)
        var watch = EqOverloadWatchPolicy()
        eq_overload_watch_reset(&watch)

        var delayMs: Int64 = 0
        // First active overload triggers debounced recovery at t=1000 ms, then rebuild completes.
        XCTAssertEqual(
            eq_overload_policy_evaluate(&activePolicy, true, 1_000, &delayMs),
            EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY
        )
        eq_overload_policy_cancel_pending(&activePolicy)

        var cb: UInt64 = 10_000
        var nz: UInt64 = 10_000
        var dropouts: UInt64 = 0
        eq_overload_watch_on_session_live(&watch, cb, nz, dropouts)

        // Second active overload arrives 4s later (inside 10s cooldown).
        XCTAssertEqual(
            eq_overload_policy_evaluate(&activePolicy, true, 5_000, &delayMs),
            EQ_OVERLOAD_ACTION_COOLDOWN_WATCH
        )
        XCTAssertTrue(eq_overload_watch_on_overload(&watch, cb, nz, dropouts, true))
        XCTAssertTrue(watch.armed)

        // 1s tick later: 100% nonzero callbacks (512-frame buffers still have 365 loud frames),
        // but DspKernel's sub-buffer zero-run detector reported +86 dropouts!
        cb += 86
        nz += 86
        dropouts += 86
        XCTAssertEqual(
            eq_overload_watch_evaluate(&watch, cb, nz, dropouts, true),
            EQ_OVERLOAD_WATCH_ACTION_RECOVER
        )
        XCTAssertTrue(watch.last_trigger_was_chop)
    }
}
