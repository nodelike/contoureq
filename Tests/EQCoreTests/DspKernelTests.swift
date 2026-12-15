import XCTest
import Foundation
import EQCoreC

private let bandFrequencies: [Float] = withUnsafeBytes(of: EQ_BAND_FREQUENCIES) { Array($0.bindMemory(to: Float.self)) }
private let bandCount = Int(EQ_NUM_BANDS)
private let sampleRates: [Double] = [44100, 48000, 88200, 96000, 192000]
private let safetyLimit: Float = 0.9885
private let punchCeiling: Float = 0.944061

private func linear(_ db: Double) -> Double { pow(10, db / 20) }
private func decibels(_ value: Double) -> Double { 20 * log10(value) }

private func setGains(_ params: inout EqParams, _ gains: [Float]) {
    withUnsafeMutableBytes(of: &params.gains_db) { raw in
        let buffer = raw.bindMemory(to: Float.self)
        for i in 0..<bandCount { buffer[i] = gains[i] }
    }
}

private func gains(_ params: EqParams) -> [Float] {
    withUnsafeBytes(of: params.gains_db) { Array($0.bindMemory(to: Float.self)) }
}

private func singleBand(_ band: Int, _ gain: Float) -> [Float] {
    var result = [Float](repeating: 0, count: bandCount)
    result[band] = gain
    return result
}

private func uniform(_ gain: Float) -> [Float] { [Float](repeating: gain, count: bandCount) }

/// Parameters with no automatic gain staging, so measurements see the bare filters.
private func bare(_ bandGains: [Float], preamp: Float = 0) -> EqParams {
    var p = eq_params_default_flat()
    setGains(&p, bandGains)
    p.headroom_mode = EQ_HEADROOM_MANUAL
    p.manual_preamp_db = preamp
    p.safety_ceiling_enabled = false
    return p
}

/// High-boost stress curve with overlapping low-frequency bands (+14.9 dB cascade peak around 63 Hz).
private func heavyBassCurve() -> EqParams {
    var p = eq_params_default_flat()
    setGains(&p, [12.7, 13.4, 11.1, 1.8, 3.4, 5.6, 5.6, 4.3, 1.7, 9.4])
    return p
}

private func curve(_ params: EqParams, _ sampleRate: Double, _ freqs: [Float]) -> [Float] {
    var p = params
    var out = [Float](repeating: .nan, count: freqs.count)
    eq_dsp_compute_magnitude_curve(&p, sampleRate, freqs, &out, freqs.count)
    return out
}

private func cascadePeak(_ params: EqParams, _ sampleRate: Double) -> Float {
    eq_dsp_compute_cascade_peak_db(gains(params), params.bandwidth_oct, sampleRate)
}

private func sine(_ freq: Double, _ sampleRate: Double, amplitude: Double, count: Int) -> [Float] {
    (0..<count).map { Float(amplitude * sin(2 * .pi * freq * Double($0) / sampleRate)) }
}

private func noise(count: Int, seed: UInt64) -> [Float] {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(state >> 40) / Float(1 << 23) - 1
    }
}

/// Amplitude of the `freq` component, Hann windowed.
private func amplitude(of signal: ArraySlice<Float>, at freq: Double, _ sampleRate: Double) -> Double {
    var re = 0.0, im = 0.0, weight = 0.0
    let n = signal.count
    for (i, sample) in signal.enumerated() {
        let window = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(n))
        let phase = 2 * .pi * freq * Double(i) / sampleRate
        re += window * Double(sample) * cos(phase)
        im += window * Double(sample) * sin(phase)
        weight += window
    }
    return 2 * (re * re + im * im).squareRoot() / weight
}

private func peak<S: Sequence>(_ signal: S) -> Float where S.Element == Float {
    signal.reduce(0) { max($0, abs($1)) }
}

private func maxStep(_ signal: [Float]) -> Float {
    zip(signal.dropFirst(), signal).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

private func allFinite(_ signal: [Float]) -> Bool { signal.allSatisfy(\.isFinite) }

private final class Dsp: @unchecked Sendable {
    let handle: OpaquePointer

    init(_ sampleRate: Double, _ params: EqParams? = nil) {
        handle = eq_dsp_create(sampleRate)
        if let params { set(params) }
    }

    deinit { eq_dsp_destroy(handle) }

    func set(_ params: EqParams) {
        var p = params
        eq_dsp_set_params(handle, &p)
    }

    var preampDb: Float { eq_dsp_get_effective_preamp_db(handle) }

    func peaks() -> (input: Float, output: Float, clipped: Bool) {
        var input: Float = 0, output: Float = 0, clipped = false
        eq_dsp_get_peaks_and_reset(handle, &input, &output, &clipped)
        return (input, output, clipped)
    }

    func setBandMetering(_ enabled: Bool) {
        eq_dsp_set_band_metering(handle, enabled)
    }

    func bandLevels() -> [Float] {
        var levels = [Float](repeating: .nan, count: bandCount)
        levels.withUnsafeMutableBufferPointer { buffer in
            eq_dsp_get_band_levels(handle, buffer.baseAddress)
        }
        return levels
    }

    /// Runs the same signal through both channels and returns the left output.
    func run(_ input: [Float], block: Int = 256) -> [Float] {
        let result = runStereo(input, input, block: block)
        XCTAssertEqual(result.left, result.right)
        return result.left
    }

    func runStereo(_ left: [Float], _ right: [Float], block: Int = 256) -> (left: [Float], right: [Float]) {
        var outL = [Float](repeating: .nan, count: left.count)
        var outR = outL
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                outL.withUnsafeMutableBufferPointer { ol in
                    outR.withUnsafeMutableBufferPointer { or in
                        var start = 0
                        while start < l.count {
                            let frames = min(block, l.count - start)
                            eq_dsp_process_planar(
                                handle,
                                l.baseAddress! + start, r.baseAddress! + start,
                                ol.baseAddress! + start, or.baseAddress! + start,
                                UInt32(frames))
                            start += frames
                        }
                    }
                }
            }
        }
        return (outL, outR)
    }
}

/// Steady-state gain in dB of a quiet sine through a fresh kernel.
private func measuredGainDb(_ params: EqParams, _ freq: Double, _ sampleRate: Double, level: Double = 0.01) -> Double {
    let settle = Int(sampleRate * 1.5)
    let window = Int(sampleRate * 0.5)
    let out = Dsp(sampleRate, params).run(sine(freq, sampleRate, amplitude: level, count: settle + window))
    return decibels(amplitude(of: out[settle...], at: freq, sampleRate) / level)
}

private func octaveQ(_ bandwidth: Double) -> Double { pow(2, bandwidth).squareRoot() / (pow(2, bandwidth) - 1) }

/// Magnitude of the analog peaking prototype the digital filters are matched to.
private func analogGainDb(
    _ freq: Double,
    center: Double,
    gainDb: Double,
    bandwidth: Double = Double(EQ_DEFAULT_BANDWIDTH_OCT)
) -> Double {
    let x = freq / center
    let a = pow(10, gainDb / 40)
    let q = octaveQ(bandwidth)
    let flat = pow(1 - x * x, 2)
    return 10 * log10((flat + pow(x * a / q, 2)) / (flat + pow(x / (a * q), 2)))
}

