#ifndef EQ_CORE_H
#define EQ_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define EQ_NUM_BANDS 10
#define EQ_MIN_GAIN_DB (-24.0f)
#define EQ_MAX_GAIN_DB (24.0f)
#define EQ_DEFAULT_BANDWIDTH_OCT (0.5f)
#define EQ_MIN_BANDWIDTH_OCT (0.1f)
#define EQ_MAX_BANDWIDTH_OCT (4.0f)
#define EQ_MIN_MANUAL_PREAMP_DB (-30.0f)
#define EQ_MAX_MANUAL_PREAMP_DB (12.0f)
#define EQ_WIRELESS_MIN_BUFFER_FRAMES 512
#define EQ_OVERLOAD_BURST_THRESHOLD 3
#define EQ_OVERLOAD_BURST_WINDOW_MS 2000
#define EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS 350
#define EQ_OVERLOAD_ACTIVE_COOLDOWN_MS 10000
#define EQ_REBUILD_SETTLE_MS 250
#define EQ_SILENT_RECOVERY_SETTLE_MS 500
#define EQ_SILENT_RECOVERY_MAX_ATTEMPTS 2
#define EQ_SILENT_RECOVERY_TICKS 2
#define EQ_SILENT_PERMISSION_TICKS 3
#define EQ_RECENT_SIGNAL_WINDOW_MS 5000
#define EQ_OVERLOAD_RECENT_SIGNAL_MS 2000
#define EQ_OVERLOAD_WATCH_TICK_MS 1000
#define EQ_OVERLOAD_WATCH_WINDOW_TICKS 5
#define EQ_OVERLOAD_WATCH_SILENT_TICKS 2
#define EQ_OVERLOAD_WATCH_CHOP_FAST_DROPOUTS 10
#define EQ_OVERLOAD_WATCH_CHOP_DROPOUTS 4
#define EQ_OVERLOAD_WATCH_CHOP_TICKS 2
#define EQ_OVERLOAD_WATCH_HEALTHY_RATIO (0.50)
#define EQ_OVERLOAD_WATCH_HEALTHY_MAX_DROPOUTS 1
#define EQ_OVERLOAD_WATCH_HEALTHY_TICKS 3
#define EQ_OVERLOAD_WATCH_MAX_RETRIES 2
#define EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS 3
#define EQ_VOICE_CALL_ENTER_DEBOUNCE_MS 150
#define EQ_VOICE_CALL_EXIT_HOLD_MS 1500
#define EQ_MAX_EXCLUDED_VOICE_PROCESSES 16
#define EQ_ABRUPT_ZERO_THRESHOLD (0.01f)
#define EQ_ABRUPT_ZERO_MIN_RUN_FRAMES 16
#define EQ_ABRUPT_ZERO_QUIET_DECAY_FRAMES 64
#define EQ_TAP_DESYNC_LOUD_LINEAR EQ_ABRUPT_ZERO_THRESHOLD
#define EQ_TAP_DESYNC_WINDOW_TICKS 6
#define EQ_TAP_DESYNC_MIN_TICKS 3
#define EQ_TAP_DESYNC_MAX_NONZERO_RATIO (0.35)
#define EQ_TAP_DESYNC_MIN_DROPOUTS 2
#define EQ_TAP_DESYNC_CHOP_FAST_DROPOUTS 20
#define EQ_TAP_DESYNC_CHOP_DROPOUTS_PER_TICK 8
#define EQ_TAP_DESYNC_CHOP_TICKS 2
#define EQ_TAP_DESYNC_MAX_RETRIES 3
#define EQ_TAP_DESYNC_HEALTHY_RATIO (0.50)
#define EQ_TAP_DESYNC_HEALTHY_MAX_DROPOUTS 1
#define EQ_TAP_DESYNC_HEALTHY_RESET_TICKS 5
#define EQ_TAP_DESYNC_SILENCE_ARM_HEALTHY_TICKS 1
#define EQ_TAP_DESYNC_ABRUPT_SILENCE_TICKS 2

static const float EQ_BAND_FREQUENCIES[EQ_NUM_BANDS] = {
    32.0f, 64.0f, 125.0f, 250.0f, 500.0f,
    1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f
};

typedef enum EqHeadroomMode {
    EQ_HEADROOM_CLEAN = 0,   // Exact auto-preamp from combined cascade peak (0% clipping)
    EQ_HEADROOM_PUNCH = 1,   // Partial auto-preamp + gentle zero-latency soft-clipper
    EQ_HEADROOM_MANUAL = 2   // User manual preamp + optional safety ceiling
} EqHeadroomMode;

