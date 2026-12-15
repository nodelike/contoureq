#ifndef EQ_DSP_KERNEL_HPP
#define EQ_DSP_KERNEL_HPP

#include "eq_core.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <mutex>

namespace contoureq {

// Stereo 10-band peaking EQ.
//
// Threads: any number of control threads may call reset / setParams. One audio
// thread at a time may call process*. All filter design and headroom analysis
// happens on the control thread, which hands finished coefficients to the audio
// thread through a wait-free triple buffer. The audio thread only interpolates
// and filters.
//
// A parameter change glides over 20 ms per stage: a preamp cut lands before the
// filters move and a preamp rise follows them, so a transition keeps the
// headroom of both ends. Changes arriving mid-transition wait for it to finish,
// and only the newest is applied.
class DspKernel {
public:
    static constexpr double kDefaultSampleRate = 48000.0;
    static constexpr float kMeterFloorDbfs = -120.0f;
    static constexpr float kBandMeterCeilingDbfs = 6.0f;

    explicit DspKernel(double sample_rate);

    // Adopts a new sample rate; the next process call starts from silent filter state.
    void reset(double sample_rate);
    void setParams(const EqParams& params);
    void setBandMetering(bool enabled) noexcept;

    // Input and output may be the same buffers. Returns linear peak abs of the sanitized input block
    // plus any sample-accurate abrupt zero-run dropouts detected inside or across the block.
    EqDspBlockStats processInterleaved(const float* in_lr, float* out_lr, uint32_t frames) noexcept [[clang::nonblocking]];
    EqDspBlockStats processPlanar(
        const float* in_l,
        const float* in_r,
        float* out_l,
        float* out_r,
        uint32_t frames
    ) noexcept [[clang::nonblocking]];

    // Preamp applied for the latest parameters; 0 dB while bypassed.
    float effectivePreampDb() const noexcept;
    // `out_clipped` reports whether the safety ceiling engaged since the previous call.
    void getPeaksAndReset(float* out_in_peak_dbfs, float* out_out_peak_dbfs, bool* out_clipped) noexcept;
    void getBandLevels(float out_levels_dbfs[EQ_NUM_BANDS]) const noexcept;

    // Highest gain of the combined EQ curve, from 10 Hz to min(20 kHz, 0.48 * sample_rate).
    static float computeCascadePeakDb(const float gains_db[EQ_NUM_BANDS], float bandwidth_oct, double sample_rate) noexcept;
    // EQ curve without preamp or clipping stages; flat while bypassed.
    static void computeMagnitudeCurve(
        const EqParams& params,
        double sample_rate,
        const float* freqs_hz,
        float* out_db,
        size_t count
    ) noexcept;

    // One band as a trapezoidal (TPT) state-variable filter:
    // g = integrator gain, k = damping, m0..m2 = input / band-pass / low-pass mix.
    struct SvfBand {
        double g;
        double k;
        double m0;
        double m1;
        double m2;

        bool operator==(const SvfBand&) const = default;
    };

private:
    static constexpr int kChannels = 2;
    static constexpr uint32_t kSlotMask = 0x3;
    static constexpr uint32_t kFreshSlot = 0x4;

    // Everything that is interpolated when parameters change.
    struct Voicing {
        SvfBand bands[EQ_NUM_BANDS];
        double preamp;  // linear
    };

    struct AnalyzerBand {
        double a1;
        double a2;
        double a3;
        double k;
        bool active;
    };

    struct AnalyzerConfig {
        AnalyzerBand bands[EQ_NUM_BANDS];
        double attack_coeff;
        double release_coeff;
    };

    struct Targets {
        Voicing voicing;
        AnalyzerConfig analyzer;
        double wet;      // 0 = bypassed, 1 = processed
        double punch;    // amount of the punch soft clipper, 0 or 1
        double ceiling;  // amount of the safety ceiling, 0 or 1
        double fade_step;
        uint32_t ramp_frames;
        uint64_t reset_epoch;
    };