/// The common bilinear-transform (RBJ cookbook) peaking filter, for comparison only.
private func cookbookGainDb(_ freq: Double, center: Double, gainDb: Double, _ sampleRate: Double) -> Double {
    let w0 = 2 * .pi * center / sampleRate
    let a = pow(10, gainDb / 40)
    let alpha = sin(w0) * sinh(log(2) / 2 * Double(EQ_DEFAULT_BANDWIDTH_OCT) * w0 / sin(w0))
    let w = 2 * .pi * freq / sampleRate
    func power(_ c0: Double, _ c1: Double, _ c2: Double) -> Double {
        let re = c0 + c1 * cos(w) + c2 * cos(2 * w)
        let im = c1 * sin(w) + c2 * sin(2 * w)
        return re * re + im * im
    }
    return 10 * log10(power(1 + alpha * a, -2 * cos(w0), 1 - alpha * a)
        / power(1 + alpha / a, -2 * cos(w0), 1 - alpha / a))
}

private func logSpace(_ low: Double, _ high: Double, _ count: Int) -> [Float] {
    (0..<count).map { Float(low * pow(high / low, Double($0) / Double(count - 1))) }
}

final class DspKernelTests: XCTestCase {

    // MARK: - Frequency response

    func testFlatCurvePassesSineUnchanged() {
        for sampleRate in sampleRates {
            for freq in [20.0, 64, 1000, 10000, 16000, 20000] {
                let params = eq_params_default_flat()
                XCTAssertEqual(measuredGainDb(params, freq, sampleRate, level: 0.5), 0, accuracy: 0.01, "\(freq) @ \(sampleRate)")
            }
        }
        let input = noise(count: 4096, seed: 1).map { $0 * 0.9 }
        XCTAssertEqual(Dsp(48000, eq_params_default_flat()).run(input), input)
    }

    func testIndividualBandsHitTargetGain() {
        for sampleRate in [44100.0, 48000] {
            for band in [0, 5, 9] {
                let center = Double(bandFrequencies[band])
                for gain: Float in [-24, -12, 6, 12, 24] {
                    let measured = measuredGainDb(bare(singleBand(band, gain)), center, sampleRate)
                    XCTAssertEqual(measured, Double(gain), accuracy: 0.02, "\(center) Hz \(gain) dB @ \(sampleRate)")
                }
            }
        }
    }

    func test16kHzDoesNotCrampNearNyquist() {
        let sampleRate = 44100.0
        let freqs: [Float] = [8000, 11314, 13454, 16000, 17000, 18000, 19000, 20000]
        for gain: Float in [-24, -12, 9.4, 12, 24] {
            let digital = curve(bare(singleBand(9, gain)), sampleRate, freqs)
            var worst = 0.0, cookbookWorst = 0.0
            for (freq, value) in zip(freqs, digital) {
                let target = analogGainDb(Double(freq), center: 16000, gainDb: Double(gain))
                worst = max(worst, abs(Double(value) - target))
                cookbookWorst = max(cookbookWorst, abs(cookbookGainDb(Double(freq), center: 16000, gainDb: Double(gain), sampleRate) - target))
            }
            let center = measuredGainDb(bare(singleBand(9, gain)), 16000, sampleRate)
            print(String(format: "16 kHz @ 44.1 kHz, %+.1f dB: center %+.5f dB (error %.5f); worst vs analog 8-20 kHz %.3f dB (bilinear cookbook %.3f dB)",
                         gain, center, abs(center - Double(gain)), worst, cookbookWorst))
            XCTAssertEqual(center, Double(gain), accuracy: 0.001)
            XCTAssertLessThan(worst, Double(abs(gain)) * 0.1)
            XCTAssertLessThan(worst, cookbookWorst / 2)
        }
    }

    func testProcessedResponseMatchesMagnitudeCurve() {
        var params = heavyBassCurve()
        params.headroom_mode = EQ_HEADROOM_MANUAL
        params.safety_ceiling_enabled = false
        for sampleRate in [44100.0, 96000] {
            let freqs: [Float] = [25, 48, 90, 360, 1400, 3000, 6000, 12000, 18000]
            for (freq, expected) in zip(freqs, curve(params, sampleRate, freqs)) {
                XCTAssertEqual(measuredGainDb(params, Double(freq), sampleRate), Double(expected), accuracy: 0.01, "\(freq) @ \(sampleRate)")
            }
        }
    }

    func testEveryRateAndBandwidthIsExactAtCenterAndStable() {
        for sampleRate in sampleRates {
            for bandwidth: Float in [EQ_MIN_BANDWIDTH_OCT, EQ_DEFAULT_BANDWIDTH_OCT, 1, EQ_MAX_BANDWIDTH_OCT] {
                for band in 0..<bandCount {
                    for gain: Float in [EQ_MIN_GAIN_DB, -0.5, EQ_MAX_GAIN_DB] {
                        var params = bare(singleBand(band, gain))
                        params.bandwidth_oct = bandwidth
                        let at = curve(params, sampleRate, [bandFrequencies[band], 0])
                        XCTAssertEqual(at[0], gain, accuracy: 0.001, "band \(band) bw \(bandwidth) @ \(sampleRate)")
                        XCTAssertEqual(at[1], 0, accuracy: 0.001)

                        let sweep = curve(params, sampleRate, logSpace(10, sampleRate * 0.499, 200))
                        for value in sweep {
                            XCTAssertTrue(value.isFinite && value >= min(gain, 0) - 0.5 && value <= max(gain, 0) + 0.5,
                                          "\(value) dB, band \(band) gain \(gain) bw \(bandwidth) @ \(sampleRate)")
                        }
                    }
                }
            }
        }
    }

    func testImpulseResponseDecaysAtExtremeSettings() {
        for sampleRate in sampleRates {
            for bandwidth: Float in [EQ_MIN_BANDWIDTH_OCT, EQ_MAX_BANDWIDTH_OCT] {
                for gain: Float in [EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB] {
                    var params = bare(uniform(gain))
                    params.bandwidth_oct = bandwidth
                    var impulse = [Float](repeating: 0, count: Int(sampleRate * 4))
                    impulse[0] = 1e-6
                    let out = Dsp(sampleRate, params).run(impulse)
                    XCTAssertTrue(allFinite(out))
                    XCTAssertLessThan(peak(out.suffix(1000)), 1e-9, "\(gain) dB bw \(bandwidth) @ \(sampleRate)")
                }
            }
        }
    }

    func testLowSampleRatesLeaveUnreachableBandsFlat() {
        for sampleRate in [8000.0, 16000, 32000] {
            XCTAssertEqual(curve(bare(singleBand(9, 24)), sampleRate, [1000, 3900])[1], 0, accuracy: 1e-6)
            let out = Dsp(sampleRate, bare(uniform(24))).run(noise(count: 20000, seed: 2).map { $0 * 1e-4 })
            XCTAssertTrue(allFinite(out))
        }
    }

