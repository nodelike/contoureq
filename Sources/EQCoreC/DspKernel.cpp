#include "DspKernel.hpp"

#include <algorithm>
#include <cmath>
#include <iterator>
#include <new>
#include <numbers>

#if defined(__x86_64__)
#include <xmmintrin.h>
#endif

namespace contoureq {
namespace {

constexpr double kPi = std::numbers::pi;

constexpr double kMinSampleRate = 1000.0;
constexpr double kMaxSampleRate = 3072000.0;

// Bands centered above this fraction of the sample rate are left flat.
constexpr double kUsableBandwidthFraction = 0.48;
constexpr double kPeakScanLowHz = 10.0;
constexpr double kPeakScanHighHz = 20000.0;
constexpr int kPeakScanPoints = 2048;
constexpr int kPeakRefineSteps = 48;

constexpr double kRampSeconds = 0.020;
constexpr double kFadeSeconds = 0.010;
constexpr double kAnalyzerBandwidthOct = 1.0;
constexpr double kAnalyzerAttackSeconds = 0.005;
constexpr double kAnalyzerReleaseSeconds = 0.180;

constexpr double kPunchAllowanceDb = 3.0;
constexpr double kPunchKnee = 0.7943282347242815;     // -2.0 dBFS
constexpr double kPunchCeiling = 0.9440608762859234;  // -0.5 dBFS
constexpr double kSafetyKnee = kPunchCeiling;         // so punch output passes the ceiling untouched
constexpr double kSafetyCeiling = 0.98849;            // just under -0.1 dBFS, also after rounding to float

double usableSampleRate(double sample_rate) noexcept {
    const bool usable = std::isfinite(sample_rate) && sample_rate >= kMinSampleRate && sample_rate <= kMaxSampleRate;
    return usable ? sample_rate : DspKernel::kDefaultSampleRate;
}

float clampedOrDefault(float value, float low, float high, float fallback) noexcept {
    return std::isfinite(value) ? std::clamp(value, low, high) : fallback;
}

float usableBandwidth(float bandwidth_oct) noexcept {
    if (!(bandwidth_oct > 0.0f)) return EQ_DEFAULT_BANDWIDTH_OCT;
    return clampedOrDefault(bandwidth_oct, EQ_MIN_BANDWIDTH_OCT, EQ_MAX_BANDWIDTH_OCT, EQ_DEFAULT_BANDWIDTH_OCT);
}

EqParams sanitized(const EqParams& params) noexcept {
    EqParams result = params;
    for (float& gain : result.gains_db) gain = clampedOrDefault(gain, EQ_MIN_GAIN_DB, EQ_MAX_GAIN_DB, 0.0f);
    result.bandwidth_oct = usableBandwidth(params.bandwidth_oct);
    result.manual_preamp_db = clampedOrDefault(params.manual_preamp_db, EQ_MIN_MANUAL_PREAMP_DB, EQ_MAX_MANUAL_PREAMP_DB, 0.0f);
    if (result.headroom_mode != EQ_HEADROOM_PUNCH && result.headroom_mode != EQ_HEADROOM_MANUAL) {
        result.headroom_mode = EQ_HEADROOM_CLEAN;
    }
    return result;
}

// Peaking filter after M. Vicanek, "Matched Second Order Digital Filters" (2016):
// impulse-invariant poles, and zeros chosen so the magnitude equals the analog
// prototype's at DC and at the center frequency, with zero slope there. Unlike a
// bilinear-transform design it keeps its shape close to Nyquist. The biquad is
// returned in state-variable form, which stays stable while coefficients move.
DspKernel::SvfBand designBand(double center_hz, double gain_db, double bandwidth_oct, double sample_rate) noexcept {
    const double octave_ratio = std::exp2(bandwidth_oct);
    const double q = std::sqrt(octave_ratio) / (octave_ratio - 1.0);

    if (center_hz >= kUsableBandwidthFraction * sample_rate) {
        return {1.0, 1.0 / q, 1.0, 0.0, 0.0};
    }

    // Design the boost; a cut is its exact reciprocal.
    const double gain = std::pow(10.0, std::abs(gain_db) / 20.0);
    const double w0 = 2.0 * kPi * center_hz / sample_rate;
    const double damping = 1.0 / (2.0 * std::sqrt(gain) * q);
    const double radius = std::exp(-damping * w0);

    // dc = 1 + a1 + a2 and ny = 1 - a1 + a2, in forms that do not cancel at low frequencies.
    double dc;
    double ny;
    if (damping < 1.0) {
        const double theta = std::sqrt(1.0 - damping * damping) * w0;
        const double one_minus_radius = std::expm1(-damping * w0);
        const double sin_half = std::sin(theta / 2.0);
        const double cos_half = std::cos(theta / 2.0);
        dc = one_minus_radius * one_minus_radius + 4.0 * radius * sin_half * sin_half;
        ny = one_minus_radius * one_minus_radius + 4.0 * radius * cos_half * cos_half;
    } else {
        const double theta = std::sqrt(damping * damping - 1.0) * w0;
        const double slow = -damping * w0 + theta;
        const double fast = -damping * w0 - theta;
        dc = std::expm1(slow) * std::expm1(fast);
        ny = (1.0 + std::exp(slow)) * (1.0 + std::exp(fast));
    }

    const double g = std::sqrt(dc / ny);
    const double k = -2.0 * std::expm1(-2.0 * damping * w0) / (g * ny);

    DspKernel::SvfBand band{g, k, 1.0, 0.0, 0.0};
    if (gain_db == 0.0) return band;

    const double sin_half_w0 = std::sin(w0 / 2.0);
    const double phi1 = sin_half_w0 * sin_half_w0;
    const double cot_squared = (1.0 - phi1) / phi1;
    const double gain_squared = gain * gain;
    const double a2 = radius * radius;

    // Squared numerator magnitude terms at DC (dc^2), Nyquist (b1) and the cross term (b2).
    const double b1 = gain_squared * ny * ny - dc * dc * (gain_squared - 1.0) * cot_squared * cot_squared;
    const double b2 = dc * dc * (gain_squared - 1.0) / (4.0 * phi1 * phi1) - 4.0 * gain_squared * a2;

    const double nyquist_root = std::sqrt(std::max(b1, 0.0));
    const double w = 0.5 * (dc + nyquist_root);
    const double odd_root = std::sqrt(std::max(w * w + b2, 0.0));

    // Boost numerator c2 s^2 + c1 s + 1; both stay positive so the cut is stable too.
    const double c2 = std::max(nyquist_root / ny, 1.0e-9);
    const double c1 = std::max(2.0 * odd_root / (g * ny), 1.0e-12);

    if (gain_db > 0.0) {
        band.m0 = c2;
        band.m1 = c1 - c2 * k;
        band.m2 = 1.0 - c2;
    } else {
        const double root_c2 = std::sqrt(c2);
        band.g = g / root_c2;
        band.k = c1 / root_c2;
        band.m0 = 1.0 / c2;
        band.m1 = k / root_c2 - band.m0 * band.k;
        band.m2 = 1.0 - band.m0;
    }
    return band;
}

void designBands(
    const float (&gains_db)[EQ_NUM_BANDS],
    float bandwidth_oct,
    double sample_rate,
    DspKernel::SvfBand (&bands)[EQ_NUM_BANDS]
) noexcept {
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        bands[i] = designBand(EQ_BAND_FREQUENCIES[i], gains_db[i], bandwidth_oct, sample_rate);
    }
}

double cascadeGainDb(const DspKernel::SvfBand (&bands)[EQ_NUM_BANDS], double freq_hz, double sample_rate) noexcept {
    const double warped = std::tan(kPi * std::clamp(freq_hz / sample_rate, 0.0, 0.4999999));
    double power = 1.0;
    for (const auto& band : bands) {
        const double x = warped / band.g;
        const double c2 = band.m0;
        const double c1 = band.m1 + band.m0 * band.k;
        const double c0 = band.m0 + band.m2;
        const double num_re = c0 - c2 * x * x;
        const double num_im = c1 * x;
        const double den_re = 1.0 - x * x;
        const double den_im = band.k * x;
        power *= (num_re * num_re + num_im * num_im) / (den_re * den_re + den_im * den_im);
    }
    return 10.0 * std::log10(power);
}

double cascadePeakDb(const DspKernel::SvfBand (&bands)[EQ_NUM_BANDS], double sample_rate) noexcept {
    const double high_hz = std::min(kPeakScanHighHz, kUsableBandwidthFraction * sample_rate);
    const double step = std::pow(high_hz / kPeakScanLowHz, 1.0 / (kPeakScanPoints - 1));

    double peak_db = -HUGE_VAL;
    double peak_hz = kPeakScanLowHz;
    const auto consider = [&](double freq_hz) {
        const double gain_db = cascadeGainDb(bands, freq_hz, sample_rate);
        if (gain_db > peak_db) {
            peak_db = gain_db;
            peak_hz = freq_hz;
        }
    };

    double freq_hz = kPeakScanLowHz;
    for (int i = 0; i < kPeakScanPoints; ++i, freq_hz *= step) consider(std::min(freq_hz, high_hz));
    consider(high_hz);
    for (const float center_hz : EQ_BAND_FREQUENCIES) {
        if (center_hz <= high_hz) consider(center_hz);
    }

    // Ternary search between the neighbours of the best sample.
    double low = std::max(peak_hz / step, kPeakScanLowHz);
    double high = std::min(peak_hz * step, high_hz);
    for (int i = 0; i < kPeakRefineSteps; ++i) {
        const double left = low + (high - low) / 3.0;
        const double right = high - (high - low) / 3.0;
        if (cascadeGainDb(bands, left, sample_rate) < cascadeGainDb(bands, right, sample_rate)) {
            low = left;
        } else {
            high = right;
        }
    }
    consider(0.5 * (low + high));
    return peak_db;
}

double headroomPreampDb(const EqParams& params, double peak_db) noexcept {
    switch (params.headroom_mode) {
        case EQ_HEADROOM_MANUAL: return params.manual_preamp_db;
        case EQ_HEADROOM_PUNCH: return -std::max(0.0, peak_db - kPunchAllowanceDb);
        case EQ_HEADROOM_CLEAN: break;
    }
    return -std::max(0.0, peak_db);
}

// Denormals cost orders of magnitude more CPU in decaying filter tails.
class ScopedFlushToZero {
public:
#if defined(__aarch64__)
    ScopedFlushToZero() noexcept [[clang::nonblocking]] : saved_(__builtin_arm_rsr64("fpcr")) {
        __builtin_arm_wsr64("fpcr", saved_ | (uint64_t{1} << 24));
    }
    ~ScopedFlushToZero() noexcept [[clang::nonblocking]] { __builtin_arm_wsr64("fpcr", saved_); }

private:
    uint64_t saved_;
#elif defined(__x86_64__)
    ScopedFlushToZero() noexcept [[clang::nonblocking]] : saved_(_mm_getcsr()) {
        _mm_setcsr(saved_ | 0x8040u);  // FTZ and DAZ
    }
    ~ScopedFlushToZero() noexcept [[clang::nonblocking]] { _mm_setcsr(saved_); }

private:
    unsigned int saved_;
#endif

public:
    ScopedFlushToZero(const ScopedFlushToZero&) = delete;
    ScopedFlushToZero& operator=(const ScopedFlushToZero&) = delete;
};

// Identity up to the knee, then a tanh curve with matching slope that approaches the ceiling.
double softClip(double x, double knee, double ceiling) noexcept [[clang::nonblocking]] {
    const double magnitude = __builtin_fabs(x);
    if (magnitude <= knee) return x;
    const double range = ceiling - knee;
    return __builtin_copysign(knee + range * __builtin_tanh((magnitude - knee) / range), x);
}

double approach(double value, double target, double step) noexcept [[clang::nonblocking]] {
    return value < target ? __builtin_fmin(value + step, target) : __builtin_fmax(value - step, target);
}

// Linear progress, from 0 to 1, of a ramp stage `length` frames long.
double stageProgress(uint32_t position, uint32_t start, uint32_t length) noexcept [[clang::nonblocking]] {
    if (position <= start) return 0.0;
    return __builtin_fmin(static_cast<double>(position - start) / length, 1.0);
}

double finiteOrSilence(float sample) noexcept [[clang::nonblocking]] {
    return __builtin_isfinite(sample) ? static_cast<double>(sample) : 0.0;
}

void raisePeak(std::atomic<float>& meter, float peak) noexcept [[clang::nonblocking]] {
    float seen = meter.load(std::memory_order_relaxed);
    while (peak > seen && !meter.compare_exchange_weak(seen, peak, std::memory_order_relaxed)) {}
}

float toDbfs(float peak) noexcept {
    return peak > 0.0f ? std::max(DspKernel::kMeterFloorDbfs, 20.0f * std::log10(peak)) : DspKernel::kMeterFloorDbfs;
}

float bandLevelToDbfs(float level) noexcept {
    if (!std::isfinite(level) || level <= 0.0f) return DspKernel::kMeterFloorDbfs;
    return std::clamp(20.0f * std::log10(level), DspKernel::kMeterFloorDbfs, DspKernel::kBandMeterCeilingDbfs);
}

} // namespace