    struct SolvedBand {
        double a1;
        double a2;
        double a3;
    };

    static AnalyzerConfig designAnalyzer(double sample_rate) noexcept;

    // Control thread, with control_mutex_ held.
    void publishTargets();

    // Audio thread.
    EqDspBlockStats render(
        const float* in_l,
        const float* in_r,
        float* out_l,
        float* out_r,
        size_t stride,
        uint32_t frames
    ) noexcept [[clang::nonblocking]];
    void adoptPublishedTargets() noexcept [[clang::nonblocking]];
    void startRamp() noexcept [[clang::nonblocking]];
    void advanceRamp() noexcept [[clang::nonblocking]];
    void solveBands() noexcept [[clang::nonblocking]];
    void clearFilterState() noexcept [[clang::nonblocking]];
    void clearAnalyzerState() noexcept [[clang::nonblocking]];
    void clearAbruptZeroState() noexcept [[clang::nonblocking]];
    void filterFrame(const double (&in)[kChannels], double (&out)[kChannels]) noexcept [[clang::nonblocking]];
    void analyzeBlock(
        const float* out_l,
        const float* out_r,
        size_t stride,
        uint32_t frames
    ) noexcept [[clang::nonblocking]];

    // Control-thread state. The mutex only serializes control callers; the audio thread never takes it.
    std::mutex control_mutex_;
    EqParams params_;
    double sample_rate_;
    uint64_t reset_epoch_ = 1;
    uint32_t writer_slot_ = 0;

    // Handoff: each of the three slots is owned by the writer, the reader, or in flight.
    Targets slots_[3] = {};
    std::atomic<uint32_t> shared_slot_{1};
    std::atomic<uint64_t> published_reset_epoch_{0};

    // Audio-thread state.
    uint32_t reader_slot_ = 2;
    Targets target_ = {};
    Voicing ramp_start_ = {};
    Voicing live_ = {};
    SolvedBand solved_[EQ_NUM_BANDS] = {};
    uint32_t ramp_position_ = 0;
    uint32_t ramp_length_ = 0;
    uint32_t preamp_stage_start_ = 0;
    uint32_t filter_stage_start_ = 0;
    double wet_mix_ = 0.0;
    double punch_mix_ = 0.0;
    double ceiling_mix_ = 0.0;
    double ic1_[EQ_NUM_BANDS][kChannels] = {};
    double ic2_[EQ_NUM_BANDS][kChannels] = {};
    uint64_t seen_analyzer_epoch_ = 0;
    double analyzer_ic1_[EQ_NUM_BANDS][kChannels] = {};
    double analyzer_ic2_[EQ_NUM_BANDS][kChannels] = {};
    double analyzer_env_[EQ_NUM_BANDS] = {};
    bool had_loud_sample_ = false;
    uint32_t quiet_frames_ = 0;
    uint32_t zero_run_frames_ = 0;
    bool zero_run_counted_ = false;

    // Published to control threads.
    std::atomic<float> effective_preamp_db_{0.0f};
    std::atomic<float> input_peak_{0.0f};
    std::atomic<float> output_peak_{0.0f};
    std::atomic<bool> ceiling_engaged_{false};
    std::atomic<bool> band_metering_enabled_{false};
    std::atomic<uint64_t> analyzer_reset_epoch_{0};
    std::atomic<float> band_levels_[EQ_NUM_BANDS] = {};

    static_assert(std::atomic<uint32_t>::is_always_lock_free);
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    static_assert(std::atomic<float>::is_always_lock_free);
    static_assert(std::atomic<bool>::is_always_lock_free);
};

} // namespace contoureq

// The opaque C handle is the kernel itself, so C++ audio callbacks can call the
// nonblocking-checked process methods on it directly.
struct EqDsp : contoureq::DspKernel {
    using contoureq::DspKernel::DspKernel;
};

#endif // EQ_DSP_KERNEL_HPP