    func testUltraHighSampleRate384kHzExtremeCombosAndStability() {
        let sampleRate = 384000.0
        for bandwidth: Float in [EQ_MIN_BANDWIDTH_OCT, EQ_DEFAULT_BANDWIDTH_OCT, EQ_MAX_BANDWIDTH_OCT] {
            for band in [0, 5, 9] {
                for gain: Float in [EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB] {
                    var params = bare(singleBand(band, gain))
                    params.bandwidth_oct = bandwidth
                    let at = curve(params, sampleRate, [bandFrequencies[band], 0])
                    XCTAssertEqual(at[0], gain, accuracy: 0.005, "band \(band) bw \(bandwidth) @ 384 kHz")
                    XCTAssertEqual(at[1], 0, accuracy: 0.005)
                }
            }
        }

        // Extreme alternating +24 / -24 dB combo at 384 kHz in Clean mode stays finite and <= 0 dBFS.
        var alternating = eq_params_default_flat()
        setGains(&alternating, [24, -24, 24, -24, 24, -24, 24, -24, 24, -24])
        let peakDb = cascadePeak(alternating, sampleRate)
        let densePeak = curve(alternating, sampleRate, logSpace(10, 20000, 10000)).max()!
        XCTAssertEqual(peakDb, densePeak, accuracy: 0.05)
        let dsp = Dsp(sampleRate, alternating)
        XCTAssertEqual(dsp.preampDb, -peakDb, accuracy: 1e-3)
        let out = dsp.run(noise(count: 48000, seed: 11).map { $0 * 0.9 }, block: 256)
        XCTAssertTrue(allFinite(out))
        XCTAssertLessThan(peak(out), safetyLimit)
    }

    func testBandwidthIsClampedAndDefaulted() {
        let freqs: [Float] = [700, 1000, 1500]
        func response(_ bandwidth: Float) -> [Float] {
            var params = bare(singleBand(5, 12))
            params.bandwidth_oct = bandwidth
            return curve(params, 48000, freqs)
        }
        XCTAssertEqual(response(0.001), response(EQ_MIN_BANDWIDTH_OCT))
        XCTAssertEqual(response(100), response(EQ_MAX_BANDWIDTH_OCT))
        XCTAssertEqual(response(0), response(EQ_DEFAULT_BANDWIDTH_OCT))
        XCTAssertEqual(response(.nan), response(EQ_DEFAULT_BANDWIDTH_OCT))
    }

    func testMagnitudeCurveIsPureEqAndFlatWhenBypassed() {
        var params = heavyBassCurve()
        XCTAssertGreaterThan(curve(params, 48000, [64])[0], 14.5, "preamp must not be folded into the curve")
        params.bypass = true
        XCTAssertEqual(curve(params, 48000, bandFrequencies), uniform(0))
    }

    // MARK: - Headroom

    func testCascadePeakIsNeverExceededByDenseScan() {
        var random = noise(count: 4000, seed: 3).makeIterator()
        for trial in 0..<60 {
            var params = bare((0..<bandCount).map { _ in random.next()! * EQ_MAX_GAIN_DB })
            params.bandwidth_oct = [EQ_MIN_BANDWIDTH_OCT, EQ_DEFAULT_BANDWIDTH_OCT, 1.5, EQ_MAX_BANDWIDTH_OCT][trial % 4]
            let sampleRate = sampleRates[trial % sampleRates.count]
            let reported = cascadePeak(params, sampleRate)
            let dense = curve(params, sampleRate, logSpace(10, min(20000, 0.48 * sampleRate), 40000)).max()!
            XCTAssertGreaterThanOrEqual(reported, dense - 0.001, "trial \(trial)")
            XCTAssertLessThanOrEqual(reported, dense + 0.05, "trial \(trial)")
        }
    }

    func testHeavyBassCurvePeakAndAutomaticPreamp() {
        var params = heavyBassCurve()
        for sampleRate in sampleRates {
            let measured = cascadePeak(params, sampleRate)
            let dense = logSpace(40, 100, 20001)
            let values = curve(params, sampleRate, dense)
            let argmax = dense[values.indices.max { values[$0] < values[$1] }!]
            print(String(format: "Heavy-bass cascade peak @ %.1f kHz: %+.4f dB at %.2f Hz", sampleRate / 1000, measured, argmax))
            XCTAssertGreaterThan(measured, 14.5)
            XCTAssertLessThan(measured, 15.5)
            XCTAssertEqual(argmax, 63, accuracy: 4)

            let dsp = Dsp(sampleRate, params)
            XCTAssertEqual(dsp.preampDb, -measured, accuracy: 1e-4)
            params.headroom_mode = EQ_HEADROOM_PUNCH
            dsp.set(params)
            XCTAssertEqual(dsp.preampDb, -(measured - 3), accuracy: 1e-4)
            params.headroom_mode = EQ_HEADROOM_CLEAN
        }
    }

    func testCleanModeNeverAddsPreampGain() {
        var params = eq_params_default_flat()
        setGains(&params, uniform(-12))
        for mode in [EQ_HEADROOM_CLEAN, EQ_HEADROOM_PUNCH] {
            params.headroom_mode = mode
            XCTAssertEqual(Dsp(48000, params).preampDb, 0, accuracy: 0.01)
        }
    }

    func testCleanModeKeepsFullScaleSineBelowZeroDbfs() {
        var params = heavyBassCurve()
        for ceiling in [false, true] {
            params.safety_ceiling_enabled = ceiling
            for sampleRate in [44100.0, 48000] {
                for freq in [32.0, 63, 64, 125, 1000, 16000] {
                    let dsp = Dsp(sampleRate, params)
                    let out = dsp.run(sine(freq, sampleRate, amplitude: linear(-0.2), count: Int(sampleRate)))
                    XCTAssertLessThanOrEqual(peak(out), ceiling ? safetyLimit : 1, "\(freq) @ \(sampleRate)")
                    if !ceiling { XCTAssertFalse(dsp.peaks().clipped) }
                    if freq == 64 {
                        let expected = -0.2 + Double(curve(params, sampleRate, [64])[0] + dsp.preampDb)
                        let steady = decibels(Double(peak(out.suffix(out.count / 4))))
                        if !ceiling {
                            print(String(format: "Heavy-bass clean, -0.2 dBFS 64 Hz @ %.1f kHz: peak %.4f dBFS (whole run), steady %.4f dBFS",
                                         sampleRate / 1000, decibels(Double(peak(out))), steady))
                            XCTAssertEqual(steady, expected, accuracy: 0.01)
                        }
                    }
                }
            }
        }
    }

    func testPunchStaysUnderItsCeiling() {
        var params = eq_params_default_flat()
        setGains(&params, uniform(EQ_MAX_GAIN_DB))
        params.headroom_mode = EQ_HEADROOM_PUNCH
        params.safety_ceiling_enabled = false
        for freq in [32.0, 64, 440, 1000, 5000, 16000] {
            let out = Dsp(48000, params).run(sine(freq, 48000, amplitude: 1, count: 24000))
            XCTAssertLessThanOrEqual(peak(out), punchCeiling, "\(freq)")
        }
        XCTAssertLessThanOrEqual(peak(Dsp(48000, params).run(noise(count: 48000, seed: 4))), punchCeiling)
    }