DspKernel::AnalyzerConfig DspKernel::designAnalyzer(double sample_rate) noexcept {
    AnalyzerConfig config{};
    const double octave_ratio = std::exp2(kAnalyzerBandwidthOct);
    const double q = std::sqrt(octave_ratio) / (octave_ratio - 1.0);
    const double k = 1.0 / q;

    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        const double center_hz = EQ_BAND_FREQUENCIES[i];
        if (center_hz >= kUsableBandwidthFraction * sample_rate) {
            config.bands[i] = {0.0, 0.0, 0.0, 0.0, false};
            continue;
        }
        const double g = std::tan(kPi * center_hz / sample_rate);
        const double a1 = 1.0 / (1.0 + g * (g + k));
        const double a2 = g * a1;
        const double a3 = g * a2;
        config.bands[i] = {a1, a2, a3, k, true};
    }

    config.attack_coeff = -std::expm1(-1.0 / (kAnalyzerAttackSeconds * sample_rate));
    config.release_coeff = -std::expm1(-1.0 / (kAnalyzerReleaseSeconds * sample_rate));
    return config;
}

DspKernel::DspKernel(double sample_rate)
    : params_(eq_params_default_flat()), sample_rate_(usableSampleRate(sample_rate)) {
    publishTargets();
}

void DspKernel::reset(double sample_rate) {
    const std::lock_guard lock(control_mutex_);
    sample_rate_ = usableSampleRate(sample_rate);
    ++reset_epoch_;
    input_peak_.store(0.0f, std::memory_order_relaxed);
    output_peak_.store(0.0f, std::memory_order_relaxed);
    ceiling_engaged_.store(false, std::memory_order_relaxed);
    analyzer_reset_epoch_.fetch_add(1, std::memory_order_release);
    for (auto& level : band_levels_) {
        level.store(0.0f, std::memory_order_relaxed);
    }
    publishTargets();
}