typedef enum EqEngineStatus {
    EQ_STATUS_STOPPED = 0,
    EQ_STATUS_RUNNING = 1,
    EQ_STATUS_NO_PERMISSION = 2,
    EQ_STATUS_RECOVERING = 3,
    EQ_STATUS_ERROR = 4
} EqEngineStatus;

typedef struct EqParams {
    float gains_db[EQ_NUM_BANDS];
    float bandwidth_oct;
    float manual_preamp_db;
    EqHeadroomMode headroom_mode;
    bool bypass;
    bool safety_ceiling_enabled;
} EqParams;

typedef struct EqDeviceInfo {
    uint32_t device_id;
    char uid[256];
    char name[256];
    uint32_t transport_type;
    double sample_rate;
    uint32_t channels;
    bool is_virtual;
} EqDeviceInfo;

typedef struct EqMetrics {
    EqEngineStatus status;
    double sample_rate;
    uint32_t buffer_frames;
    double output_latency_ms;
    double estimated_total_latency_ms;
    float effective_preamp_db;
    float input_peak_dbfs;
    float output_peak_dbfs;
    float band_levels_dbfs[EQ_NUM_BANDS];
    uint64_t recovery_count;
    uint64_t callbacks_processed;
    uint64_t nonzero_callbacks;
    uint64_t abrupt_zero_dropouts;
    uint64_t overload_count;
    uint64_t silent_recovery_count;
    uint64_t desync_recovery_count;
    bool signal_active;
    bool clipping_prevented;
    uint32_t excluded_voice_process_count;
    char excluded_voice_processes[256];
    char active_device_uid[256];
    char active_device_name[256];
    char last_error[256];
} EqMetrics;

typedef enum EqEngineEventKind {
    EQ_EVENT_STARTED = 0,
    EQ_EVENT_STOPPED = 1,
    EQ_EVENT_DEVICE_CHANGED = 2,
    EQ_EVENT_REBUILD_SCHEDULED = 3,
    EQ_EVENT_REBUILD_COMPLETED = 4,
    EQ_EVENT_OVERLOAD_IGNORED = 5,
    EQ_EVENT_OVERLOAD_BURST = 6,
    EQ_EVENT_SILENT_TAP_RECOVERY = 7,
    EQ_EVENT_SILENT_TAP_EXHAUSTED = 8,
    EQ_EVENT_PERMISSION_WARNING = 9,
    EQ_EVENT_STALL_RECOVERY = 10,
    EQ_EVENT_SERVICE_RESTARTED = 11,
    EQ_EVENT_SLEEP = 12,
    EQ_EVENT_WAKE = 13,
    EQ_EVENT_ERROR = 14,
    EQ_EVENT_VOICE_EXCLUSION_CHANGED = 15,
    EQ_EVENT_TAP_DESYNC_RECOVERY = 16,
    EQ_EVENT_TAP_DESYNC_EXHAUSTED = 17,
    EQ_EVENT_VOICE_EXCLUSION_IN_PLACE = 18,
    EQ_EVENT_VOICE_EXCLUSION_IN_PLACE_FAILED = 19,
    EQ_EVENT_OVERLOAD_SILENT_RECOVERY = 20,
    EQ_EVENT_OVERLOAD_SILENT_EXHAUSTED = 21,
    EQ_EVENT_OVERLOAD_CHOP_RECOVERY = 22,
    EQ_EVENT_OVERLOAD_CHOP_EXHAUSTED = 23,
    EQ_EVENT_MID_SESSION_SILENT_RECOVERY = 24,
    EQ_EVENT_OVERLOAD_RECOVERY = 25
} EqEngineEventKind;

typedef struct EqEngineEvent {
    int64_t timestamp_ms;
    EqEngineEventKind kind;
    EqEngineStatus status;
    uint32_t buffer_frames;
    double latency_ms;
    uint64_t overload_count;
    uint64_t recovery_count;
    char device_uid[256];
    char detail[256];
} EqEngineEvent;

typedef struct EqDsp EqDsp;
typedef struct EqEngine EqEngine;

// Invoked synchronously on the engine's control queue whenever the active default output changes,
// before DSP reset and AudioDeviceStart on the new output. Populate `out_params` and return true
// to apply the device's EQ parameters atomically before the first buffer plays; return false to
// keep current parameters. Must be non-blocking and must not call eq_engine_* lifecycle functions.
typedef bool (*EqDeviceChangeCallback)(
    const EqDeviceInfo* new_default_device,
    EqParams* out_params,
    void* ctx
);
typedef void (*EqStatusChangeCallback)(EqEngineStatus status, const char* message, void* ctx);
typedef void (*EqEngineEventCallback)(const EqEngineEvent* event, void* ctx);