    func testPunchIsLinearBelowItsKnee() {
        var params = heavyBassCurve()
        params.headroom_mode = EQ_HEADROOM_PUNCH
        let preamp = Double(Dsp(48000, params).preampDb)
        let expected = Double(curve(params, 48000, [1000])[0]) + preamp
        XCTAssertEqual(measuredGainDb(params, 1000, 48000, level: 0.1), expected, accuracy: 0.01)
    }

    func testSafetyCeilingLimitsExtremeManualBoost() {
        var params = bare(uniform(EQ_MAX_GAIN_DB), preamp: EQ_MAX_MANUAL_PREAMP_DB)
        params.safety_ceiling_enabled = true
        for input in [sine(64, 48000, amplitude: 1, count: 24000), noise(count: 48000, seed: 5), uniform(1e30)] {
            let dsp = Dsp(48000, params)
            let out = dsp.run(input)
            XCTAssertTrue(allFinite(out))
            XCTAssertLessThan(peak(out), safetyLimit)
            let meters = dsp.peaks()
            XCTAssertTrue(meters.clipped)
            XCTAssertLessThan(meters.output, -0.099)
            XCTAssertFalse(dsp.peaks().clipped, "reading resets the flag")
        }
    }

    func testSafetyCeilingIsTransparentBelowKneeAndSmoothAbove() {
        var params = eq_params_default_flat()
        let ramp: [Float] = (0...20000).map { 0.9 + 0.2 * Float($0) / 20000 }
        let out = Dsp(48000, params).run(ramp)
        for (x, y) in zip(ramp, out) where x <= 0.944 { XCTAssertEqual(x, y) }
        for (x, y) in zip(ramp, out) { XCTAssertTrue(y <= x && y < safetyLimit) }
        let slopes = zip(out.dropFirst(), out).map { $0 - $1 }
        XCTAssertGreaterThanOrEqual(slopes.min()!, 0, "monotonic")
        XCTAssertLessThan(slopes.max()!, 1.1e-5, "never steeper than the input")
        XCTAssertLessThan(maxStep(slopes), 5e-7, "no corner at the knee")

        params.safety_ceiling_enabled = false
        XCTAssertEqual(Dsp(48000, params).run(ramp), ramp)
    }

    func testManualPreampIsClamped() {
        XCTAssertEqual(Dsp(48000, bare(uniform(0), preamp: 100)).preampDb, EQ_MAX_MANUAL_PREAMP_DB)
        XCTAssertEqual(Dsp(48000, bare(uniform(0), preamp: -100)).preampDb, EQ_MIN_MANUAL_PREAMP_DB)
        XCTAssertEqual(Dsp(48000, bare(uniform(0), preamp: -7)).preampDb, -7)
        XCTAssertEqual(Dsp(48000, bare(uniform(0), preamp: .nan)).preampDb, 0)
        XCTAssertEqual(measuredGainDb(bare(uniform(0), preamp: -7), 1000, 48000), -7, accuracy: 0.001)
    }

    func testOutOfRangeAndNonFiniteGainsAreSanitized() {
        let wild = bare([100, -100, .nan, .infinity, -.infinity, 0, 0, 0, 0, 0])
        let safe = bare([EQ_MAX_GAIN_DB, EQ_MIN_GAIN_DB, 0, 0, 0, 0, 0, 0, 0, 0])
        let freqs = logSpace(10, 20000, 100)
        XCTAssertEqual(curve(wild, 48000, freqs), curve(safe, 48000, freqs))
        XCTAssertEqual(cascadePeak(wild, 48000), cascadePeak(safe, 48000))
    }

    // MARK: - Transitions

    func testGainChangeRampsOverTwentyMilliseconds() {
        let sampleRate = 48000.0
        let dsp = Dsp(sampleRate, bare(uniform(0)))
        let level = [Float](repeating: 0.5, count: 480)
        _ = dsp.run(level)
        dsp.set(bare(uniform(0), preamp: -20))
        let out = dsp.run([Float](repeating: 0.5, count: 1440), block: 37)
        XCTAssertGreaterThan(out[0], 0.498)
        XCTAssertGreaterThan(out[480], 0.06)
        XCTAssertEqual(out[960], 0.05, accuracy: 1e-6)
        XCTAssertGreaterThan(out[719], out[959], "still moving late in the ramp")
        XCTAssertTrue(zip(out.dropFirst(), out).allSatisfy { $0 <= $1 })
        XCTAssertLessThan(maxStep(out), 0.0015)

        // Changes made mid-transition wait for it, then only the newest applies.
        dsp.set(bare(uniform(0), preamp: -6))
        var tail = dsp.run([Float](repeating: 0.5, count: 100))
        dsp.set(bare(uniform(0), preamp: 6))
        dsp.set(bare(uniform(0), preamp: -12))
        tail += dsp.run([Float](repeating: 0.5, count: 2400), block: 37)
        XCTAssertEqual(tail.last!, Float(0.5 * linear(-12)), accuracy: 1e-6)
        XCTAssertLessThan(peak(tail), Float(0.5 * linear(-6)) + 1e-6, "the superseded +6 dB never applied")
        XCTAssertLessThan(maxStep([out.last!] + tail), 0.0015)
    }

    func testFilterRampHasNoZipperSteps() {
        let sampleRate = 48000.0, freq = 1000.0
        let input = sine(freq, sampleRate, amplitude: 0.1, count: 24000)
        let dsp = Dsp(sampleRate, bare(uniform(0)))
        var out = dsp.run(Array(input[..<4800]))
        dsp.set(bare(singleBand(5, 24)))
        out += dsp.run(Array(input[4800...]))
        let finalSlew = Float(0.1 * linear(24) * 2 * .pi * freq / sampleRate)
        XCTAssertLessThan(maxStep(out), finalSlew * 1.01)
        XCTAssertEqual(decibels(amplitude(of: out[14400...], at: freq, sampleRate) / 0.1), 24, accuracy: 0.01)
        // Part way through the 20 ms ramp the gain is between the endpoints.
        let midway = peak(out[(4800 + 432)..<(4800 + 480)])
        XCTAssertGreaterThan(midway, 0.15)
        XCTAssertLessThan(midway, 1.4)
    }