void DspKernel::setParams(const EqParams& params) {
    const std::lock_guard lock(control_mutex_);
    params_ = sanitized(params);
    publishTargets();
}

void DspKernel::setBandMetering(bool enabled) noexcept {
    const bool previous = band_metering_enabled_.exchange(enabled, std::memory_order_acq_rel);
    if (previous == enabled) return;
    analyzer_reset_epoch_.fetch_add(1, std::memory_order_release);
    for (auto& level : band_levels_) {
        level.store(0.0f, std::memory_order_relaxed);
    }
}

void DspKernel::publishTargets() {
    Targets& next = slots_[writer_slot_];
    designBands(params_.gains_db, params_.bandwidth_oct, sample_rate_, next.voicing.bands);
    next.analyzer = designAnalyzer(sample_rate_);

    const double preamp_db = headroomPreampDb(params_, cascadePeakDb(next.voicing.bands, sample_rate_));
    next.voicing.preamp = std::pow(10.0, preamp_db / 20.0);
    next.wet = params_.bypass ? 0.0 : 1.0;
    next.punch = params_.headroom_mode == EQ_HEADROOM_PUNCH ? 1.0 : 0.0;
    next.ceiling = params_.safety_ceiling_enabled ? 1.0 : 0.0;
    next.fade_step = 1.0 / (kFadeSeconds * sample_rate_);
    next.ramp_frames = static_cast<uint32_t>(std::lround(kRampSeconds * sample_rate_));
    next.reset_epoch = reset_epoch_;

    effective_preamp_db_.store(
        params_.bypass ? 0.0f : static_cast<float>(preamp_db),
        std::memory_order_relaxed
    );
    writer_slot_ = shared_slot_.exchange(writer_slot_ | kFreshSlot, std::memory_order_acq_rel) & kSlotMask;
    published_reset_epoch_.store(reset_epoch_, std::memory_order_release);
}