// Preset parameter helpers
EqParams eq_params_default_flat(void);

// Real-time DSP kernel API (thread-safe parameter updates; lock-free/alloc-free process calls)
EqDsp* eq_dsp_create(double sample_rate);
void eq_dsp_destroy(EqDsp* dsp);
void eq_dsp_reset(EqDsp* dsp, double sample_rate);
void eq_dsp_set_params(EqDsp* dsp, const EqParams* params);
float eq_dsp_compute_cascade_peak_db(const float gains_db[EQ_NUM_BANDS], float bandwidth_oct, double sample_rate);
void eq_dsp_compute_magnitude_curve(
    const EqParams* params,
    double sample_rate,
    const float* freqs_hz,
    float* out_db,
    size_t count
);
typedef struct EqDspBlockStats {
    float input_peak;
    uint32_t abrupt_zero_dropouts;
} EqDspBlockStats;

void eq_dsp_process_interleaved(EqDsp* dsp, const float* in_lr, float* out_lr, uint32_t frames);
EqDspBlockStats eq_dsp_process_interleaved_stats(
    EqDsp* dsp,
    const float* in_lr,
    float* out_lr,
    uint32_t frames
);
void eq_dsp_process_planar(
    EqDsp* dsp,
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    uint32_t frames
);
EqDspBlockStats eq_dsp_process_planar_stats(
    EqDsp* dsp,
    const float* in_l,
    const float* in_r,
    float* out_l,
    float* out_r,
    uint32_t frames
);
float eq_dsp_get_effective_preamp_db(const EqDsp* dsp);
void eq_dsp_get_peaks_and_reset(
    EqDsp* dsp,
    float* out_in_peak_dbfs,
    float* out_out_peak_dbfs,
    bool* out_clipped
);
void eq_dsp_set_band_metering(EqDsp* dsp, bool enabled);
void eq_dsp_get_band_levels(const EqDsp* dsp, float out_levels_dbfs[EQ_NUM_BANDS]);

// Core Audio Process Tap engine API
EqEngine* eq_engine_create(void);
void eq_engine_destroy(EqEngine* engine);
bool eq_engine_start(EqEngine* engine, uint32_t target_buffer_frames);
void eq_engine_stop(EqEngine* engine);
void eq_engine_set_params(EqEngine* engine, const EqParams* params);
void eq_engine_set_buffer_frames(EqEngine* engine, uint32_t target_buffer_frames);
void eq_engine_set_band_metering(EqEngine* engine, bool enabled);
void eq_engine_get_metrics(const EqEngine* engine, EqMetrics* out_metrics);
void eq_engine_set_device_change_callback(EqEngine* engine, EqDeviceChangeCallback cb, void* ctx);
void eq_engine_set_status_change_callback(EqEngine* engine, EqStatusChangeCallback cb, void* ctx);
void eq_engine_set_event_callback(EqEngine* engine, EqEngineEventCallback cb, void* ctx);
size_t eq_engine_list_output_devices(EqDeviceInfo* out_devices, size_t max_devices);
bool eq_engine_get_default_output_device(EqDeviceInfo* out_device);

// Pure engine policy helpers (used by TapEngine and directly unit-testable)
typedef struct EqLatencyInput {
    double sample_rate;
    uint32_t buffer_frames;
    uint32_t output_device_latency;
    uint32_t output_stream_latency;
    uint32_t output_safety_offset;
    uint32_t target_input_latency;
    uint32_t aggregate_input_latency;
    uint32_t tap_stream_latency;
    uint32_t aggregate_input_safety_offset;
} EqLatencyInput;

typedef struct EqLatencyEstimate {
    double output_latency_ms;
    double estimated_total_latency_ms;
} EqLatencyEstimate;

typedef struct EqOverloadBackoff {
    int64_t last_recovery_ms;
    uint32_t consecutive_count;
    bool has_recovered;
} EqOverloadBackoff;

typedef struct EqOverloadBurst {
    int64_t timestamps_ms[EQ_OVERLOAD_BURST_THRESHOLD];
    uint32_t count;
} EqOverloadBurst;

typedef enum EqOverloadAction {
    EQ_OVERLOAD_ACTION_IGNORE_IDLE = 0,
    EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY = 1,
    EQ_OVERLOAD_ACTION_COALESCED = 2,
    EQ_OVERLOAD_ACTION_COOLDOWN_WATCH = 3
} EqOverloadAction;