    func testRapidSweepStaysBoundedAndSmooth() {
        let freq = 1000.0
        for sampleRate in sampleRates {
            for mode in [EQ_HEADROOM_MANUAL, EQ_HEADROOM_CLEAN] {
                for bandwidth: Float in [0.1, 0.5, 4] {
                    let level = mode == EQ_HEADROOM_CLEAN ? 0.5 : 0.001
                    let dsp = Dsp(sampleRate)
                    let input = sine(freq, sampleRate, amplitude: level, count: Int(sampleRate * 2))
                    var params = bare(uniform(-24))
                    params.headroom_mode = mode
                    params.bandwidth_oct = bandwidth
                    var out: [Float] = []
                    let block = 64
                    for (step, start) in stride(from: 0, to: input.count, by: block).enumerated() {
                        // Triangle sweep, then hard jumps between the extremes.
                        let phase = step % 96
                        var gain = Float(phase < 48 ? phase : 96 - phase) - 24
                        if start > input.count / 2 { gain = phase % 2 == 0 ? 24 : -24 }
                        setGains(&params, uniform(gain))
                        dsp.set(params)
                        out += dsp.run(Array(input[start..<min(start + block, input.count)]))
                    }
                    let context = "mode \(mode.rawValue) bw \(bandwidth) @ \(sampleRate)"
                    XCTAssertTrue(allFinite(out), context)

                    // Largest steady-state gain any setting in the sweep can reach at 1 kHz,
                    // with room for the filters' own transients after a jump.
                    var loudest = params
                    setGains(&loudest, uniform(24))
                    let maxGain = mode == EQ_HEADROOM_CLEAN ? 1.0 : linear(Double(curve(loudest, sampleRate, [Float(freq)])[0]))
                    let bound = Float(level * max(maxGain, 1) * 1.5)
                    XCTAssertLessThan(peak(out), bound, context)
                    // Very wide bands ring far above 1 kHz after a jump, so the slew
                    // limit applies to the widths where the tone dominates.
                    if bandwidth <= 0.5 {
                        XCTAssertLessThan(maxStep(out), bound * Float(2 * .pi * freq / sampleRate), context)
                    }
                }
            }
        }
    }

    func testProfileSwitchKeepsCleanHeadroomDuringTransition() {
        var flat = eq_params_default_flat()
        flat.safety_ceiling_enabled = false
        var heavy = heavyBassCurve()
        heavy.safety_ceiling_enabled = false
        for freq in [32.0, 64, 125, 1000, 16000] {
            let dsp = Dsp(48000, flat)
            let input = sine(freq, 48000, amplitude: 0.98, count: 48000)
            var out: [Float] = []
            for start in stride(from: 0, to: input.count, by: 4800) {
                dsp.set((start / 4800) % 2 == 0 ? flat : heavy)
                out += dsp.run(Array(input[start..<start + 4800]))
            }
            XCTAssertLessThanOrEqual(peak(out), 1, "\(freq)")
            XCTAssertLessThan(maxStep(out), 1.1 * Float(0.98 * 2 * .pi * freq / 48000), "\(freq)")
        }
    }

    func testBypassCrossfadesWithoutSteps() {
        let sampleRate = 48000.0
        var params = heavyBassCurve()
        let input = sine(250, sampleRate, amplitude: 0.8, count: 48000)
        let reference = Dsp(sampleRate, params).run(input)

        let dsp = Dsp(sampleRate, params)
        // Switch where dry and wet differ most, so an instant change would be the largest step.
        func worstCase(after start: Int) -> Int {
            (start..<start + 192).max { abs(input[$0] - reference[$0]) < abs(input[$1] - reference[$1]) }!
        }
        let on = worstCase(after: 12000), off = worstCase(after: 24000)
        var out = dsp.run(Array(input[..<on]))
        params.bypass = true
        dsp.set(params)
        XCTAssertEqual(dsp.preampDb, 0)
        out += dsp.run(Array(input[on..<off]), block: 61)
        params.bypass = false
        dsp.set(params)
        out += dsp.run(Array(input[off...]), block: 61)

        let fade = 481
        XCTAssertEqual(Array(out[(on + fade)..<off]), Array(input[(on + fade)..<off]), "fully bypassed is bit exact")
        XCTAssertEqual(Array(out[(off + fade)...]), Array(reference[(off + fade)...]), "filters kept running")
        XCTAssertNotEqual(out[on + 100], input[on + 100])
        let dryWetGap = peak(zip(input, reference).map { $0 - $1 })
        let allowed = max(maxStep(input), maxStep(reference)) + dryWetGap / 480
        XCTAssertGreaterThan(abs(input[on] - reference[on]), 4 * allowed, "the test would catch a hard switch")
        XCTAssertLessThanOrEqual(maxStep(out), allowed * 1.01)
    }

    func testBypassIsBitExactAboveSafetyKneeAndCrossfadesCleanly() {
        let sampleRate = 48000.0
        var params = heavyBassCurve()
        params.safety_ceiling_enabled = true
        params.bypass = true

        // Hot master signal peaking at 0 dBFS (well above the -0.5 dBFS / 0.944 safety knee).
        var hot = sine(100, sampleRate, amplitude: 0.99, count: 9600)
        hot[1200] = 1.0
        hot[1201] = -1.0

        let bypassedDsp = Dsp(sampleRate, params)
        let bypassedOut = bypassedDsp.run(hot, block: 64)
        XCTAssertEqual(bypassedOut, hot, "bypass must be bit-exact dry passthrough even above -0.5 dBFS")
        XCTAssertFalse(bypassedDsp.peaks().clipped, "bypass must never report safety ceiling engagement")

        // Toggling bypass off -> on -> off on a full-scale signal must crossfade smoothly with zero snap.
        params.bypass = false
        let toggleDsp = Dsp(sampleRate, params)
        let tone = sine(100, sampleRate, amplitude: 0.99, count: 4800)
        var stitched = toggleDsp.run(tone, block: 64)
        params.bypass = true
        toggleDsp.set(params)
        stitched += toggleDsp.run(tone, block: 64)
        XCTAssertEqual(Array(stitched.suffix(4000)), Array(tone.suffix(4000)), "returns to bit-exact dry after fade")
        params.bypass = false
        toggleDsp.set(params)
        stitched += toggleDsp.run(tone, block: 64)
        XCTAssertLessThan(maxStep(stitched), 0.025, "toggling bypass above safety knee must not step")
    }

    func testHeadroomModeAndCeilingChangesDoNotStep() {
        var params = bare(uniform(0), preamp: 6)
        let input = sine(100, 48000, amplitude: 0.9, count: 4800)
        let dsp = Dsp(48000, params)
        var out = dsp.run(input)
        for (mode, ceiling) in [(EQ_HEADROOM_PUNCH, false), (EQ_HEADROOM_MANUAL, true), (EQ_HEADROOM_MANUAL, false), (EQ_HEADROOM_CLEAN, false)] {
            params.headroom_mode = mode
            params.safety_ceiling_enabled = ceiling
            dsp.set(params)
            out += dsp.run(input)
        }
        // Engaging the ceiling is immediate by design; every other change fades.
        let engage = 2 * input.count
        let faded = [Array(out[..<engage]), Array(out[engage...])]
        for part in faded { XCTAssertLessThan(maxStep(part), 0.03) }
    }

    func testResetAdoptsNewRateFromSilentState() {
        let params = heavyBassCurve()
        let input = noise(count: 9600, seed: 6).map { $0 * 0.5 }
        let reused = Dsp(44100, params)
        _ = reused.run(input)
        eq_dsp_reset(reused.handle, 96000)
        XCTAssertEqual(reused.peaks().output, -120)
        XCTAssertEqual(reused.run(input), Dsp(96000, params).run(input))
    }