void DspKernel::adoptPublishedTargets() noexcept [[clang::nonblocking]] {
    // A transition in progress finishes first, unless a reset is waiting.
    const bool ramping = ramp_position_ < ramp_length_;
    if (ramping && published_reset_epoch_.load(std::memory_order_acquire) == target_.reset_epoch) return;
    if ((shared_slot_.load(std::memory_order_relaxed) & kFreshSlot) == 0) return;
    reader_slot_ = shared_slot_.exchange(reader_slot_, std::memory_order_acq_rel) & kSlotMask;
    const Targets& next = slots_[reader_slot_];

    // The first targets after construction or reset apply at once; later ones glide.
    const bool restart = next.reset_epoch != target_.reset_epoch;
    target_ = next;

    if (restart) {
        live_ = target_.voicing;
        ramp_position_ = 0;
        ramp_length_ = 0;
        wet_mix_ = target_.wet;
        punch_mix_ = target_.punch;
        ceiling_mix_ = target_.ceiling;
        clearFilterState();
        clearAnalyzerState();
        clearAbruptZeroState();
        seen_analyzer_epoch_ = analyzer_reset_epoch_.load(std::memory_order_acquire);
        solveBands();
    } else {
        startRamp();
    }
    // Protection engages immediately; only its removal fades.
    if (target_.ceiling > ceiling_mix_) ceiling_mix_ = target_.ceiling;
}