typedef struct EqOverloadPolicy {
    int64_t last_active_recovery_ms;
    bool has_active_recovery;
    bool active_debounce_pending;
} EqOverloadPolicy;

typedef enum EqSilentTapAction {
    EQ_SILENT_ACTION_NONE = 0,
    EQ_SILENT_ACTION_RECOVER = 1,
    EQ_SILENT_ACTION_WARN_PERMISSION = 2,
    EQ_SILENT_ACTION_EXHAUSTED = 3
} EqSilentTapAction;

typedef struct EqSilentTapPolicy {
    bool ever_had_signal;
    bool expect_signal;
    bool permission_warned;
    bool exhaustion_reported;
    uint32_t silent_ticks;
    uint32_t recovery_attempts;
} EqSilentTapPolicy;

typedef enum EqTapDesyncAction {
    EQ_TAP_DESYNC_ACTION_NONE = 0,
    EQ_TAP_DESYNC_ACTION_RECOVER = 1,
    EQ_TAP_DESYNC_ACTION_EXHAUSTED = 2
} EqTapDesyncAction;

typedef enum EqTapDesyncTrigger {
    EQ_TAP_DESYNC_TRIGGER_NONE = 0,
    EQ_TAP_DESYNC_TRIGGER_SPARSE = 1,
    EQ_TAP_DESYNC_TRIGGER_CHOP = 2,
    EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE = 3
} EqTapDesyncTrigger;

typedef struct EqTapDesyncTick {
    uint64_t cb_delta;
    uint64_t nz_delta;
    uint64_t dropout_delta;
} EqTapDesyncTick;

typedef struct EqTapDesyncPolicy {
    EqTapDesyncTick window[EQ_TAP_DESYNC_WINDOW_TICKS];
    uint32_t window_head;
    uint32_t window_count;
    uint32_t chop_ticks;
    uint32_t healthy_ticks;
    uint32_t abrupt_silence_ticks;
    uint32_t retries;
    EqTapDesyncTrigger last_trigger;
    bool had_active_playback;
    bool abrupt_silence_armed;
    bool exhausted_reported;
    bool has_baseline;
    uint64_t abrupt_silence_onset_dropouts;
    uint64_t last_callbacks;
    uint64_t last_nonzero_callbacks;
    uint64_t last_abrupt_zero_dropouts;
} EqTapDesyncPolicy;

typedef enum EqOverloadWatchAction {
    EQ_OVERLOAD_WATCH_ACTION_NONE = 0,
    EQ_OVERLOAD_WATCH_ACTION_RECOVER = 1,
    EQ_OVERLOAD_WATCH_ACTION_EXHAUSTED = 2
} EqOverloadWatchAction;

typedef struct EqOverloadWatchPolicy {
    bool armed;
    bool has_baseline;
    bool exhausted_reported;
    bool last_trigger_was_chop;
    uint32_t elapsed_ticks;
    uint32_t silent_ticks;
    uint32_t chop_ticks;
    uint32_t healthy_ticks;
    uint32_t reset_healthy_ticks;
    uint32_t retries;
    uint64_t last_callbacks;
    uint64_t last_nonzero_callbacks;
    uint64_t last_abrupt_zero_dropouts;
} EqOverloadWatchPolicy;

typedef struct EqProcessAudioActivity {
    uint32_t process_object_id;
    bool is_self;
    bool running_input;
    bool running_output;
    bool has_input_device;
    bool outputs_to_target;
    // The target output device is listed in the process's INPUT-scope device list. A
    // VoiceProcessingIO unit opens the output device as its echo-cancellation reference,
    // so this is set for VPIO calls and never for plain AUHAL apps (dictation tools such
    // as Hex capture the mic and play a chime, but never list the speaker as an input).
    bool target_in_input_scope;
} EqProcessAudioActivity;

// How a change to the set of excluded voice processes reaches the running tap.
typedef enum EqTapExclusionUpdate {
    EQ_TAP_EXCLUSION_UPDATE_NONE = 0,
    // Rewrite kAudioTapPropertyDescription on the live tap: no teardown, no unmute gap.
    EQ_TAP_EXCLUSION_UPDATE_IN_PLACE = 1,
    // Tear the tap down and rebuild it with the new exclusion list.
    EQ_TAP_EXCLUSION_UPDATE_REBUILD = 2
} EqTapExclusionUpdate;

typedef enum EqVoiceExclusionAction {
    EQ_VOICE_EXCLUSION_NO_CHANGE = 0,
    EQ_VOICE_EXCLUSION_ENTER = 1,
    EQ_VOICE_EXCLUSION_EXIT = 2,
    EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD = 3
} EqVoiceExclusionAction;

