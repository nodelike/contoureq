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
            outputs_to_target: true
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
}