void DspKernel::startRamp() noexcept [[clang::nonblocking]] {
    bool filters_change = false;
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        filters_change = filters_change || !(target_.voicing.bands[i] == live_.bands[i]);
    }
    const bool preamp_changes = target_.voicing.preamp != live_.preamp;
    const bool preamp_falls = target_.voicing.preamp < live_.preamp;
    if (!filters_change && !preamp_changes) return;

    ramp_start_ = live_;
    ramp_position_ = 0;
    ramp_length_ = filters_change && preamp_changes ? 2 * target_.ramp_frames : target_.ramp_frames;
    preamp_stage_start_ = filters_change && !preamp_falls ? target_.ramp_frames : 0;
    filter_stage_start_ = preamp_falls ? target_.ramp_frames : 0;
}

void DspKernel::advanceRamp() noexcept [[clang::nonblocking]] {
    if (++ramp_position_ == ramp_length_) {
        live_ = target_.voicing;
    } else {
        const double t = stageProgress(ramp_position_, filter_stage_start_, target_.ramp_frames);
        for (int i = 0; i < EQ_NUM_BANDS; ++i) {
            const SvfBand& from = ramp_start_.bands[i];
            const SvfBand& to = target_.voicing.bands[i];
            SvfBand& band = live_.bands[i];
            band.g = from.g + t * (to.g - from.g);
            band.k = from.k + t * (to.k - from.k);
            band.m0 = from.m0 + t * (to.m0 - from.m0);
            band.m1 = from.m1 + t * (to.m1 - from.m1);
            band.m2 = from.m2 + t * (to.m2 - from.m2);
        }
        const double p = stageProgress(ramp_position_, preamp_stage_start_, target_.ramp_frames);
        live_.preamp = ramp_start_.preamp + p * (target_.voicing.preamp - ramp_start_.preamp);
    }
    solveBands();
}

void DspKernel::solveBands() noexcept [[clang::nonblocking]] {
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        const SvfBand& band = live_.bands[i];
        SolvedBand& solved = solved_[i];
        solved.a1 = 1.0 / (1.0 + band.g * (band.g + band.k));
        solved.a2 = band.g * solved.a1;
        solved.a3 = band.g * solved.a2;
    }
}

void DspKernel::clearFilterState() noexcept [[clang::nonblocking]] {
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        for (int channel = 0; channel < kChannels; ++channel) {
            ic1_[i][channel] = 0.0;
            ic2_[i][channel] = 0.0;
        }
    }
}

void DspKernel::clearAnalyzerState() noexcept [[clang::nonblocking]] {
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        analyzer_ic1_[i][0] = 0.0;
        analyzer_ic1_[i][1] = 0.0;
        analyzer_ic2_[i][0] = 0.0;
        analyzer_ic2_[i][1] = 0.0;
        analyzer_env_[i] = 0.0;
    }
}

void DspKernel::analyzeBlock(
    const float* out_l,
    const float* out_r,
    size_t stride,
    uint32_t frames
) noexcept [[clang::nonblocking]] {
    const double attack = target_.analyzer.attack_coeff;
    const double release = target_.analyzer.release_coeff;

    for (int b = 0; b < EQ_NUM_BANDS; ++b) {
        const AnalyzerBand& band = target_.analyzer.bands[b];
        if (!band.active) {
            analyzer_env_[b] = 0.0;
            band_levels_[b].store(0.0f, std::memory_order_relaxed);
            continue;
        }

        const double a1 = band.a1;
        const double a2 = band.a2;
        const double a3 = band.a3;
        const double k = band.k;

        double ic1_l = analyzer_ic1_[b][0];
        double ic2_l = analyzer_ic2_[b][0];
        double ic1_r = analyzer_ic1_[b][1];
        double ic2_r = analyzer_ic2_[b][1];
        double env = analyzer_env_[b];

        for (uint32_t frame = 0; frame < frames; ++frame) {
            const size_t idx = frame * stride;
            const double xl = finiteOrSilence(out_l[idx]);
            const double xr = finiteOrSilence(out_r[idx]);

            const double v3_l = xl - ic2_l;
            const double v1_l = a1 * ic1_l + a2 * v3_l;
            const double v2_l = ic2_l + a2 * ic1_l + a3 * v3_l;
            ic1_l = 2.0 * v1_l - ic1_l;
            ic2_l = 2.0 * v2_l - ic2_l;

            const double v3_r = xr - ic2_r;
            const double v1_r = a1 * ic1_r + a2 * v3_r;
            const double v2_r = ic2_r + a2 * ic1_r + a3 * v3_r;
            ic1_r = 2.0 * v1_r - ic1_r;
            ic2_r = 2.0 * v2_r - ic2_r;

            const double bp_l = __builtin_fabs(k * v1_l);
            const double bp_r = __builtin_fabs(k * v1_r);
            const double peak = bp_l > bp_r ? bp_l : bp_r;
            const double coeff = peak > env ? attack : release;
            env += coeff * (peak - env);
        }

        if (!__builtin_isfinite(ic1_l) || !__builtin_isfinite(ic2_l) ||
            !__builtin_isfinite(ic1_r) || !__builtin_isfinite(ic2_r) ||
            !__builtin_isfinite(env)) {
            ic1_l = 0.0;
            ic2_l = 0.0;
            ic1_r = 0.0;
            ic2_r = 0.0;
            env = 0.0;
        }

        analyzer_ic1_[b][0] = ic1_l;
        analyzer_ic2_[b][0] = ic2_l;
        analyzer_ic1_[b][1] = ic1_r;
        analyzer_ic2_[b][1] = ic2_r;
        analyzer_env_[b] = env;
        band_levels_[b].store(static_cast<float>(env), std::memory_order_relaxed);
    }
}