    // MARK: - Robustness

    func testNonFiniteInputDoesNotPoisonLaterFrames() {
        let params = heavyBassCurve()
        var dirty = sine(64, 48000, amplitude: 0.5, count: 9600)
        var zeroed = dirty
        for (i, bad) in [(1000, Float.nan), (1001, .infinity), (3000, -.infinity), (5000, .nan)] {
            dirty[i] = bad
            zeroed[i] = 0
        }
        let dsp = Dsp(48000, params)
        let out = dsp.run(dirty)
        XCTAssertTrue(allFinite(out))
        XCTAssertEqual(out, Dsp(48000, params).run(zeroed))
        XCTAssertTrue(dsp.peaks().input.isFinite)

        var bypassed = params
        bypassed.bypass = true
        XCTAssertTrue(allFinite(Dsp(48000, bypassed).run(dirty)))
    }

    func testChannelsLayoutsAndBlockSizesAgree() {
        let params = heavyBassCurve()
        let left = noise(count: 4000, seed: 7)
        let right = noise(count: 4000, seed: 8)
        let planar = Dsp(48000, params).runStereo(left, right, block: 4000)
        XCTAssertEqual(planar.left, Dsp(48000, params).run(left, block: 1))
        XCTAssertEqual(planar.right, Dsp(48000, params).run(right, block: 333))

        var interleaved = zip(left, right).flatMap { [$0, $1] }
        let dsp = Dsp(48000, params)
        interleaved.withUnsafeMutableBufferPointer { buffer in
            eq_dsp_process_interleaved(dsp.handle, buffer.baseAddress, buffer.baseAddress, 4000)
        }
        XCTAssertEqual(interleaved, zip(planar.left, planar.right).flatMap { [$0, $1] })

        var inPlaceL = left, inPlaceR = right
        let again = Dsp(48000, params)
        inPlaceL.withUnsafeMutableBufferPointer { l in
            inPlaceR.withUnsafeMutableBufferPointer { r in
                eq_dsp_process_planar(again.handle, l.baseAddress, r.baseAddress, l.baseAddress, r.baseAddress, 4000)
            }
        }
        XCTAssertEqual(inPlaceL, planar.left)
        XCTAssertEqual(inPlaceR, planar.right)
    }

    func testPeakMetersReportAndReset() {
        let dsp = Dsp(48000, bare(uniform(0), preamp: -6))
        _ = dsp.run(sine(1000, 48000, amplitude: 0.5, count: 4800))
        let first = dsp.peaks()
        XCTAssertEqual(first.input, -6.0206, accuracy: 0.001)
        XCTAssertEqual(first.output, -12.0206, accuracy: 0.001)
        XCTAssertFalse(first.clipped)
        let second = dsp.peaks()
        XCTAssertEqual(second.input, -120)
        XCTAssertEqual(second.output, -120)
    }

    func testBandMetering1kHzSineSelectsBand5() {
        let sampleRate = 48000.0
        let dsp = Dsp(sampleRate, eq_params_default_flat())
        dsp.setBandMetering(true)

        let tone = sine(1000, sampleRate, amplitude: linear(-6.0), count: Int(sampleRate * 0.5))
        _ = dsp.run(tone, block: 128)
        let levels = dsp.bandLevels()

        XCTAssertEqual(levels.count, bandCount)
        XCTAssertTrue(levels.allSatisfy(\.isFinite))
        // Band 5 is 1 kHz; fast-attack/musical-release envelope tracks near -6 dBFS.
        XCTAssertEqual(levels[5], -6.0, accuracy: 1.2)
        // Distant bands (32 Hz, 64 Hz, 125 Hz, 8 kHz, 16 kHz) must be much lower than 1 kHz.
        for distant in [0, 1, 2, 8, 9] {
            XCTAssertLessThan(levels[distant], levels[5] - 15.0, "band \(distant) should reject 1 kHz")
        }
    }

    func testBandMeteringReflectsManualBoostAt64Hz() {
        let sampleRate = 48000.0
        let tone = sine(64, sampleRate, amplitude: linear(-18.0), count: Int(sampleRate * 0.6))

        let flatDsp = Dsp(sampleRate, bare(uniform(0)))
        flatDsp.setBandMetering(true)
        _ = flatDsp.run(tone, block: 128)
        let flatBand1 = flatDsp.bandLevels()[1]

        let boostedDsp = Dsp(sampleRate, bare(singleBand(1, 9.0)))
        boostedDsp.setBandMetering(true)
        _ = boostedDsp.run(tone, block: 128)
        let boostedBand1 = boostedDsp.bandLevels()[1]

        XCTAssertEqual(boostedBand1 - flatBand1, 9.0, accuracy: 1.0)
    }

    func testBandMeteringDisabledReportsSilenceAndTogglingOffClearsState() {
        let sampleRate = 48000.0
        let tone = sine(1000, sampleRate, amplitude: linear(-6.0), count: Int(sampleRate * 0.4))
        let silence = [Float](repeating: 0, count: 512)

        // Disabled by default: reports silence even while processing audio.
        let dsp = Dsp(sampleRate, eq_params_default_flat())
        _ = dsp.run(tone, block: 128)
        for level in dsp.bandLevels() {
            XCTAssertLessThanOrEqual(level, -100.0)
        }

        // Enable, drive active signal, then toggle off -> reports silence immediately and clears state.
        dsp.setBandMetering(true)
        _ = dsp.run(tone, block: 128)
        XCTAssertGreaterThan(dsp.bandLevels()[5], -10.0)

        dsp.setBandMetering(false)
        for level in dsp.bandLevels() {
            XCTAssertLessThanOrEqual(level, -100.0)
        }

        // Re-enabling and running silence must not resurrect old energy from prior state.
        dsp.setBandMetering(true)
        _ = dsp.run(silence, block: 128)
        for level in dsp.bandLevels() {
            XCTAssertLessThanOrEqual(level, -100.0)
        }

        // Reset also clears active analyzer state and published levels.
        _ = dsp.run(tone, block: 128)
        XCTAssertGreaterThan(dsp.bandLevels()[5], -10.0)
        eq_dsp_reset(dsp.handle, 32000)
        for level in dsp.bandLevels() {
            XCTAssertLessThanOrEqual(level, -100.0)
        }
        // At 32 kHz sample rate, 16 kHz (band 9) exceeds 0.48 * sample_rate and must stay silent.
        _ = dsp.run(noise(count: 8000, seed: 42).map { $0 * 0.5 }, block: 128)
        XCTAssertEqual(dsp.bandLevels()[9], -120.0)
    }