typedef struct EqVoiceExclusionEntry {
    uint32_t process_object_id;
    bool active_now;
    int64_t inactive_since_ms;
} EqVoiceExclusionEntry;

typedef struct EqVoiceExclusionPolicy {
    EqVoiceExclusionEntry entries[EQ_MAX_EXCLUDED_VOICE_PROCESSES];
    uint32_t count;
    uint32_t applied_ids[EQ_MAX_EXCLUDED_VOICE_PROCESSES];
    uint32_t applied_count;
} EqVoiceExclusionPolicy;

bool eq_transport_is_wireless(uint32_t transport_type);
uint32_t eq_engine_effective_buffer_frames(
    uint32_t target_frames,
    uint32_t transport_type,
    uint32_t min_range_frames,
    uint32_t max_range_frames
);
EqLatencyEstimate eq_engine_compute_latency(const EqLatencyInput* input);
void eq_overload_backoff_reset(EqOverloadBackoff* state);
int64_t eq_overload_backoff_next_delay_ms(EqOverloadBackoff* state, int64_t now_ms);
void eq_overload_backoff_record_recovery(EqOverloadBackoff* state, int64_t now_ms);
void eq_overload_burst_reset(EqOverloadBurst* state);
bool eq_overload_burst_record(EqOverloadBurst* state, int64_t now_ms);
void eq_overload_policy_reset(EqOverloadPolicy* state);
void eq_overload_policy_cancel_pending(EqOverloadPolicy* state);
EqOverloadAction eq_overload_policy_evaluate(
    EqOverloadPolicy* state,
    bool has_recent_signal,
    int64_t now_ms,
    int64_t* out_delay_ms
);
void eq_silent_tap_reset_all(EqSilentTapPolicy* state);
void eq_silent_tap_on_start(EqSilentTapPolicy* state);
void eq_silent_tap_on_session_live(EqSilentTapPolicy* state);
void eq_silent_tap_reset_attempts(EqSilentTapPolicy* state);
void eq_silent_tap_prepare_rebuild(
    EqSilentTapPolicy* state,
    bool had_recent_signal,
    bool preserve_expect_signal
);
bool eq_tap_has_recent_signal_within_ms(
    uint64_t callbacks,
    uint64_t session_nonzero_callbacks,
    uint64_t last_signal_callback,
    double sample_rate,
    uint32_t buffer_frames,
    int64_t window_ms
);
bool eq_tap_has_recent_signal(
    uint64_t callbacks,
    uint64_t session_nonzero_callbacks,
    uint64_t last_signal_callback,
    double sample_rate,
    uint32_t buffer_frames
);
EqSilentTapAction eq_silent_tap_evaluate(
    EqSilentTapPolicy* state,
    bool session_has_signal,
    bool other_process_playing
);
void eq_tap_desync_reset(EqTapDesyncPolicy* state);
void eq_tap_desync_on_session_live(
    EqTapDesyncPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts
);
EqTapDesyncAction eq_tap_desync_evaluate(
    EqTapDesyncPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
);
bool eq_tap_desync_should_arm_silent_verify(const EqTapDesyncPolicy* state);
void eq_overload_watch_reset(EqOverloadWatchPolicy* state);
void eq_overload_watch_disarm(EqOverloadWatchPolicy* state);
void eq_overload_watch_on_session_live(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts
);
bool eq_overload_watch_on_overload(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool had_recent_signal
);
EqOverloadWatchAction eq_overload_watch_evaluate(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
);
void eq_overload_watch_observe_playback(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
);
bool eq_process_is_duplex_voice_candidate(const EqProcessAudioActivity* activity);
EqTapExclusionUpdate eq_tap_exclusion_update_strategy(
    bool tap_live,
    bool in_place_rejected_this_session,
    const uint32_t* applied_ids,
    size_t applied_count,
    const uint32_t* desired_ids,
    size_t desired_count
);
void eq_voice_exclusion_reset(EqVoiceExclusionPolicy* state);
void eq_voice_exclusion_mark_applied(
    EqVoiceExclusionPolicy* state,
    const uint32_t* applied_ids,
    size_t applied_count
);
EqVoiceExclusionAction eq_voice_exclusion_evaluate(
    EqVoiceExclusionPolicy* state,
    const uint32_t* observed_ids,
    size_t observed_count,
    int64_t now_ms,
    int64_t* out_next_check_ms
);
size_t eq_voice_exclusion_desired_ids(
    const EqVoiceExclusionPolicy* state,
    uint32_t* out_ids,
    size_t max_ids
);

#ifdef __cplusplus
}
#endif

#endif // EQ_CORE_H