void DspKernel::filterFrame(const double (&in)[kChannels], double (&out)[kChannels]) noexcept [[clang::nonblocking]] {
    for (int channel = 0; channel < kChannels; ++channel) {
        double sample = in[channel];
        for (int i = 0; i < EQ_NUM_BANDS; ++i) {
            const SvfBand& band = live_.bands[i];
            const SolvedBand& solved = solved_[i];
            double& ic1 = ic1_[i][channel];
            double& ic2 = ic2_[i][channel];
            const double v3 = sample - ic2;
            const double v1 = solved.a1 * ic1 + solved.a2 * v3;
            const double v2 = ic2 + solved.a2 * ic1 + solved.a3 * v3;
            ic1 = 2.0 * v1 - ic1;
            ic2 = 2.0 * v2 - ic2;
            sample = band.m0 * sample + band.m1 * v1 + band.m2 * v2;
        }
        out[channel] = sample;
    }
}

void DspKernel::clearAbruptZeroState() noexcept [[clang::nonblocking]] {
    had_loud_sample_ = false;
    quiet_frames_ = 0;
    zero_run_frames_ = 0;
    zero_run_counted_ = false;
}

EqDspBlockStats DspKernel::render(
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    size_t stride,
    uint32_t frames
) noexcept [[clang::nonblocking]] {
    const ScopedFlushToZero flush_to_zero;
    adoptPublishedTargets();

    float input_peak = 0.0f;
    float output_peak = 0.0f;
    uint32_t abrupt_zero_dropouts = 0;
    bool ceiling_engaged = false;

    for (uint32_t frame = 0; frame < frames; ++frame) {
        const size_t index = frame * stride;
        const double dry[kChannels] = {finiteOrSilence(in_l[index]), finiteOrSilence(in_r[index])};
        const float frame_peak = __builtin_fmaxf(
            __builtin_fabsf(static_cast<float>(dry[0])),
            __builtin_fabsf(static_cast<float>(dry[1]))
        );
        input_peak = __builtin_fmaxf(input_peak, frame_peak);

        if (frame_peak == 0.0f) {
            if (had_loud_sample_ && !zero_run_counted_) {
                if (++zero_run_frames_ >= EQ_ABRUPT_ZERO_MIN_RUN_FRAMES) {
                    ++abrupt_zero_dropouts;
                    zero_run_counted_ = true;
                    had_loud_sample_ = false;
                }
            }
        } else {
            zero_run_frames_ = 0;
            zero_run_counted_ = false;
            if (frame_peak >= EQ_ABRUPT_ZERO_THRESHOLD) {
                had_loud_sample_ = true;
                quiet_frames_ = 0;
            } else if (had_loud_sample_) {
                if (++quiet_frames_ >= EQ_ABRUPT_ZERO_QUIET_DECAY_FRAMES) {
                    had_loud_sample_ = false;
                }
            }
        }

        if (ramp_position_ < ramp_length_) advanceRamp();
        wet_mix_ = approach(wet_mix_, target_.wet, target_.fade_step);
        punch_mix_ = approach(punch_mix_, target_.punch, target_.fade_step);
        ceiling_mix_ = approach(ceiling_mix_, target_.ceiling, target_.fade_step);

        double wet[kChannels];
        filterFrame(dry, wet);
        const bool blew_up = !__builtin_isfinite(wet[0]) || !__builtin_isfinite(wet[1]);
        if (blew_up) clearFilterState();

        float result[kChannels];
        for (int channel = 0; channel < kChannels; ++channel) {
            double processed = blew_up ? dry[channel] : wet[channel] * live_.preamp;
            if (punch_mix_ > 0.0) {
                processed += punch_mix_ * (softClip(processed, kPunchKnee, kPunchCeiling) - processed);
            }
            // Ceiling protects the processed path only, so bypass stays bit-exact dry passthrough
            // even on hot masters (> -0.5 dBFS) while still crossfading cleanly on toggle.
            if (ceiling_mix_ > 0.0 && __builtin_fabs(processed) > kSafetyKnee) {
                processed += ceiling_mix_ * (softClip(processed, kSafetyKnee, kSafetyCeiling) - processed);
                if (wet_mix_ > 0.0) ceiling_engaged = true;
            }
            const double sample = wet_mix_ == 0.0
                ? dry[channel]
                : (wet_mix_ == 1.0 ? processed : dry[channel] + wet_mix_ * (processed - dry[channel]));
            result[channel] = static_cast<float>(sample);
            output_peak = __builtin_fmaxf(output_peak, __builtin_fabsf(result[channel]));
        }
        out_l[index] = result[0];
        out_r[index] = result[1];
    }

    raisePeak(input_peak_, input_peak);
    raisePeak(output_peak_, output_peak);
    if (ceiling_engaged) ceiling_engaged_.store(true, std::memory_order_relaxed);

    const uint64_t analyzer_epoch = analyzer_reset_epoch_.load(std::memory_order_acquire);
    if (analyzer_epoch != seen_analyzer_epoch_) {
        clearAnalyzerState();
        seen_analyzer_epoch_ = analyzer_epoch;
    }
    if (band_metering_enabled_.load(std::memory_order_relaxed)) {
        analyzeBlock(out_l, out_r, stride, frames);
    }
    return {input_peak, abrupt_zero_dropouts};
}