    func testParameterUpdatesFromAnotherThreadWhileProcessing() {
        let dsp = Dsp(48000, eq_params_default_flat())
        let finished = DispatchGroup()
        DispatchQueue.global().async(group: finished) {
            for i in 0..<3000 {
                var params = heavyBassCurve()
                setGains(&params, uniform(Float(i % 49) - 24))
                params.bypass = i % 17 == 0
                dsp.set(params)
                if i % 701 == 0 { eq_dsp_reset(dsp.handle, i % 2 == 0 ? 44100 : 48000) }
            }
        }
        let input = noise(count: 128, seed: 9)
        var blocks = 0
        while finished.wait(timeout: .now()) == .timedOut || blocks < 200 {
            let out = dsp.run(input)
            XCTAssertTrue(allFinite(out))
            XCTAssertLessThan(peak(out), 1.0001)
            _ = dsp.peaks()
            blocks += 1
        }
    }

    func testNullPointersAndZeroFramesAreSafe() {
        eq_dsp_destroy(nil)
        eq_dsp_reset(nil, 48000)
        eq_dsp_set_params(nil, nil)
        eq_dsp_process_interleaved(nil, nil, nil, 0)
        eq_dsp_process_planar(nil, nil, nil, nil, nil, 0)
        XCTAssertEqual(eq_dsp_get_effective_preamp_db(nil), 0)
        XCTAssertEqual(eq_dsp_compute_cascade_peak_db(nil, EQ_DEFAULT_BANDWIDTH_OCT, 48000), 0)
        eq_dsp_compute_magnitude_curve(nil, 48000, nil, nil, 0)
        eq_dsp_get_peaks_and_reset(nil, nil, nil, nil)
        eq_dsp_set_band_metering(nil, true)
        eq_dsp_get_band_levels(nil, nil)
        var nullBandLevels = [Float](repeating: 0, count: bandCount)
        nullBandLevels.withUnsafeMutableBufferPointer { eq_dsp_get_band_levels(nil, $0.baseAddress) }
        XCTAssertEqual(nullBandLevels, uniform(-120))

        let dsp = Dsp(48000, eq_params_default_flat())
        eq_dsp_process_interleaved(dsp.handle, nil, nil, 64)
        eq_dsp_process_planar(dsp.handle, nil, nil, nil, nil, 64)
        var input: Float = 0.25
        var output: Float = 0.25
        eq_dsp_process_interleaved(dsp.handle, &input, &output, 0)
        XCTAssertEqual(output, 0.25)
    }

    func testEngineLifecycleAndDeviceEnumeration() {
        // Null handle safety across engine C ABI.
        eq_engine_destroy(nil)
        XCTAssertFalse(eq_engine_start(nil, 64))
        eq_engine_stop(nil)
        eq_engine_set_params(nil, nil)
        eq_engine_set_buffer_frames(nil, 64)
        eq_engine_set_band_metering(nil, true)
        eq_engine_set_device_change_callback(nil, nil, nil)
        eq_engine_set_status_change_callback(nil, nil, nil)
        XCTAssertFalse(eq_engine_get_default_output_device(nil))

        var nullMetrics = EqMetrics()
        eq_engine_get_metrics(nil, &nullMetrics)
        XCTAssertEqual(nullMetrics.status, EQ_STATUS_STOPPED)
        XCTAssertEqual(nullMetrics.input_peak_dbfs, -120)
        XCTAssertEqual(nullMetrics.output_peak_dbfs, -120)
        let nullBands: [Float] = withUnsafeBytes(of: nullMetrics.band_levels_dbfs) {
            Array($0.bindMemory(to: Float.self))
        }
        XCTAssertEqual(nullBands, uniform(-120))

        // Device enumeration works consistently without starting capture.
        let count = eq_engine_list_output_devices(nil, 0)
        var devices = [EqDeviceInfo](repeating: EqDeviceInfo(), count: count + 2)
        let written = devices.withUnsafeMutableBufferPointer {
            eq_engine_list_output_devices($0.baseAddress, $0.count)
        }
        XCTAssertLessThanOrEqual(written, count + 2)
        var defaultDevice = EqDeviceInfo()
        if eq_engine_get_default_output_device(&defaultDevice) {
            XCTAssertGreaterThan(defaultDevice.channels, 0)
        }

        // Stopped engine lifecycle: create -> configure -> read metrics -> stop -> destroy.
        guard let engine = eq_engine_create() else {
            XCTFail("eq_engine_create returned nil")
            return
        }
        var params = heavyBassCurve()
        eq_engine_set_params(engine, &params)
        eq_engine_set_buffer_frames(engine, 128)

        var metrics = EqMetrics()
        eq_engine_get_metrics(engine, &metrics)
        XCTAssertEqual(metrics.status, EQ_STATUS_STOPPED)
        XCTAssertLessThan(metrics.effective_preamp_db, -14.0)
        XCTAssertEqual(metrics.input_peak_dbfs, -120)
        XCTAssertEqual(metrics.output_peak_dbfs, -120)
        XCTAssertFalse(metrics.clipping_prevented)

        eq_engine_stop(engine)
        eq_engine_destroy(engine)
    }

    func testSubBufferZeroRunDetectsBluetooth512FrameTear() {
        // Exact 2026-12-16 03:00:57 IST Bluetooth SA-D40M2 failure signature:
        // 512-frame buffers at 44100 Hz where each buffer has 365 frames of loud music
        // followed by a 147-frame exact-zero phase tear (~86 callbacks/sec, 100% nonzero).
        let sampleRate = 44_100.0
        let frames = 512
        let loudFrames = 365

        guard let dspInterleaved = eq_dsp_create(sampleRate),
              let dspPlanar = eq_dsp_create(sampleRate)
        else {
            XCTFail("eq_dsp_create returned nil")
            return
        }
        defer {
            eq_dsp_destroy(dspInterleaved)
            eq_dsp_destroy(dspPlanar)
        }

        var totalInterleavedDropouts: UInt32 = 0
        var totalPlanarDropouts: UInt32 = 0
        var phase = 0
        let callbacksPerSecond = 86

        for _ in 0..<callbacksPerSecond {
            var inLR = [Float](repeating: 0, count: frames * 2)
            var outLR = [Float](repeating: 0, count: frames * 2)
            var inL = [Float](repeating: 0, count: frames)
            var inR = [Float](repeating: 0, count: frames)
            var outL = [Float](repeating: 0, count: frames)
            var outR = [Float](repeating: 0, count: frames)

            for i in 0..<loudFrames {
                let s = 0.35 * sin(2.0 * Float.pi * 440.0 * Float(phase + i) / Float(sampleRate))
                // Guarantee non-zero stereo frame on at least one channel (phase-offset R).
                let r = 0.35 * cos(2.0 * Float.pi * 440.0 * Float(phase + i) / Float(sampleRate))
                inLR[i * 2] = s
                inLR[i * 2 + 1] = r
                inL[i] = s
                inR[i] = r
            }
            phase += loudFrames

            let interStats = eq_dsp_process_interleaved_stats(dspInterleaved, inLR, &outLR, UInt32(frames))
            let planarStats = eq_dsp_process_planar_stats(dspPlanar, inL, inR, &outL, &outR, UInt32(frames))

            XCTAssertGreaterThan(interStats.input_peak, 0.3)
            XCTAssertEqual(interStats.abrupt_zero_dropouts, 1)
            XCTAssertGreaterThan(planarStats.input_peak, 0.3)
            XCTAssertEqual(planarStats.abrupt_zero_dropouts, 1)

            totalInterleavedDropouts += interStats.abrupt_zero_dropouts
            totalPlanarDropouts += planarStats.abrupt_zero_dropouts
        }

        XCTAssertEqual(totalInterleavedDropouts, UInt32(callbacksPerSecond))
        XCTAssertEqual(totalPlanarDropouts, UInt32(callbacksPerSecond))
    }