EqDspBlockStats DspKernel::processInterleaved(const float* in_lr, float* out_lr, uint32_t frames) noexcept [[clang::nonblocking]] {
    if (!in_lr || !out_lr) return {};
    return render(in_lr, in_lr + 1, out_lr, out_lr + 1, kChannels, frames);
}

EqDspBlockStats DspKernel::processPlanar(
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    uint32_t frames
) noexcept [[clang::nonblocking]] {
    if (!in_l || !in_r || !out_l || !out_r) return {};
    return render(in_l, in_r, out_l, out_r, 1, frames);
}

float DspKernel::effectivePreampDb() const noexcept {
    return effective_preamp_db_.load(std::memory_order_relaxed);
}

void DspKernel::getPeaksAndReset(float* out_in_peak_dbfs, float* out_out_peak_dbfs, bool* out_clipped) noexcept {
    const float input_peak = input_peak_.exchange(0.0f, std::memory_order_relaxed);
    const float output_peak = output_peak_.exchange(0.0f, std::memory_order_relaxed);
    const bool clipped = ceiling_engaged_.exchange(false, std::memory_order_relaxed);
    if (out_in_peak_dbfs) *out_in_peak_dbfs = toDbfs(input_peak);
    if (out_out_peak_dbfs) *out_out_peak_dbfs = toDbfs(output_peak);
    if (out_clipped) *out_clipped = clipped;
}

void DspKernel::getBandLevels(float out_levels_dbfs[EQ_NUM_BANDS]) const noexcept {
    if (!out_levels_dbfs) return;
    if (!band_metering_enabled_.load(std::memory_order_acquire)) {
        std::fill_n(out_levels_dbfs, EQ_NUM_BANDS, kMeterFloorDbfs);
        return;
    }
    for (int i = 0; i < EQ_NUM_BANDS; ++i) {
        out_levels_dbfs[i] = bandLevelToDbfs(band_levels_[i].load(std::memory_order_relaxed));
    }
}

float DspKernel::computeCascadePeakDb(
    const float gains_db[EQ_NUM_BANDS],
    float bandwidth_oct,
    double sample_rate
) noexcept {
    EqParams params = eq_params_default_flat();
    std::copy_n(gains_db, EQ_NUM_BANDS, std::begin(params.gains_db));
    params.bandwidth_oct = bandwidth_oct;
    params = sanitized(params);

    const double rate = usableSampleRate(sample_rate);
    SvfBand bands[EQ_NUM_BANDS];
    designBands(params.gains_db, params.bandwidth_oct, rate, bands);
    return static_cast<float>(cascadePeakDb(bands, rate));
}