    func testSubBufferZeroRunMidBufferHoleAndZeroCrossingSplice() {
        guard let dsp = eq_dsp_create(48_000) else {
            XCTFail("eq_dsp_create returned nil")
            return
        }
        defer { eq_dsp_destroy(dsp) }

        let frames = 512
        var inLR = [Float](repeating: 0, count: frames * 2)
        var outLR = [Float](repeating: 0, count: frames * 2)

        // Two distinct mid-buffer holes (>= 16 frames) separated by loud audio -> 2 dropouts.
        // Plus one short 15-frame zero hole (< 16 frames) -> 0 dropouts.
        for i in 0..<frames {
            let inHole1 = i >= 64 && i < 80      // 16 exact zero frames
            let inShortHole = i >= 160 && i < 175 // 15 exact zero frames (below threshold)
            let inHole2 = i >= 256 && i < 290    // 34 exact zero frames
            let sample: Float = (inHole1 || inShortHole || inHole2) ? 0.0 : 0.25
            inLR[i * 2] = sample
            inLR[i * 2 + 1] = sample
        }
        let midStats = eq_dsp_process_interleaved_stats(dsp, inLR, &outLR, UInt32(frames))
        XCTAssertEqual(midStats.abrupt_zero_dropouts, 2)

        // Hard cut landing right next to a zero-crossing (e.g., 10 quiet frames at 0.002f < 64
        // between loud audio and the exact-zero tear) -> still detected 100% reliably.
        eq_dsp_reset(dsp, 48_000)
        inLR = [Float](repeating: 0, count: frames * 2)
        for i in 0..<100 {
            inLR[i * 2] = 0.25
            inLR[i * 2 + 1] = 0.25
        }
        for i in 100..<110 {
            inLR[i * 2] = 0.002
            inLR[i * 2 + 1] = 0.002
        }
        // Remaining 402 frames are exact 0.0f.
        let spliceStats = eq_dsp_process_interleaved_stats(dsp, inLR, &outLR, UInt32(frames))
        XCTAssertEqual(spliceStats.abrupt_zero_dropouts, 1)
    }

    func testSubBufferZeroRunAcrossBufferBoundariesCountsOnce() {
        guard let dsp = eq_dsp_create(48_000) else {
            XCTFail("eq_dsp_create returned nil")
            return
        }
        defer { eq_dsp_destroy(dsp) }

        let blockFrames = 64
        var outLR = [Float](repeating: 0, count: blockFrames * 2)
        let loudBlock = [Float](repeating: 0.25, count: blockFrames * 2)
        let zeroBlock = [Float](repeating: 0.0, count: blockFrames * 2)

        // Loud block followed by 3x 64-frame zero blocks -> exactly 1 dropout total.
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, loudBlock, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 0)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, zeroBlock, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 1)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, zeroBlock, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 0)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, zeroBlock, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 0)

        // Quiet sub-threshold dither blip during silence does NOT re-arm false dropouts.
        var ditherBlock = [Float](repeating: 0.0, count: blockFrames * 2)
        ditherBlock[0] = 0.002
        ditherBlock[1] = 0.002
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, ditherBlock, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 0)

        // Zero-run split across two buffers: 10 zeros at tail of block A + 6 zeros at head of block B -> 1 dropout on B.
        eq_dsp_reset(dsp, 48_000)
        var blockA = [Float](repeating: 0.25, count: blockFrames * 2)
        for i in (blockFrames - 10)..<blockFrames {
            blockA[i * 2] = 0.0
            blockA[i * 2 + 1] = 0.0
        }
        var blockB = [Float](repeating: 0.25, count: blockFrames * 2)
        for i in 0..<6 {
            blockB[i * 2] = 0.0
            blockB[i * 2 + 1] = 0.0
        }
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, blockA, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 0)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, blockB, &outLR, UInt32(blockFrames)).abrupt_zero_dropouts, 1)
    }

    func testSubBufferZeroRunIgnoresSmoothFadeNormalMusicSilenceAndReset() {
        guard let dsp = eq_dsp_create(48_000) else {
            XCTFail("eq_dsp_create returned nil")
            return
        }
        defer { eq_dsp_destroy(dsp) }

        let frames = 512
        var outLR = [Float](repeating: 0, count: frames * 2)

        // 1. Continuous silence -> 0 dropouts.
        let silence = [Float](repeating: 0.0, count: frames * 2)
        for _ in 0..<5 {
            XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, silence, &outLR, UInt32(frames)).abrupt_zero_dropouts, 0)
        }

        // 2. Normal music / stereo sine wave crossing zero repeatedly -> 0 dropouts.
        var sine = [Float](repeating: 0.0, count: frames * 2)
        for block in 0..<10 {
            for i in 0..<frames {
                let n = block * frames + i
                // Exact 0.0f hits at phase = 0, pi, 2pi (1 sample wide, never >= 16 consecutive).
                let s = 0.5 * sin(2.0 * Float.pi * 1000.0 * Float(n) / 48_000.0)
                sine[i * 2] = s
                sine[i * 2 + 1] = s
            }
            XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, sine, &outLR, UInt32(frames)).abrupt_zero_dropouts, 0)
        }

        // 3. Smooth fade-out spending >= 64 frames below 0.01f before hitting exact 0.0f -> 0 dropouts.
        eq_dsp_reset(dsp, 48_000)
        var fade = [Float](repeating: 0.0, count: frames * 2)
        for i in 0..<128 {
            fade[i * 2] = 0.3
            fade[i * 2 + 1] = 0.3
        }
        // 80 frames decaying smoothly from 0.009f down to 0.0005f (> 64 quiet frames).
        for i in 0..<80 {
            let amp = 0.009 * (1.0 - Float(i) / 85.0)
            fade[(128 + i) * 2] = amp
            fade[(128 + i) * 2 + 1] = amp
        }
        // Remaining 304 frames are exact 0.0f.
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, fade, &outLR, UInt32(frames)).abrupt_zero_dropouts, 0)

        // 4. eq_dsp_reset clears had_loud_sample so post-reset silence does not fire a dropout.
        let loud = [Float](repeating: 0.4, count: frames * 2)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, loud, &outLR, UInt32(frames)).abrupt_zero_dropouts, 0)
        eq_dsp_reset(dsp, 48_000)
        XCTAssertEqual(eq_dsp_process_interleaved_stats(dsp, silence, &outLR, UInt32(frames)).abrupt_zero_dropouts, 0)
    }
}