void DspKernel::computeMagnitudeCurve(
    const EqParams& params,
    double sample_rate,
    const float* freqs_hz,
    float* out_db,
    size_t count
) noexcept {
    if (params.bypass) {
        std::fill_n(out_db, count, 0.0f);
        return;
    }
    const EqParams safe = sanitized(params);
    const double rate = usableSampleRate(sample_rate);
    SvfBand bands[EQ_NUM_BANDS];
    designBands(safe.gains_db, safe.bandwidth_oct, rate, bands);
    for (size_t i = 0; i < count; ++i) {
        out_db[i] = std::isfinite(freqs_hz[i])
            ? static_cast<float>(cascadeGainDb(bands, freqs_hz[i], rate))
            : 0.0f;
    }
}

} // namespace contoureq

extern "C" {

EqParams eq_params_default_flat(void) {
    EqParams p{};
    for (int i = 0; i < EQ_NUM_BANDS; ++i) p.gains_db[i] = 0.0f;
    p.bandwidth_oct = EQ_DEFAULT_BANDWIDTH_OCT;
    p.manual_preamp_db = 0.0f;
    p.headroom_mode = EQ_HEADROOM_CLEAN;
    p.bypass = false;
    p.safety_ceiling_enabled = true;
    return p;
}

EqDsp* eq_dsp_create(double sample_rate) { return new (std::nothrow) EqDsp(sample_rate); }
void eq_dsp_destroy(EqDsp* dsp) { delete dsp; }
void eq_dsp_reset(EqDsp* dsp, double sample_rate) { if (dsp) dsp->reset(sample_rate); }
void eq_dsp_set_params(EqDsp* dsp, const EqParams* params) { if (dsp && params) dsp->setParams(*params); }

float eq_dsp_compute_cascade_peak_db(const float gains_db[EQ_NUM_BANDS], float bandwidth_oct, double sample_rate) {
    return gains_db ? contoureq::DspKernel::computeCascadePeakDb(gains_db, bandwidth_oct, sample_rate) : 0.0f;
}

void eq_dsp_compute_magnitude_curve(
    const EqParams* params,
    double sample_rate,
    const float* freqs_hz,
    float* out_db,
    size_t count
) {
    if (!params || !freqs_hz || !out_db) return;
    contoureq::DspKernel::computeMagnitudeCurve(*params, sample_rate, freqs_hz, out_db, count);
}

void eq_dsp_process_interleaved(EqDsp* dsp, const float* in_lr, float* out_lr, uint32_t frames) {
    if (dsp) dsp->processInterleaved(in_lr, out_lr, frames);
}

EqDspBlockStats eq_dsp_process_interleaved_stats(
    EqDsp* dsp,
    const float* in_lr,
    float* out_lr,
    uint32_t frames
) {
    return dsp ? dsp->processInterleaved(in_lr, out_lr, frames) : EqDspBlockStats{};
}

void eq_dsp_process_planar(
    EqDsp* dsp,
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    uint32_t frames
) {
    if (dsp) dsp->processPlanar(in_l, in_r, out_l, out_r, frames);
}

EqDspBlockStats eq_dsp_process_planar_stats(
    EqDsp* dsp,
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    uint32_t frames
) {
    return dsp ? dsp->processPlanar(in_l, in_r, out_l, out_r, frames) : EqDspBlockStats{};
}

float eq_dsp_get_effective_preamp_db(const EqDsp* dsp) {
    return dsp ? dsp->effectivePreampDb() : 0.0f;
}

void eq_dsp_get_peaks_and_reset(
    EqDsp* dsp,
    float* out_in_peak_dbfs,
    float* out_out_peak_dbfs,
    bool* out_clipped
) {
    if (dsp) dsp->getPeaksAndReset(out_in_peak_dbfs, out_out_peak_dbfs, out_clipped);
}

void eq_dsp_set_band_metering(EqDsp* dsp, bool enabled) {
    if (dsp) dsp->setBandMetering(enabled);
}

void eq_dsp_get_band_levels(const EqDsp* dsp, float out_levels_dbfs[EQ_NUM_BANDS]) {
    if (!out_levels_dbfs) return;
    if (dsp) {
        dsp->getBandLevels(out_levels_dbfs);
    } else {
        std::fill_n(out_levels_dbfs, EQ_NUM_BANDS, contoureq::DspKernel::kMeterFloorDbfs);
    }
}

} // extern "C"
