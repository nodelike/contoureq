// Core Audio Process Tap engine.
//
// Signal path: other processes playing to the default output device -> tap bound to its first output
// stream (muted while we read it) -> private aggregate clocked by that device -> DSP -> that device.
// A global tap is not used: it adds roughly 20 ms of safety offset in each direction.
//
// Threading:
//   * control queue (serial): owns every HAL object, listener, timer, state transition, and
//     synchronous EqDeviceChangeCallback (invoked before DSP reset & AudioDeviceStart).
//   * notify queue (serial): runs EqStatusChangeCallback asynchronously.
//   * HAL IO thread: runs ioProc only. No ObjC, allocation, locks, or logging there.

#include "eq_core.h"
#include "DspKernel.hpp"

#import <AppKit/NSWorkspace.h>
#import <CoreAudio/AudioHardware.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#import <os/log.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <unistd.h>
#include <vector>

#if !__has_feature(objc_arc)
#error "TapEngine.mm requires ARC"
#endif

namespace {

using contoureq::DspKernel;

constexpr uint32_t kDefaultBufferFrames = 64;
constexpr uint32_t kWirelessMinBufferFrames = EQ_WIRELESS_MIN_BUFFER_FRAMES;
constexpr uint32_t kScratchFrames = 4096;
constexpr int64_t kDeviceDebounceMs = 50;
constexpr int64_t kOverloadDebounceMs = 150;
constexpr int64_t kOverloadStableResetMs = 30000;
constexpr int64_t kOverloadBackoffStepsMs[] = {2000, 4000, 8000, 16000, 30000};
constexpr int64_t kServiceRestartDelayMs = 250;
constexpr int64_t kWakeDelayMs = 750;
constexpr int64_t kWatchdogPeriodMs = 2000;
constexpr int kStallTicks = 2;
constexpr int kMaxBackoffTicks = 32;
constexpr auto kPeakCacheWindow = std::chrono::milliseconds(25);
NSString* const kAggregateUIDPrefix = @"com.nodelike.contoureq.agg.";

os_log_t engineLog() {
    static os_log_t log = os_log_create("com.nodelike.contoureq", "engine");
    return log;
}

int64_t monotonicNowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

int64_t unixNowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

std::string transportFourCC(uint32_t transport) {
    char fourcc[5] = {static_cast<char>(transport >> 24), static_cast<char>(transport >> 16),
                      static_cast<char>(transport >> 8), static_cast<char>(transport), 0};
    if (std::all_of(fourcc, fourcc + 4, [](char c) { return c >= 32 && c < 127; })) {
        return std::string(fourcc);
    }
    return "unknown";
}

// ---------------------------------------------------------------------------
// HAL property helpers (never called from the IO thread)

AudioObjectPropertyAddress propAddress(AudioObjectPropertySelector selector,
                                       AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {selector, scope, kAudioObjectPropertyElementMain};
}

template <typename T>
bool getProp(AudioObjectID object, AudioObjectPropertySelector selector, T& out,
             AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const auto addr = propAddress(selector, scope);
    T value{};
    UInt32 size = sizeof(T);
    if (AudioObjectGetPropertyData(object, &addr, 0, nullptr, &size, &value) != noErr) return false;
    out = value;
    return true;
}

template <typename T>
OSStatus setProp(AudioObjectID object, AudioObjectPropertySelector selector, const T& value,
                 AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const auto addr = propAddress(selector, scope);
    return AudioObjectSetPropertyData(object, &addr, 0, nullptr, sizeof(T), &value);
}

NSString* getPropString(AudioObjectID object, AudioObjectPropertySelector selector) {
    CFStringRef value = nullptr;
    return getProp(object, selector, value) && value ? CFBridgingRelease(value) : nil;
}

std::vector<AudioObjectID> getObjectList(AudioObjectID object, AudioObjectPropertySelector selector,
                                         AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const auto addr = propAddress(selector, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(object, &addr, 0, nullptr, &size) != noErr || size == 0) return {};
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(object, &addr, 0, nullptr, &size, ids.data()) != noErr) return {};
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}

struct StreamShape {
    uint32_t buffers = 0;
    uint32_t channels = 0;
};

StreamShape streamShape(AudioObjectID device, AudioObjectPropertyScope scope) {
    const auto addr = propAddress(kAudioDevicePropertyStreamConfiguration, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &addr, 0, nullptr, &size) != noErr || size < sizeof(UInt32)) {
        return {};
    }
    std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1);
    auto* list = reinterpret_cast<AudioBufferList*>(storage.data());
    if (AudioObjectGetPropertyData(device, &addr, 0, nullptr, &size, list) != noErr) return {};
    StreamShape shape{list->mNumberBuffers, 0};
    for (UInt32 i = 0; i < list->mNumberBuffers; ++i) shape.channels += list->mBuffers[i].mNumberChannels;
    return shape;
}

// Truncates on a UTF-8 character boundary.
void copyString(NSString* source, char* dst, size_t capacity) {
    if (!dst || capacity == 0) return;
    NSUInteger used = 0;
    if (source) {
        [source getBytes:dst maxLength:capacity - 1 usedLength:&used encoding:NSUTF8StringEncoding
                 options:0 range:NSMakeRange(0, source.length) remainingRange:nullptr];
    }
    dst[used] = '\0';
}

std::string describeStatus(OSStatus status) {
    const uint32_t code = static_cast<uint32_t>(status);
    char fourcc[5] = {static_cast<char>(code >> 24), static_cast<char>(code >> 16),
                      static_cast<char>(code >> 8), static_cast<char>(code), 0};
    std::string text = std::to_string(status);
    if (std::all_of(fourcc, fourcc + 4, [](char c) { return c >= 32 && c < 127; })) {
        text += std::string(" '") + fourcc + "'";
    }
    return text;
}

// Virtual devices that forward their audio to real hardware from another process.
bool isForwardingRouter(NSString* uid, NSString* name) {
    static NSArray<NSString*>* const markers = @[
        @"EQMDevice", @"eqMac", @"BlackHole", @"Soundflower", @"Loopback", @"Background Music"
    ];
    for (NSString* marker in markers) {
        if ([uid rangeOfString:marker options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:marker options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return true;
        }
    }
    return false;
}

bool fillDeviceInfo(AudioObjectID device, EqDeviceInfo& info) {
    const uint32_t channels = streamShape(device, kAudioObjectPropertyScopeOutput).channels;
    if (channels == 0) return false;
    NSString* uid = getPropString(device, kAudioDevicePropertyDeviceUID);
    if (!uid || uid.length == 0 || [uid hasPrefix:kAggregateUIDPrefix]) return false;
    NSString* name = getPropString(device, kAudioObjectPropertyName) ?: uid;

    std::memset(&info, 0, sizeof(info));
    info.device_id = device;
    copyString(uid, info.uid, sizeof(info.uid));
    copyString(name, info.name, sizeof(info.name));
    getProp(device, kAudioDevicePropertyTransportType, info.transport_type);
    getProp(device, kAudioDevicePropertyNominalSampleRate, info.sample_rate);
    info.channels = channels;
    info.is_virtual = info.transport_type == kAudioDeviceTransportTypeVirtual ||
                      info.transport_type == kAudioDeviceTransportTypeAggregate || isForwardingRouter(uid, name);
    return true;
}

AudioObjectID defaultOutputDevice() {
    AudioObjectID device = kAudioObjectUnknown;
    getProp(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, device);
    return device;
}

AudioObjectID translateOwnProcess() {
    const auto addr = propAddress(kAudioHardwarePropertyTranslatePIDToProcessObject);
    const pid_t pid = getpid();
    AudioObjectID process = kAudioObjectUnknown;
    UInt32 size = sizeof(process);
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, sizeof(pid), &pid, &size, &process) == noErr
               ? process
               : kAudioObjectUnknown;
}

bool isExcludedProcess(AudioObjectID process, const uint32_t* excluded_ids, size_t excluded_count) {
    if (!excluded_ids || excluded_count == 0) return false;
    for (size_t i = 0; i < excluded_count; ++i) {
        if (excluded_ids[i] == static_cast<uint32_t>(process)) return true;
    }
    return false;
}

std::string describeProcess(AudioObjectID process) {
    pid_t pid = 0;
    const bool has_pid = getProp(process, kAudioProcessPropertyPID, pid);
    NSString* bundle = getPropString(process, kAudioProcessPropertyBundleID);
    if (bundle && bundle.length > 0) {
        if (has_pid && pid > 0) {
            return std::string(bundle.UTF8String) + " (" + std::to_string(pid) + ")";
        }
        return std::string(bundle.UTF8String);
    }
    if (has_pid && pid > 0) {
        return "pid:" + std::to_string(pid);
    }
    return "proc:" + std::to_string(static_cast<uint32_t>(process));
}

std::string formatProcessSummary(const std::vector<uint32_t>& process_ids) {
    std::string out;
    for (size_t i = 0; i < process_ids.size(); ++i) {
        if (i > 0) out += ", ";
        out += describeProcess(static_cast<AudioObjectID>(process_ids[i]));
    }
    return out;
}

std::vector<uint32_t> collectDuplexVoiceProcesses(AudioObjectID device, AudioObjectID self) {
    std::vector<uint32_t> candidates;
    if (device == kAudioObjectUnknown) return candidates;

    for (AudioObjectID process : getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList)) {
        EqProcessAudioActivity activity{};
        activity.process_object_id = static_cast<uint32_t>(process);
        activity.is_self = (process == self);
        if (activity.is_self) continue;

        UInt32 running_in = 0;
        UInt32 running_out = 0;
        activity.running_input = getProp(process, kAudioProcessPropertyIsRunningInput, running_in) && running_in != 0;
        activity.running_output =
            getProp(process, kAudioProcessPropertyIsRunningOutput, running_out) && running_out != 0;
        if (!activity.running_input || !activity.running_output) continue;

        const auto inputs = getObjectList(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput);
        activity.has_input_device = !inputs.empty();
        if (!activity.has_input_device) continue;

        const auto outputs = getObjectList(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput);
        activity.outputs_to_target = std::find(outputs.begin(), outputs.end(), device) != outputs.end();
        activity.target_in_input_scope = std::find(inputs.begin(), inputs.end(), device) != inputs.end();

        if (eq_process_is_duplex_voice_candidate(&activity)) {
            candidates.push_back(activity.process_object_id);
        }
    }

    std::sort(candidates.begin(), candidates.end());
    candidates.erase(std::unique(candidates.begin(), candidates.end()), candidates.end());
    if (candidates.size() > EQ_MAX_EXCLUDED_VOICE_PROCESSES) {
        candidates.resize(EQ_MAX_EXCLUDED_VOICE_PROCESSES);
    }
    return candidates;
}

bool otherProcessPlaysTo(AudioObjectID device, const uint32_t* excluded_ids = nullptr, size_t excluded_count = 0) {
    const AudioObjectID self = translateOwnProcess();
    for (AudioObjectID process : getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList)) {
        UInt32 running = 0;
        if (process == self || isExcludedProcess(process, excluded_ids, excluded_count)) continue;
        if (!getProp(process, kAudioProcessPropertyIsRunningOutput, running) || !running) continue;
        const auto outputs = getObjectList(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput);
        if (std::find(outputs.begin(), outputs.end(), device) != outputs.end()) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Real-time IO (strictly [[clang::nonblocking]])

struct IOContext {
    DspKernel* dsp = nullptr;
    std::atomic<uint64_t> callbacks{0};
    std::atomic<uint64_t> nonzero_callbacks{0};
    std::atomic<uint64_t> last_signal_callback{0};
    std::atomic<uint64_t> abrupt_zero_dropouts{0};
    uint32_t tap_buffer = 0;  // index of the first tap AudioBuffer in inInputData
    float scratch_in_l[kScratchFrames];
    float scratch_in_r[kScratchFrames];
    float scratch_out_l[kScratchFrames];
    float scratch_out_r[kScratchFrames];
};

static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<bool>::is_always_lock_free);

struct Channel {
    float* data = nullptr;
    uint32_t stride = 0;
    uint32_t frames = 0;
};

Channel channelAt(const AudioBuffer& buffer, uint32_t channel) noexcept [[clang::nonblocking]] {
    const uint32_t stride = buffer.mNumberChannels;
    if (!buffer.mData || stride == 0 || channel >= stride) return {};
    const uint32_t frames = (buffer.mDataByteSize / static_cast<uint32_t>(sizeof(float))) / stride;
    return {static_cast<float*>(buffer.mData) + channel, stride, frames};
}

uint32_t countChannels(const AudioBufferList* list, uint32_t first) noexcept [[clang::nonblocking]] {
    if (!list || first >= list->mNumberBuffers) return 0;
    uint32_t total = 0;
    for (UInt32 b = first; b < list->mNumberBuffers; ++b) total += list->mBuffers[b].mNumberChannels;
    return total;
}

Channel channelInList(const AudioBufferList* list, uint32_t first, uint32_t index) noexcept [[clang::nonblocking]] {
    if (!list || first >= list->mNumberBuffers) return {};
    uint32_t remaining = index;
    for (UInt32 b = first; b < list->mNumberBuffers; ++b) {
        const AudioBuffer& buffer = list->mBuffers[b];
        if (remaining < buffer.mNumberChannels) return channelAt(buffer, remaining);
        remaining -= buffer.mNumberChannels;
    }
    return {};
}

OSStatus ioProc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList* input, const AudioTimeStamp*,
                AudioBufferList* output, const AudioTimeStamp*, void* client) noexcept [[clang::nonblocking]] {
    auto* context = static_cast<IOContext*>(client);
    const uint64_t cb = context->callbacks.fetch_add(1, std::memory_order_relaxed) + 1;
    if (!output) return noErr;

    // Silence everything first: unmatched extra channels and any early return stay clean.
    for (UInt32 i = 0; i < output->mNumberBuffers; ++i) {
        AudioBuffer& buffer = output->mBuffers[i];
        if (buffer.mData) __builtin_memset(buffer.mData, 0, buffer.mDataByteSize);
    }

    const uint32_t in_channels = countChannels(input, context->tap_buffer);
    const uint32_t out_channels = countChannels(output, 0);
    if (in_channels == 0 || out_channels == 0) return noErr;

    const Channel in_l = channelInList(input, context->tap_buffer, 0);
    const Channel raw_in_r = in_channels >= 2 ? channelInList(input, context->tap_buffer, 1) : Channel{};
    const Channel in_r = raw_in_r.data ? raw_in_r : in_l;
    const Channel out_l = channelInList(output, 0, 0);
    const Channel out_r = out_channels >= 2 ? channelInList(output, 0, 1) : Channel{};
    if (!in_l.data || !out_l.data) return noErr;

    uint32_t frames = in_l.frames < in_r.frames ? in_l.frames : in_r.frames;
    if (out_l.frames < frames) frames = out_l.frames;
    if (out_r.data && out_r.frames < frames) frames = out_r.frames;
    if (frames == 0) return noErr;

    float in_peak_abs = 0.0f;
    uint32_t abrupt_zero_dropouts = 0;

    const bool in_interleaved = in_l.stride == 2 && in_r.data == in_l.data + 1;
    const bool out_interleaved = out_l.stride == 2 && out_r.data == out_l.data + 1;
    const bool in_planar = in_l.stride == 1 && in_r.stride == 1;
    const bool out_planar = out_r.data && out_l.stride == 1 && out_r.stride == 1;

    if (in_interleaved && out_interleaved) {
        const EqDspBlockStats stats = context->dsp->processInterleaved(in_l.data, out_l.data, frames);
        in_peak_abs = stats.input_peak;
        abrupt_zero_dropouts = stats.abrupt_zero_dropouts;
    } else if (in_planar && out_planar) {
        const EqDspBlockStats stats =
            context->dsp->processPlanar(in_l.data, in_r.data, out_l.data, out_r.data, frames);
        in_peak_abs = stats.input_peak;
        abrupt_zero_dropouts = stats.abrupt_zero_dropouts;
    } else {
        // Mixed layouts, multichannel interleaved output, or a mono device.
        for (uint32_t done = 0; done < frames;) {
            const uint32_t remaining = frames - done;
            const uint32_t chunk = remaining < kScratchFrames ? remaining : kScratchFrames;
            for (uint32_t i = 0; i < chunk; ++i) {
                context->scratch_in_l[i] = in_l.data[(done + i) * in_l.stride];
                context->scratch_in_r[i] = in_r.data[(done + i) * in_r.stride];
            }
            const EqDspBlockStats stats = context->dsp->processPlanar(
                context->scratch_in_l, context->scratch_in_r, context->scratch_out_l, context->scratch_out_r, chunk);
            in_peak_abs = __builtin_fmaxf(in_peak_abs, stats.input_peak);
            abrupt_zero_dropouts += stats.abrupt_zero_dropouts;
            for (uint32_t i = 0; i < chunk; ++i) {
                if (out_r.data) {
                    out_l.data[(done + i) * out_l.stride] = context->scratch_out_l[i];
                    out_r.data[(done + i) * out_r.stride] = context->scratch_out_r[i];
                } else {
                    out_l.data[(done + i) * out_l.stride] =
                        0.5f * (context->scratch_out_l[i] + context->scratch_out_r[i]);
                }
            }
            done += chunk;
        }
    }

    // Copy matching extra channels (3+) dry so multichannel DACs pass surround/aux cleanly.
    const uint32_t shared_channels = in_channels < out_channels ? in_channels : out_channels;
    for (uint32_t ch = 2; ch < shared_channels; ++ch) {
        const Channel src = channelInList(input, context->tap_buffer, ch);
        const Channel dst = channelInList(output, 0, ch);
        if (!src.data || !dst.data) continue;
        uint32_t copy_frames = frames;
        if (src.frames < copy_frames) copy_frames = src.frames;
        if (dst.frames < copy_frames) copy_frames = dst.frames;
        if (copy_frames == 0) continue;

        for (uint32_t i = 0; i < copy_frames; ++i) {
            const float sample = src.data[i * src.stride];
            const float clean = __builtin_isfinite(sample) ? sample : 0.0f;
            dst.data[i * dst.stride] = clean;
            in_peak_abs = __builtin_fmaxf(in_peak_abs, __builtin_fabsf(clean));
        }
    }

    if (abrupt_zero_dropouts > 0) {
        context->abrupt_zero_dropouts.fetch_add(abrupt_zero_dropouts, std::memory_order_relaxed);
    }

    if (in_peak_abs > 0.0f) {
        context->nonzero_callbacks.fetch_add(1, std::memory_order_relaxed);
        context->last_signal_callback.store(cb, std::memory_order_relaxed);
    }
    return noErr;
}

// Only used to make coreaudiod publish our process object.
OSStatus idleProc(AudioObjectID, const AudioTimeStamp*, const AudioBufferList*, const AudioTimeStamp*,
                  AudioBufferList*, const AudioTimeStamp*, void*) noexcept [[clang::nonblocking]] {
    return noErr;
}

// Engine lifecycle. Every state except Idle means the client wants audio running.
enum class Phase { Idle, Live, Pending, Failed, Blocked, Asleep };

struct BuildResult {
    Phase phase;
    EqEngineStatus status;
    std::string message;
};

BuildResult failure(std::string message, Phase phase = Phase::Failed) {
    return {phase, EQ_STATUS_ERROR, std::move(message)};
}

BuildResult osFailure(const char* what, OSStatus status) {
    if (status == kAudioDevicePermissionsError || status == kAudioHardwareIllegalOperationError) {
        return {Phase::Blocked, EQ_STATUS_NO_PERMISSION,
                std::string(what) + " was refused (" + describeStatus(status) +
                    "). Allow ContourEQ under System Settings > Privacy & Security > Screen & System Audio Recording."};
    }
    return failure(std::string(what) + " failed: " + describeStatus(status));
}

dispatch_time_t afterMs(int64_t milliseconds) {
    return dispatch_time(DISPATCH_TIME_NOW, milliseconds * static_cast<int64_t>(NSEC_PER_MSEC));
}

}  // namespace

// ---------------------------------------------------------------------------

struct EqEngine {
    // Lets queued blocks outlive the engine safely. Only touched on the control queue.
    struct Liveness {
        EqEngine* engine;
    };

    dispatch_queue_t control;
    dispatch_queue_t notify;
    std::shared_ptr<Liveness> live;
    std::shared_ptr<std::atomic<bool>> destroyed = std::make_shared<std::atomic<bool>>(false);

    // Guards the non-real-time side of the DSP kernel.
    mutable std::mutex dsp_mutex;
    mutable DspKernel dsp{DspKernel::kDefaultSampleRate};
    EqParams params = eq_params_default_flat();
    mutable std::chrono::steady_clock::time_point peaks_read_at{};
    mutable float input_peak = DspKernel::kMeterFloorDbfs;
    mutable float output_peak = DspKernel::kMeterFloorDbfs;
    mutable bool clipped = false;

    mutable std::mutex metrics_mutex;
    EqMetrics snapshot{};
    IOContext io;

    // Everything below belongs to the control queue.
    Phase phase = Phase::Idle;
    uint32_t target_frames = kDefaultBufferFrames;
    uint32_t effective_frames = kDefaultBufferFrames;

    AudioObjectID tap = kAudioObjectUnknown;
    AudioObjectID aggregate = kAudioObjectUnknown;
    AudioDeviceIOProcID proc = nullptr;
    AudioObjectID target = kAudioObjectUnknown;
    NSString* target_uid = nil;
    uint32_t target_transport = 0;
    size_t tap_stream_index = 0;
    NSString* notified_uid = nil;
    double built_rate = 0.0;

    struct ObservedProcess {
        AudioObjectID object_id = kAudioObjectUnknown;
        AudioObjectPropertyListenerBlock in_running = nil;
        AudioObjectPropertyListenerBlock out_running = nil;
        AudioObjectPropertyListenerBlock in_devices = nil;
        AudioObjectPropertyListenerBlock out_devices = nil;
    };

    AudioObjectPropertyListenerBlock default_listener = nil;
    AudioObjectPropertyListenerBlock restart_listener = nil;
    AudioObjectPropertyListenerBlock process_list_listener = nil;
    std::vector<ObservedProcess> observed_processes;
    AudioObjectPropertyListenerBlock rate_listener = nil;
    AudioObjectID rate_listener_device = kAudioObjectUnknown;
    AudioObjectPropertyListenerBlock alive_listener = nil;
    AudioObjectID alive_listener_device = kAudioObjectUnknown;
    AudioObjectPropertyListenerBlock overload_listener = nil;
    AudioObjectID overload_listener_device = kAudioObjectUnknown;
    AudioObjectPropertyListenerBlock buffer_listener = nil;
    AudioObjectID buffer_listener_device = kAudioObjectUnknown;
    id sleep_observer = nil;
    id wake_observer = nil;
    dispatch_source_t watchdog = nil;
    dispatch_source_t overload_source = nil;

    uint64_t audio_session = 0;
    std::shared_ptr<std::atomic<uint64_t>> overload_session = std::make_shared<std::atomic<uint64_t>>(0);

    uint64_t rebuild_generation = 0;
    uint64_t device_generation = 0;
    uint64_t rate_generation = 0;
    uint64_t overload_generation = 0;
    uint64_t overload_watch_generation = 0;
    uint64_t alive_generation = 0;
    uint64_t voice_generation = 0;
    bool voice_enter_pending = false;
    AudioObjectID voice_exclusion_target = kAudioObjectUnknown;
    EqVoiceExclusionPolicy voice_exclusion{};
    // The description the live tap was created with, kept so exclusion changes can be written
    // back through kAudioTapPropertyDescription without tearing the tap down.
    CATapDescription* tap_description = nil;
    AudioObjectID tap_self = kAudioObjectUnknown;
    bool tap_in_place_rejected = false;
    bool overload_pending = false;
    EqOverloadPolicy overload_policy{};
    EqOverloadBackoff overload_backoff{};
    EqOverloadBurst overload_burst{};
    EqSilentTapPolicy silent_policy{};
    EqTapDesyncPolicy desync_policy{};
    EqOverloadWatchPolicy overload_watch{};
    int64_t last_teardown_ms = 0;
    std::atomic<uint64_t> session_start_nonzero_atomic{0};

    struct Health {
        uint64_t callbacks = 0;
        uint64_t session_start_nonzero = 0;
        uint64_t session_start_dropouts = 0;
        int stalled_ticks = 0;
    } health;

    struct Backoff {
        int stall_limit = kStallTicks;
        int retry_limit = 1;
        int retry_ticks = 0;
    } backoff;

    EqDeviceChangeCallback device_callback = nullptr;
    void* device_context = nullptr;
    EqStatusChangeCallback status_callback = nullptr;
    void* status_context = nullptr;
    EqEngineEventCallback event_callback = nullptr;
    void* event_context = nullptr;

    static inline char control_key = 0;
    static inline char notify_key = 0;

    EqEngine() {
        dispatch_queue_attr_t attr =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        control = dispatch_queue_create("com.nodelike.contoureq.engine.control", attr);
        notify = dispatch_queue_create("com.nodelike.contoureq.engine.notify", attr);
        dispatch_queue_set_specific(control, &control_key, this, nullptr);
        dispatch_queue_set_specific(notify, &notify_key, this, nullptr);
        live = std::make_shared<Liveness>(Liveness{this});
        io.dsp = &dsp;
        dsp.setParams(params);
        snapshot.status = EQ_STATUS_STOPPED;
        snapshot.input_peak_dbfs = DspKernel::kMeterFloorDbfs;
        snapshot.output_peak_dbfs = DspKernel::kMeterFloorDbfs;
        std::fill_n(snapshot.band_levels_dbfs, EQ_NUM_BANDS, DspKernel::kMeterFloorDbfs);
    }

    void onControl(dispatch_block_t block) {
        if (dispatch_get_specific(&control_key) == this) {
            block();
        } else {
            dispatch_sync(control, block);
        }
    }

    template <typename Fn>
    void withMetrics(Fn&& fn) {
        std::lock_guard<std::mutex> lock(metrics_mutex);
        fn(snapshot);
    }

    void scheduleAfter(int64_t delay_ms, uint64_t& counter, void (^action)(EqEngine*)) {
        const uint64_t generation = ++counter;
        const auto token = live;
        uint64_t* counter_ptr = &counter;
        dispatch_after(afterMs(delay_ms), control, ^{
            EqEngine* engine = token->engine;
            if (engine && generation == *counter_ptr) {
                @autoreleasepool {
                    action(engine);
                }
            }
        });
    }

    // ---- status & callbacks ------------------------------------------------

    void setStatus(EqEngineStatus status, const std::string& message) {
        withMetrics([&](EqMetrics& m) {
            m.status = status;
            if (status == EQ_STATUS_ERROR || status == EQ_STATUS_NO_PERMISSION) {
                std::snprintf(m.last_error, sizeof(m.last_error), "%s", message.c_str());
            } else if (status == EQ_STATUS_RUNNING || status == EQ_STATUS_STOPPED) {
                m.last_error[0] = '\0';
            }
        });
        emitStatus(status, message);
    }

    void emitStatus(EqEngineStatus status, const std::string& message) {
        if (!status_callback) return;
        const EqStatusChangeCallback callback = status_callback;
        void* context = status_context;
        const std::string text = message;
        const auto cancelled = destroyed;
        dispatch_async(notify, ^{
            if (!cancelled->load(std::memory_order_acquire)) callback(status, text.c_str(), context);
        });
    }

    void emitEvent(EqEngineEventKind kind, const std::string& detail) {
        if (!event_callback) return;
        EqEngineEvent event{};
        event.timestamp_ms = unixNowMs();
        event.kind = kind;
        withMetrics([&](const EqMetrics& m) {
            event.status = m.status;
            event.buffer_frames = m.buffer_frames ? m.buffer_frames : effective_frames;
            event.latency_ms = m.estimated_total_latency_ms;
            event.overload_count = m.overload_count;
            event.recovery_count = m.recovery_count;
            std::memcpy(event.device_uid, m.active_device_uid, sizeof(event.device_uid));
        });
        if (event.device_uid[0] == '\0' && target_uid) {
            copyString(target_uid, event.device_uid, sizeof(event.device_uid));
        }
        std::snprintf(event.detail, sizeof(event.detail), "%s", detail.c_str());

        const EqEngineEventCallback callback = event_callback;
        void* context = event_context;
        const auto cancelled = destroyed;
        dispatch_async(notify, ^{
            if (!cancelled->load(std::memory_order_acquire)) callback(&event, context);
        });
    }

    // Synchronously notifies client of a new default output UID and lets it supply the device's
    // EQ parameters before DSP reset and AudioDeviceStart, preventing any wrong-EQ transient.
    void resolveDeviceChange(const EqDeviceInfo& device, NSString* output_uid) {
        if (notified_uid && [notified_uid isEqualToString:output_uid]) return;
        notified_uid = output_uid;
        emitEvent(EQ_EVENT_DEVICE_CHANGED, std::string(device.name) + " (" + transportFourCC(device.transport_type) + ")");
        if (!device_callback || destroyed->load(std::memory_order_acquire)) return;

        EqParams resolved{};
        {
            std::lock_guard<std::mutex> lock(dsp_mutex);
            resolved = params;
        }
        if (device_callback(&device, &resolved, device_context)) {
            std::lock_guard<std::mutex> lock(dsp_mutex);
            params = resolved;
            dsp.setParams(params);
        }
    }

    // ---- audio objects -----------------------------------------------------

    // Never tap ourselves: without our own process object there is no safe exclusion list.
    AudioObjectID ownProcessObject(AudioObjectID output) {
        AudioObjectID process = translateOwnProcess();
        if (process != kAudioObjectUnknown) return process;

        AudioDeviceIOProcID registration = nullptr;
        const OSStatus created = AudioDeviceCreateIOProcID(output, idleProc, nullptr, &registration);
        for (int attempt = 0; attempt < 50 && process == kAudioObjectUnknown &&
                              !destroyed->load(std::memory_order_acquire);
             ++attempt) {
            usleep(10000);
            process = translateOwnProcess();
        }
        if (created == noErr && registration) AudioDeviceDestroyIOProcID(output, registration);
        return process;
    }

    BuildResult buildAudio() {
        EqDeviceInfo device{};
        const AudioObjectID output = defaultOutputDevice();
        if (output == kAudioObjectUnknown || !fillDeviceInfo(output, device)) {
            return failure("No usable default output device", Phase::Blocked);
        }
        NSString* output_uid = [NSString stringWithUTF8String:device.uid];
        if (!output_uid || output_uid.length == 0) {
            return failure("Default output device has an unreadable UID", Phase::Blocked);
        }
        target = output;
        target_uid = output_uid;
        target_transport = device.transport_type;
        withMetrics([&](EqMetrics& m) {
            std::memcpy(m.active_device_uid, device.uid, sizeof(m.active_device_uid));
            std::memcpy(m.active_device_name, device.name, sizeof(m.active_device_name));
        });

        // Resolve and install the target device's profile synchronously before tap/IO starts.
        resolveDeviceChange(device, output_uid);

        const AudioObjectID self = ownProcessObject(output);
        if (self == kAudioObjectUnknown) {
            return failure("Core Audio has no process object for ContourEQ; refusing to create a tap that includes itself");
        }

        syncProcessListeners();

        const std::vector<uint32_t> previous_applied(
            voice_exclusion.applied_ids, voice_exclusion.applied_ids + voice_exclusion.applied_count);
        if (voice_exclusion_target != output) {
            eq_voice_exclusion_reset(&voice_exclusion);
            voice_exclusion_target = output;
        }

        const std::vector<uint32_t> applied_voice = composeAppliedVoice(output, self);

        CATapDescription* description = [[CATapDescription alloc] initExcludingProcesses:tapExclusionList(self, applied_voice)
                                                                           andDeviceUID:output_uid
                                                                             withStream:0];
        description.name = @"ContourEQ Process Tap";
        description.muteBehavior = CATapMutedWhenTapped;
        description.privateTap = YES;

        OSStatus status = AudioHardwareCreateProcessTap(description, &tap);
        if (status != noErr || tap == kAudioObjectUnknown) {
            tap = kAudioObjectUnknown;
            return osFailure("Creating the process tap", status);
        }
        tap_description = description;
        tap_self = self;
        tap_in_place_rejected = false;

        NSDictionary* composition = @{
            @(kAudioAggregateDeviceUIDKey) : [kAggregateUIDPrefix stringByAppendingString:NSUUID.UUID.UUIDString],
            @(kAudioAggregateDeviceNameKey) : @"ContourEQ Private Aggregate",
            @(kAudioAggregateDeviceIsPrivateKey) : @YES,
            @(kAudioAggregateDeviceIsStackedKey) : @NO,
            @(kAudioAggregateDeviceMainSubDeviceKey) : output_uid,
            @(kAudioAggregateDeviceClockDeviceKey) : output_uid,
            @(kAudioAggregateDeviceSubDeviceListKey) : @[ @{@(kAudioSubDeviceUIDKey) : output_uid} ],
            // The tap runs on the output device's own clock; drift compensation would resample and add latency.
            @(kAudioAggregateDeviceTapListKey) : @[ @{
                @(kAudioSubTapUIDKey) : description.UUID.UUIDString,
                @(kAudioSubTapDriftCompensationKey) : @NO
            } ],
            @(kAudioAggregateDeviceTapAutoStartKey) : @YES,
        };
        status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)composition, &aggregate);
        if (status != noErr || aggregate == kAudioObjectUnknown) {
            aggregate = kAudioObjectUnknown;
            return osFailure("Creating the private aggregate device", status);
        }

        // The aggregate publishes its streams asynchronously. Sub-device inputs come first,
        // tap streams are appended after them.
        const size_t hardware_input_streams =
            getObjectList(output, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).size();
        const uint32_t hardware_input_buffers = streamShape(output, kAudioObjectPropertyScopeInput).buffers;
        size_t input_streams = 0;
        bool streams_ready = false;
        for (int attempt = 0; attempt < 400 && !destroyed->load(std::memory_order_acquire); ++attempt) {
            input_streams = getObjectList(aggregate, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).size();
            if (input_streams > hardware_input_streams &&
                streamShape(aggregate, kAudioObjectPropertyScopeInput).buffers > hardware_input_buffers &&
                streamShape(aggregate, kAudioObjectPropertyScopeOutput).channels > 0) {
                streams_ready = true;
                break;
            }
            usleep(5000);
        }
        if (!streams_ready) {
            return failure("The aggregate device did not publish its tap and output streams");
        }

        tap_stream_index = hardware_input_streams;
        setBufferSize();

        double rate = 0.0;
        if (!getProp(aggregate, kAudioDevicePropertyNominalSampleRate, rate) || rate <= 0.0) {
            rate = device.sample_rate > 0.0 ? device.sample_rate : DspKernel::kDefaultSampleRate;
        }
        double current_output_rate = 0.0;
        if (!getProp(output, kAudioDevicePropertyNominalSampleRate, current_output_rate) || current_output_rate <= 0.0) {
            current_output_rate = device.sample_rate > 0.0 ? device.sample_rate : rate;
        }
        built_rate = current_output_rate;
        {
            std::lock_guard<std::mutex> lock(dsp_mutex);
            dsp.reset(rate);
            dsp.setParams(params);
            peaks_read_at = {};
            input_peak = DspKernel::kMeterFloorDbfs;
            output_peak = DspKernel::kMeterFloorDbfs;
            clipped = false;
        }

        io.tap_buffer = hardware_input_buffers;
        const uint64_t session_start_cb = io.callbacks.load(std::memory_order_relaxed);
        const uint64_t session_start_nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const uint64_t session_start_dropouts = io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
        session_start_nonzero_atomic.store(session_start_nz, std::memory_order_relaxed);

        status = AudioDeviceCreateIOProcID(aggregate, ioProc, &io, &proc);
        if (status != noErr || !proc) {
            proc = nullptr;
            return osFailure("Registering the IOProc", status);
        }
        if (hardware_input_streams > 0) disableHardwareInputs(input_streams, hardware_input_streams);
        ++audio_session;
        overload_session->store(0, std::memory_order_release);
        addRateListener(output);
        addAliveListener(output);
        addOverloadListener(aggregate, audio_session);
        addBufferSizeListener(aggregate);

        status = AudioDeviceStart(aggregate, proc);
        if (status != noErr) return osFailure("Starting the aggregate device", status);

        updateLatency(rate);
        health = {
            .callbacks = session_start_cb,
            .session_start_nonzero = session_start_nz,
            .session_start_dropouts = session_start_dropouts,
            .stalled_ticks = 0,
        };

        const std::string voice_summary = publishVoiceExclusion(output, self, applied_voice, previous_applied);

        uint32_t actual_frames = effective_frames;
        double total_latency_ms = 0.0;
        withMetrics([&](const EqMetrics& m) {
            actual_frames = m.buffer_frames;
            total_latency_ms = m.estimated_total_latency_ms;
        });
        const std::string transport = transportFourCC(device.transport_type);
        os_log_info(
            engineLog(),
            "Tap live: device=%{public}s uid=%{public}s transport=%{public}s rate=%{public}.0f "
            "buffer(req=%{public}u eff=%{public}u actual=%{public}u) tap=%{public}u agg=%{public}u "
            "total_latency=%{public}.2fms excluded_voice=%{public}u (%{public}s)",
            device.name, device.uid, transport.c_str(), rate, target_frames, effective_frames, actual_frames,
            static_cast<unsigned int>(tap), static_cast<unsigned int>(aggregate), total_latency_ms,
            static_cast<unsigned int>(applied_voice.size()),
            voice_summary.empty() ? "none" : voice_summary.c_str());
        return {Phase::Live, EQ_STATUS_RUNNING, std::string("Running on ") + device.name};
    }

    void setBufferSize() {
        uint32_t min_frames = 0;
        uint32_t max_frames = 0;
        AudioValueRange range{};
        if (getProp(aggregate, kAudioDevicePropertyBufferFrameSizeRange, range) &&
            std::isfinite(range.mMaximum) && range.mMaximum > 0.0) {
            const double max_clamped = std::min(range.mMaximum, static_cast<double>(UINT32_MAX));
            const double min_clamped =
                std::isfinite(range.mMinimum) ? std::clamp(range.mMinimum, 0.0, max_clamped) : 0.0;
            min_frames = static_cast<uint32_t>(std::ceil(min_clamped));
            max_frames = static_cast<uint32_t>(std::floor(max_clamped));
        }
        const UInt32 frames =
            eq_engine_effective_buffer_frames(target_frames, target_transport, min_frames, max_frames);
        effective_frames = frames;
        setProp(aggregate, kAudioDevicePropertyBufferFrameSize, frames);
    }

    // Keeps the output device's own microphone streams closed.
    void disableHardwareInputs(size_t total, size_t hardware) {
        const size_t size = offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + total * sizeof(UInt32);
        std::vector<std::max_align_t> storage(size / sizeof(std::max_align_t) + 1);
        auto* usage = reinterpret_cast<AudioHardwareIOProcStreamUsage*>(storage.data());
        usage->mIOProc = reinterpret_cast<void*>(proc);
        usage->mNumberStreams = static_cast<UInt32>(total);
        for (size_t i = 0; i < total; ++i) usage->mStreamIsOn[i] = i >= hardware ? 1 : 0;
        const auto addr = propAddress(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput);
        const OSStatus status =
            AudioObjectSetPropertyData(aggregate, &addr, 0, nullptr, static_cast<UInt32>(size), usage);
        if (status != noErr) {
            os_log_error(engineLog(), "Could not disable hardware input streams: %{public}d", static_cast<int>(status));
        }
    }

    void updateLatency(double rate) {
        UInt32 frames = 0;
        if (!getProp(aggregate, kAudioDevicePropertyBufferFrameSize, frames) || frames == 0) {
            frames = effective_frames ? effective_frames : target_frames;
        }

        EqLatencyInput input{};
        input.sample_rate = rate;
        input.buffer_frames = frames;

        UInt32 value = 0;
        if (getProp(target, kAudioDevicePropertyLatency, value, kAudioObjectPropertyScopeOutput)) {
            input.output_device_latency = value;
        }
        if (getProp(target, kAudioDevicePropertySafetyOffset, value, kAudioObjectPropertyScopeOutput)) {
            input.output_safety_offset = value;
        }
        const auto output_streams = getObjectList(target, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput);
        if (!output_streams.empty() && getProp(output_streams.front(), kAudioStreamPropertyLatency, value)) {
            input.output_stream_latency = value;
        }
        if (getProp(target, kAudioDevicePropertyLatency, value, kAudioObjectPropertyScopeInput)) {
            input.target_input_latency = value;
        }
        if (getProp(aggregate, kAudioDevicePropertyLatency, value, kAudioObjectPropertyScopeInput)) {
            input.aggregate_input_latency = value;
        }
        if (getProp(aggregate, kAudioDevicePropertySafetyOffset, value, kAudioObjectPropertyScopeInput)) {
            input.aggregate_input_safety_offset = value;
        }
        const auto input_streams = getObjectList(aggregate, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
        if (tap_stream_index < input_streams.size() &&
            getProp(input_streams[tap_stream_index], kAudioStreamPropertyLatency, value)) {
            input.tap_stream_latency = value;
        }

        const EqLatencyEstimate estimate = eq_engine_compute_latency(&input);

        withMetrics([&](EqMetrics& m) {
            m.sample_rate = rate;
            m.buffer_frames = frames;
            m.output_latency_ms = estimate.output_latency_ms;
            m.estimated_total_latency_ms = estimate.estimated_total_latency_ms;
        });
    }

    bool hasActiveAudio() const {
        return proc != nullptr || aggregate != kAudioObjectUnknown || tap != kAudioObjectUnknown;
    }

    // Idempotent. Order matters: stop IO (unmutes other processes), then destroy outward.
    void teardownAudio() {
        const bool had_audio = hasActiveAudio();
        const AudioObjectID old_tap = tap;
        const AudioObjectID old_aggregate = aggregate;
        ++rate_generation;
        ++overload_generation;
        ++overload_watch_generation;
        ++alive_generation;
        ++voice_generation;
        voice_enter_pending = false;
        ++audio_session;
        overload_pending = false;
        eq_overload_policy_cancel_pending(&overload_policy);
        eq_overload_watch_disarm(&overload_watch);
        removeRateListener();
        removeAliveListener();
        removeOverloadListener();
        removeBufferSizeListener();
        if (proc && aggregate != kAudioObjectUnknown) {
            AudioDeviceStop(aggregate, proc);
            AudioDeviceDestroyIOProcID(aggregate, proc);
        }
        overload_session->store(0, std::memory_order_release);
        proc = nullptr;
        if (aggregate != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(aggregate);
        aggregate = kAudioObjectUnknown;
        if (tap != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(tap);
        tap = kAudioObjectUnknown;
        tap_description = nil;
        tap_self = kAudioObjectUnknown;
        tap_in_place_rejected = false;
        target = kAudioObjectUnknown;
        target_uid = nil;
        target_transport = 0;
        effective_frames = target_frames;
        tap_stream_index = 0;
        built_rate = 0.0;
        if (had_audio) {
            last_teardown_ms = monotonicNowMs();
            os_log_info(engineLog(), "Tap torn down: tap=%{public}u agg=%{public}u",
                        static_cast<unsigned int>(old_tap), static_cast<unsigned int>(old_aggregate));
        }
    }

    // ---- lifecycle ---------------------------------------------------------

    void buildAndPublish(bool is_rebuild = false, const std::string& reason = "") {
        teardownAudio();
        const BuildResult result = buildAudio();
        if (result.phase != Phase::Live) teardownAudio();
        phase = result.phase;
        if (phase == Phase::Live) {
            backoff.retry_limit = 1;
            eq_silent_tap_on_session_live(&silent_policy);
            eq_tap_desync_on_session_live(&desync_policy, health.callbacks, health.session_start_nonzero,
                                          health.session_start_dropouts);
            eq_overload_watch_on_session_live(&overload_watch, health.callbacks, health.session_start_nonzero,
                                              health.session_start_dropouts);
        }
        backoff.retry_ticks = 0;
        setStatus(result.status, result.message);
        if (phase == Phase::Live) {
            const std::string detail =
                is_rebuild && !reason.empty() ? (result.message + " (" + reason + ")") : result.message;
            emitEvent(is_rebuild ? EQ_EVENT_REBUILD_COMPLETED : EQ_EVENT_STARTED, detail);
        } else {
            os_log_error(engineLog(), "Tap build failed (%{public}s): %{public}s",
                         reason.empty() ? "build" : reason.c_str(), result.message.c_str());
            emitEvent(EQ_EVENT_ERROR, result.message);
        }
    }

    enum class SilentVerifyMode {
        IfRecentSignal, // arm post-rebuild silent-tap check when recent audio was flowing
        ForceArm,       // always arm/preserve silent-tap check (post-overload / silent-tap retry)
        Suppress        // never arm silent-tap check (one-shot unverified mid-session silence rebuild)
    };

    void rebuild(const std::string& reason, int64_t settle_ms = EQ_REBUILD_SETTLE_MS,
                 SilentVerifyMode verify_mode = SilentVerifyMode::IfRecentSignal) {
        if (phase == Phase::Idle || phase == Phase::Asleep) return;
        ++rebuild_generation;
        const bool had_audio = hasActiveAudio();
        const bool preserve_expect_signal = (verify_mode == SilentVerifyMode::ForceArm);
        if (had_audio) {
            const uint64_t cb = io.callbacks.load(std::memory_order_relaxed);
            const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
            const uint64_t session_nz = nz >= health.session_start_nonzero ? (nz - health.session_start_nonzero) : 0;
            if (session_nz > 0) silent_policy.ever_had_signal = true;
            const uint64_t last_sig = io.last_signal_callback.load(std::memory_order_relaxed);
            const uint32_t frames = effective_frames ? effective_frames : target_frames;
            const bool had_recent =
                (verify_mode == SilentVerifyMode::Suppress)
                    ? false
                    : eq_tap_has_recent_signal(cb, session_nz, last_sig, built_rate, frames);
            eq_silent_tap_prepare_rebuild(&silent_policy, had_recent, preserve_expect_signal);

            teardownAudio();
            phase = Phase::Pending;
            setStatus(EQ_STATUS_RECOVERING, reason);

            const int64_t delay_ms = settle_ms > 0 ? settle_ms : EQ_REBUILD_SETTLE_MS;
            os_log_info(engineLog(),
                        "Rebuild scheduled (%{public}s): settle=%{public}lldms had_recent_signal=%{public}d "
                        "preserve_expect=%{public}d suppress_expect=%{public}d",
                        reason.c_str(), static_cast<long long>(delay_ms), had_recent ? 1 : 0,
                        preserve_expect_signal ? 1 : 0, verify_mode == SilentVerifyMode::Suppress ? 1 : 0);
            emitEvent(EQ_EVENT_REBUILD_SCHEDULED, reason + " (settle " + std::to_string(delay_ms) + " ms)");

            const std::string why = reason;
            scheduleAfter(delay_ms, rebuild_generation, ^(EqEngine* engine) {
                if (engine->phase == Phase::Idle || engine->phase == Phase::Asleep) return;
                engine->buildAndPublish(true, why);
            });
            return;
        }

        if (verify_mode == SilentVerifyMode::ForceArm) {
            eq_silent_tap_prepare_rebuild(&silent_policy, false, true);
        } else if (verify_mode == SilentVerifyMode::Suppress) {
            eq_silent_tap_prepare_rebuild(&silent_policy, false, false);
        }

        if (last_teardown_ms > 0 && settle_ms > 0) {
            const int64_t elapsed = monotonicNowMs() - last_teardown_ms;
            if (elapsed >= 0 && elapsed < settle_ms) {
                const int64_t remaining = settle_ms - elapsed;
                phase = Phase::Pending;
                setStatus(EQ_STATUS_RECOVERING, reason);
                os_log_info(engineLog(), "Rebuild deferred (%{public}s): remaining_settle=%{public}lldms",
                            reason.c_str(), static_cast<long long>(remaining));
                emitEvent(EQ_EVENT_REBUILD_SCHEDULED, reason + " (settle " + std::to_string(remaining) + " ms)");
                const std::string why = reason;
                scheduleAfter(remaining, rebuild_generation, ^(EqEngine* engine) {
                    if (engine->phase == Phase::Idle || engine->phase == Phase::Asleep) return;
                    engine->buildAndPublish(true, why);
                });
                return;
            }
        }

        setStatus(EQ_STATUS_RECOVERING, reason);
        buildAndPublish(true, reason);
    }

    void scheduleRebuild(int64_t delay_ms, const std::string& reason) {
        phase = Phase::Pending;
        setStatus(EQ_STATUS_RECOVERING, reason);
        os_log_info(engineLog(), "Rebuild scheduled (%{public}s): delay=%{public}lldms", reason.c_str(),
                    static_cast<long long>(delay_ms));
        emitEvent(EQ_EVENT_REBUILD_SCHEDULED, reason + " (delay " + std::to_string(delay_ms) + " ms)");
        const std::string why = reason;
        scheduleAfter(delay_ms, rebuild_generation, ^(EqEngine* engine) {
            if (engine->phase == Phase::Idle || engine->phase == Phase::Asleep) return;
            engine->buildAndPublish(true, why);
        });
    }

    void defaultDeviceChanged() {
        scheduleAfter(kDeviceDebounceMs, device_generation, ^(EqEngine* engine) {
            if (engine->phase == Phase::Idle || engine->phase == Phase::Asleep) return;
            const AudioObjectID device = defaultOutputDevice();
            NSString* uid = getPropString(device, kAudioDevicePropertyDeviceUID);
            const bool same = device == engine->target && uid && [uid isEqualToString:engine->target_uid ?: @""];
            if (same && engine->phase == Phase::Live) return;
            engine->backoff.retry_limit = 1;
            eq_overload_policy_reset(&engine->overload_policy);
            eq_overload_backoff_reset(&engine->overload_backoff);
            eq_overload_burst_reset(&engine->overload_burst);
            eq_silent_tap_reset_attempts(&engine->silent_policy);
            eq_tap_desync_reset(&engine->desync_policy);
            eq_overload_watch_reset(&engine->overload_watch);
            os_log_info(engineLog(), "Default output device changed: new_uid=%{public}s",
                        uid ? uid.UTF8String : "unknown");
            engine->rebuild("Default output device changed");
        });
    }

    void sampleRateChanged() {
        scheduleAfter(kDeviceDebounceMs, rate_generation, ^(EqEngine* engine) {
            if (engine->phase != Phase::Live) return;
            double rate = 0.0;
            if (getProp(engine->target, kAudioDevicePropertyNominalSampleRate, rate) &&
                std::abs(rate - engine->built_rate) > 0.5) {
                os_log_info(engineLog(), "Output sample rate changed: %{public}.0f -> %{public}.0f",
                            engine->built_rate, rate);
                engine->rebuild("Output sample rate changed");
            }
        });
    }

    void deviceAliveChanged() {
        if (phase != Phase::Live) return;
        UInt32 alive = 1;
        if (getProp(target, kAudioDevicePropertyDeviceIsAlive, alive) && alive != 0) return;

        scheduleAfter(kDeviceDebounceMs, alive_generation, ^(EqEngine* engine) {
            if (engine->phase != Phase::Live) return;
            UInt32 still_alive = 1;
            if (getProp(engine->target, kAudioDevicePropertyDeviceIsAlive, still_alive) && still_alive != 0) return;
            engine->backoff.retry_limit = 1;
            eq_overload_policy_reset(&engine->overload_policy);
            eq_overload_backoff_reset(&engine->overload_backoff);
            eq_overload_burst_reset(&engine->overload_burst);
            eq_silent_tap_reset_attempts(&engine->silent_policy);
            eq_tap_desync_reset(&engine->desync_policy);
            eq_overload_watch_reset(&engine->overload_watch);
            engine->withMetrics([](EqMetrics& m) { ++m.recovery_count; });
            os_log(engineLog(), "Output device disconnected: uid=%{public}s",
                   engine->target_uid ? engine->target_uid.UTF8String : "unknown");
            engine->rebuild("Output device disconnected");
        });
    }

    void processorOverloaded(uint64_t merged_count) {
        if (phase != Phase::Live) return;
        if (overload_session->load(std::memory_order_acquire) != audio_session) return;

        const uint64_t events = merged_count > 0 ? merged_count : 1;
        uint64_t total_overloads = 0;
        withMetrics([&](EqMetrics& m) {
            m.overload_count += events;
            total_overloads = m.overload_count;
        });

        const int64_t now_ms = monotonicNowMs();
        const char* uid_cstr = target_uid ? target_uid.UTF8String : "unknown";

        const uint64_t cb = io.callbacks.load(std::memory_order_relaxed);
        const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const uint64_t dropouts = io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
        const uint64_t session_nz =
            nz >= health.session_start_nonzero ? (nz - health.session_start_nonzero) : 0;
        const uint64_t last_sig = io.last_signal_callback.load(std::memory_order_relaxed);
        const uint32_t frames = effective_frames ? effective_frames : target_frames;
        const bool had_recent = eq_tap_has_recent_signal_within_ms(
            cb, session_nz, last_sig, built_rate, frames, EQ_OVERLOAD_RECENT_SIGNAL_MS);

        if (overload_policy.active_debounce_pending || !overload_pending) {
            int64_t active_delay_ms = 0;
            const EqOverloadAction active_action =
                eq_overload_policy_evaluate(&overload_policy, had_recent, now_ms, &active_delay_ms);

            if (active_action == EQ_OVERLOAD_ACTION_COALESCED) {
                os_log_info(
                    engineLog(),
                    "HAL overload on %{public}s coalesced into pending active-playback recovery (total=%{public}llu)",
                    uid_cstr, static_cast<unsigned long long>(total_overloads));
                return;
            }

            if (active_action == EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY) {
                ++overload_watch_generation;
                eq_overload_watch_disarm(&overload_watch);
                eq_overload_burst_reset(&overload_burst);
                overload_pending = true;

                const std::string detail =
                    "Active-playback overload detected; scheduling debounced tap recovery (debounce " +
                    std::to_string(active_delay_ms) + " ms, settle " +
                    std::to_string(EQ_REBUILD_SETTLE_MS) + " ms)";
                os_log_error(engineLog(),
                             "Active-playback HAL overload on %{public}s (total=%{public}llu); "
                             "scheduling debounced recovery in %{public}lldms (settle=%{public}dms)",
                             uid_cstr, static_cast<unsigned long long>(total_overloads),
                             static_cast<long long>(active_delay_ms), static_cast<int>(EQ_REBUILD_SETTLE_MS));
                emitEvent(EQ_EVENT_OVERLOAD_RECOVERY, detail);

                scheduleAfter(active_delay_ms, overload_generation, ^(EqEngine* engine) {
                    eq_overload_policy_cancel_pending(&engine->overload_policy);
                    engine->overload_pending = false;
                    if (engine->phase != Phase::Live) return;
                    eq_overload_burst_reset(&engine->overload_burst);
                    engine->withMetrics([](EqMetrics& m) { ++m.recovery_count; });
                    // Force-arm post-rebuild silent-tap verification so the rebuilt tap is confirmed live.
                    eq_silent_tap_reset_attempts(&engine->silent_policy);
                    eq_silent_tap_prepare_rebuild(&engine->silent_policy, true, false);
                    engine->rebuild("Active-playback audio IO overload", EQ_REBUILD_SETTLE_MS,
                                    SilentVerifyMode::ForceArm);
                });
                return;
            }
        }

        const uint64_t burst_steps = std::min<uint64_t>(events, EQ_OVERLOAD_BURST_THRESHOLD);
        bool burst_triggered = false;
        for (uint64_t i = 0; i < burst_steps; ++i) {
            if (eq_overload_burst_record(&overload_burst, now_ms)) {
                burst_triggered = true;
            }
        }

        if (!burst_triggered) {
            bool watching = false;
            if (!overload_pending) {
                const bool was_armed = overload_watch.armed;
                watching = eq_overload_watch_on_overload(&overload_watch, cb, nz, dropouts, had_recent);
                if (watching && !was_armed) {
                    scheduleOverloadWatchTick();
                }
            }
            os_log_info(engineLog(),
                        "HAL overload blip ignored on %{public}s (window=%{public}u/%{public}u, total=%{public}llu, watching=%{public}d)",
                        uid_cstr, overload_burst.count, static_cast<unsigned int>(EQ_OVERLOAD_BURST_THRESHOLD),
                        static_cast<unsigned long long>(total_overloads), watching ? 1 : 0);
            std::string detail;
            if (had_recent) {
                detail = "Active-playback overload inside " + std::to_string(EQ_OVERLOAD_ACTIVE_COOLDOWN_MS) +
                         " ms cooldown (" + std::to_string(overload_burst.count) + "/" +
                         std::to_string(EQ_OVERLOAD_BURST_THRESHOLD) + " in " +
                         std::to_string(EQ_OVERLOAD_BURST_WINDOW_MS) + " ms window)";
            } else {
                detail = "Overload blip ignored (" + std::to_string(overload_burst.count) + "/" +
                         std::to_string(EQ_OVERLOAD_BURST_THRESHOLD) + " in " +
                         std::to_string(EQ_OVERLOAD_BURST_WINDOW_MS) + " ms window)";
            }
            if (watching) {
                detail += "; watching tap signal";
            }
            emitEvent(EQ_EVENT_OVERLOAD_IGNORED, detail);
            return;
        }

        ++overload_watch_generation;
        eq_overload_watch_disarm(&overload_watch);

        if (overload_pending) {
            os_log(engineLog(),
                   "HAL overload burst on %{public}s while recovery already pending (total=%{public}llu)",
                   uid_cstr, static_cast<unsigned long long>(total_overloads));
            emitEvent(EQ_EVENT_OVERLOAD_BURST, "Overload burst while recovery already pending");
            return;
        }

        overload_pending = true;
        const int64_t delay_ms = eq_overload_backoff_next_delay_ms(&overload_backoff, now_ms);
        os_log_error(engineLog(),
                     "HAL overload burst on %{public}s (total=%{public}llu); scheduling recovery in %{public}lldms",
                     uid_cstr, static_cast<unsigned long long>(total_overloads), static_cast<long long>(delay_ms));
        emitEvent(EQ_EVENT_OVERLOAD_BURST,
                  "Overload burst detected; recovery scheduled in " + std::to_string(delay_ms) + " ms");

        scheduleAfter(delay_ms, overload_generation, ^(EqEngine* engine) {
            engine->overload_pending = false;
            if (engine->phase != Phase::Live) return;
            eq_overload_backoff_record_recovery(&engine->overload_backoff, monotonicNowMs());
            engine->withMetrics([](EqMetrics& m) { ++m.recovery_count; });
            engine->rebuild("Audio IO overload burst", EQ_REBUILD_SETTLE_MS);
        });
    }

    void bufferSizeChanged() {
        if (phase != Phase::Live || aggregate == kAudioObjectUnknown) return;
        double rate = 0.0;
        if (!getProp(aggregate, kAudioDevicePropertyNominalSampleRate, rate) || rate <= 0.0) {
            rate = built_rate > 0.0 ? built_rate : DspKernel::kDefaultSampleRate;
        }
        updateLatency(rate);
    }

    // A restarted coreaudiod has forgotten every object and listener we had.
    void serviceRestarted() {
        if (phase == Phase::Idle) return;
        os_log_error(engineLog(), "Core Audio service restarted; tearing down and rescheduling");
        removeProcessListeners(false);
        removeSystemListeners();
        teardownAudio();
        eq_overload_policy_reset(&overload_policy);
        eq_voice_exclusion_reset(&voice_exclusion);
        eq_tap_desync_reset(&desync_policy);
        eq_overload_watch_reset(&overload_watch);
        voice_exclusion_target = kAudioObjectUnknown;
        clearExcludedVoiceMetrics();
        addSystemListeners();
        syncProcessListeners();
        withMetrics([](EqMetrics& m) { ++m.recovery_count; });
        emitEvent(EQ_EVENT_SERVICE_RESTARTED, "Core Audio service restarted");
        if (phase != Phase::Asleep) scheduleRebuild(kServiceRestartDelayMs, "Core Audio service restarted");
    }

    void willSleep() {
        if (phase == Phase::Idle) return;
        os_log_info(engineLog(), "System going to sleep; releasing tap");
        phase = Phase::Asleep;
        ++rebuild_generation;
        ++voice_generation;
        voice_enter_pending = false;
        teardownAudio();
        eq_overload_policy_reset(&overload_policy);
        eq_voice_exclusion_reset(&voice_exclusion);
        voice_exclusion_target = kAudioObjectUnknown;
        clearExcludedVoiceMetrics();
        setStatus(EQ_STATUS_RECOVERING, "System going to sleep");
        emitEvent(EQ_EVENT_SLEEP, "System going to sleep");
    }

    void didWake() {
        if (phase != Phase::Asleep) return;
        os_log_info(engineLog(), "System woke from sleep; scheduling tap rebuild");
        backoff.retry_limit = 1;
        eq_overload_policy_reset(&overload_policy);
        eq_overload_burst_reset(&overload_burst);
        eq_tap_desync_reset(&desync_policy);
        eq_overload_watch_reset(&overload_watch);
        emitEvent(EQ_EVENT_WAKE, "System woke from sleep");
        scheduleRebuild(kWakeDelayMs, "System woke from sleep");
    }

    void clearExcludedVoiceMetrics() {
        withMetrics([](EqMetrics& m) {
            m.excluded_voice_process_count = 0;
            m.excluded_voice_processes[0] = '\0';
        });
    }

    static NSArray<NSNumber*>* tapExclusionList(AudioObjectID self, const std::vector<uint32_t>& voice) {
        NSMutableArray<NSNumber*>* excluded = [NSMutableArray arrayWithCapacity:1 + voice.size()];
        [excluded addObject:@(self)];
        for (uint32_t voice_id : voice) [excluded addObject:@(voice_id)];
        return excluded;
    }

    // Voice processes to keep out of the tap: those active now plus any the policy still holds
    // (exit hold), limited to processes Core Audio still knows about.
    std::vector<uint32_t> composeAppliedVoice(AudioObjectID output, AudioObjectID self) {
        const auto live_processes =
            getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList);
        std::vector<uint32_t> applied = collectDuplexVoiceProcesses(output, self);
        uint32_t desired_buf[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
        const size_t desired_count =
            eq_voice_exclusion_desired_ids(&voice_exclusion, desired_buf, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
        for (size_t i = 0; i < desired_count; ++i) {
            const AudioObjectID id = static_cast<AudioObjectID>(desired_buf[i]);
            if (id == self || id == kAudioObjectUnknown) continue;
            if (std::find(live_processes.begin(), live_processes.end(), id) != live_processes.end()) {
                applied.push_back(desired_buf[i]);
            }
        }
        std::sort(applied.begin(), applied.end());
        applied.erase(std::unique(applied.begin(), applied.end()), applied.end());
        if (applied.size() > EQ_MAX_EXCLUDED_VOICE_PROCESSES) applied.resize(EQ_MAX_EXCLUDED_VOICE_PROCESSES);
        return applied;
    }

    // Records the exclusion set the tap now carries, publishes it, and re-arms the exit-hold timer.
    std::string publishVoiceExclusion(AudioObjectID output, AudioObjectID self, const std::vector<uint32_t>& applied,
                                      const std::vector<uint32_t>& previous) {
        eq_voice_exclusion_mark_applied(&voice_exclusion, applied.data(), applied.size());
        const std::string summary = formatProcessSummary(applied);
        withMetrics([&](EqMetrics& m) {
            m.excluded_voice_process_count = static_cast<uint32_t>(applied.size());
            std::snprintf(m.excluded_voice_processes, sizeof(m.excluded_voice_processes), "%s", summary.c_str());
        });
        if (applied != previous) {
            emitEvent(EQ_EVENT_VOICE_EXCLUSION_CHANGED,
                      applied.empty() ? "Restored full system tap (no active voice calls)"
                                      : ("Bypassing active voice call directly to hardware: " + summary));
        }
        int64_t hold_check_ms = 0;
        const std::vector<uint32_t> active_now = collectDuplexVoiceProcesses(output, self);
        if (eq_voice_exclusion_evaluate(&voice_exclusion, active_now.data(), active_now.size(), monotonicNowMs(),
                                        &hold_check_ms) == EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD) {
            const int64_t delay_ms = std::max<int64_t>(50, hold_check_ms);
            scheduleAfter(delay_ms, voice_generation, ^(EqEngine* engine) {
                engine->reconcileVoiceExclusions(false);
            });
        }
        return summary;
    }

    // Rewrites the live tap's process list. Returns noErr only if Core Audio accepted the new
    // description and reports it back, so a silent no-op is treated as a rejection.
    OSStatus rewriteTapExclusions(const std::vector<uint32_t>& applied) {
        if (tap == kAudioObjectUnknown || !tap_description) return kAudioHardwareBadObjectError;
        NSArray<NSNumber*>* const wanted = tapExclusionList(tap_self, applied);
        NSArray<NSNumber*>* const previous = tap_description.processes;
        tap_description.processes = wanted;
        const AudioObjectPropertyAddress address{kAudioTapPropertyDescription, kAudioObjectPropertyScopeGlobal,
                                                 kAudioObjectPropertyElementMain};
        __unsafe_unretained CATapDescription* const argument = tap_description;
        OSStatus status = AudioObjectSetPropertyData(tap, &address, 0, nullptr, sizeof(argument), &argument);
        if (status == noErr) {
            CFTypeRef raw = nullptr;
            UInt32 size = sizeof(raw);
            status = AudioObjectGetPropertyData(tap, &address, 0, nullptr, &size, &raw);
            CATapDescription* const readback = (__bridge_transfer CATapDescription*)raw;
            if (status == noErr &&
                (!readback || ![[NSSet setWithArray:readback.processes] isEqualToSet:[NSSet setWithArray:wanted]])) {
                status = kAudioHardwareUnspecifiedError;
            }
        }
        if (status != noErr) tap_description.processes = previous;
        return status;
    }

    // Applies a change in the excluded voice set: in place on the live tap when Core Audio allows
    // it (no unmute gap for everything else that is playing), otherwise via a full rebuild.
    void applyVoiceExclusionChange(const std::string& reason) {
        const std::vector<uint32_t> previous(voice_exclusion.applied_ids,
                                             voice_exclusion.applied_ids + voice_exclusion.applied_count);
        const AudioObjectID self = tap_self != kAudioObjectUnknown ? tap_self : translateOwnProcess();
        const std::vector<uint32_t> applied = composeAppliedVoice(target, self);
        const bool tap_live = phase == Phase::Live && tap != kAudioObjectUnknown && tap_description != nil;
        switch (eq_tap_exclusion_update_strategy(tap_live, tap_in_place_rejected, previous.data(), previous.size(),
                                                 applied.data(), applied.size())) {
            case EQ_TAP_EXCLUSION_UPDATE_NONE:
                publishVoiceExclusion(target, self, applied, previous);
                return;
            case EQ_TAP_EXCLUSION_UPDATE_IN_PLACE: {
                const OSStatus status = rewriteTapExclusions(applied);
                if (status == noErr) {
                    const std::string summary = publishVoiceExclusion(target, self, applied, previous);
                    const std::string detail =
                        reason + ": tap exclusions updated in place (" + (summary.empty() ? "none" : summary) + ")";
                    os_log_info(engineLog(), "%{public}s", detail.c_str());
                    emitEvent(EQ_EVENT_VOICE_EXCLUSION_IN_PLACE, detail);
                    return;
                }
                tap_in_place_rejected = true;
                const std::string detail =
                    reason + ": in-place tap update rejected (" + describeStatus(status) + "), rebuilding";
                os_log_error(engineLog(), "%{public}s", detail.c_str());
                emitEvent(EQ_EVENT_VOICE_EXCLUSION_IN_PLACE_FAILED, detail);
                rebuild(reason, EQ_REBUILD_SETTLE_MS);
                return;
            }
            case EQ_TAP_EXCLUSION_UPDATE_REBUILD:
                rebuild(reason, EQ_REBUILD_SETTLE_MS);
                return;
        }
    }

    void processListChanged() {
        if (phase == Phase::Idle || phase == Phase::Asleep) return;
        syncProcessListeners();
        reconcileVoiceExclusions(true);
    }

    void processActivityChanged() {
        if (phase != Phase::Live) return;
        reconcileVoiceExclusions(true);
    }

    void reconcileVoiceExclusions(bool allow_enter_debounce) {
        if (phase != Phase::Live || target == kAudioObjectUnknown) return;
        const AudioObjectID self = translateOwnProcess();
        const std::vector<uint32_t> observed = collectDuplexVoiceProcesses(target, self);
        int64_t next_check_ms = 0;
        const EqVoiceExclusionAction action = eq_voice_exclusion_evaluate(
            &voice_exclusion, observed.data(), observed.size(), monotonicNowMs(), &next_check_ms);

        switch (action) {
            case EQ_VOICE_EXCLUSION_NO_CHANGE:
                ++voice_generation;
                voice_enter_pending = false;
                return;
            case EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD: {
                voice_enter_pending = false;
                const int64_t delay_ms = std::max<int64_t>(50, next_check_ms);
                scheduleAfter(delay_ms, voice_generation, ^(EqEngine* engine) {
                    engine->reconcileVoiceExclusions(false);
                });
                return;
            }
            case EQ_VOICE_EXCLUSION_ENTER: {
                if (allow_enter_debounce) {
                    if (voice_enter_pending) return;
                    voice_enter_pending = true;
                    scheduleAfter(EQ_VOICE_CALL_ENTER_DEBOUNCE_MS, voice_generation, ^(EqEngine* engine) {
                        engine->voice_enter_pending = false;
                        engine->reconcileVoiceExclusions(false);
                    });
                    return;
                }
                ++voice_generation;
                voice_enter_pending = false;
                uint32_t desired_buf[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
                const size_t desired_count = eq_voice_exclusion_desired_ids(
                    &voice_exclusion, desired_buf, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
                const std::vector<uint32_t> desired(desired_buf, desired_buf + desired_count);
                const std::string summary = formatProcessSummary(desired);
                os_log_info(engineLog(),
                            "Duplex voice/VPIO call detected; excluding from tap: %{public}s",
                            summary.c_str());
                applyVoiceExclusionChange("Voice call active (" + summary + ")");
                return;
            }
            case EQ_VOICE_EXCLUSION_EXIT: {
                ++voice_generation;
                voice_enter_pending = false;
                uint32_t desired_buf[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
                const size_t desired_count = eq_voice_exclusion_desired_ids(
                    &voice_exclusion, desired_buf, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
                const std::vector<uint32_t> desired(desired_buf, desired_buf + desired_count);
                const std::string summary = formatProcessSummary(desired);
                if (desired.empty()) {
                    os_log_info(engineLog(), "Duplex voice/VPIO call ended; restoring full system tap");
                    applyVoiceExclusionChange("Voice call ended");
                } else {
                    os_log_info(engineLog(), "Duplex voice/VPIO exclusion updated: %{public}s", summary.c_str());
                    applyVoiceExclusionChange("Voice call updated (" + summary + ")");
                }
                return;
            }
        }
    }

    void watchdogTick() {
        if (phase == Phase::Failed) {
            if (++backoff.retry_ticks < backoff.retry_limit) return;
            backoff.retry_limit = std::min(backoff.retry_limit * 2, kMaxBackoffTicks);
            buildAndPublish(true, "Watchdog retry");
            return;
        }
        if (phase != Phase::Live) return;

        // Reconcile duplex voice-call exclusions as a low-cost fallback if CoreAudio drops a notification.
        reconcileVoiceExclusions(true);
        if (phase != Phase::Live) return;

        // With tap auto-start the IOProc may idle until some non-excluded process plays audio,
        // so a stall only counts while a tapped process is playing to the target device.
        const bool playing =
            otherProcessPlaysTo(target, voice_exclusion.applied_ids, voice_exclusion.applied_count);
        const uint64_t callbacks = io.callbacks.load(std::memory_order_relaxed);
        if (callbacks != health.callbacks) {
            health.callbacks = callbacks;
            health.stalled_ticks = 0;
            backoff.stall_limit = kStallTicks;
            checkForSilentTap(playing);
            if (phase == Phase::Live) checkForTapDesync(playing);
            if (phase == Phase::Live) observeOverloadWatchPlayback(playing);
            return;
        }
        checkForTapDesync(playing);
        observeOverloadWatchPlayback(playing);
        if (!playing) {
            health.stalled_ticks = 0;
            return;
        }
        if (++health.stalled_ticks < backoff.stall_limit) return;

        backoff.stall_limit = std::min(backoff.stall_limit * 2, kMaxBackoffTicks);
        withMetrics([](EqMetrics& m) { ++m.recovery_count; });
        os_log_error(engineLog(), "Audio callbacks stalled while output active; rebuilding tap");
        emitEvent(EQ_EVENT_STALL_RECOVERY, "Audio callbacks stalled");
        rebuild("Audio callbacks stalled");
    }

    // Detects both post-rebuild wedged silent taps (bounded auto-recovery) and missing
    // System Audio Recording grants (permission warning only when signal has never been seen).
    void checkForSilentTap(bool playing) {
        const bool was_warned = silent_policy.permission_warned;
        const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const bool session_has_signal = nz > health.session_start_nonzero;
        const EqSilentTapAction action = eq_silent_tap_evaluate(&silent_policy, session_has_signal, playing);

        if (session_has_signal && was_warned) {
            withMetrics([](EqMetrics& m) { m.last_error[0] = '\0'; });
            emitStatus(EQ_STATUS_RUNNING, "Tap signal active");
            os_log_info(engineLog(), "Tap signal active; cleared permission warning");
        }

        switch (action) {
            case EQ_SILENT_ACTION_NONE:
                return;
            case EQ_SILENT_ACTION_RECOVER: {
                withMetrics([](EqMetrics& m) {
                    ++m.recovery_count;
                    ++m.silent_recovery_count;
                });
                const std::string detail = "Post-rebuild silent tap detected; recovery attempt " +
                                           std::to_string(silent_policy.recovery_attempts) + "/" +
                                           std::to_string(EQ_SILENT_RECOVERY_MAX_ATTEMPTS);
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(EQ_EVENT_SILENT_TAP_RECOVERY, detail);
                rebuild(detail, EQ_SILENT_RECOVERY_SETTLE_MS, SilentVerifyMode::ForceArm);
                return;
            }
            case EQ_SILENT_ACTION_EXHAUSTED: {
                const std::string detail =
                    "Silent tap recovery exhausted after " + std::to_string(EQ_SILENT_RECOVERY_MAX_ATTEMPTS) +
                    " attempts; halting automatic retries";
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(EQ_EVENT_SILENT_TAP_EXHAUSTED, detail);
                return;
            }
            case EQ_SILENT_ACTION_WARN_PERMISSION: {
                const char* warning =
                    "Tap is delivering only silence while audio plays; check the System Audio Recording permission";
                os_log_error(engineLog(), "%{public}s", warning);
                withMetrics([&](EqMetrics& m) { std::snprintf(m.last_error, sizeof(m.last_error), "%s", warning); });
                emitStatus(EQ_STATUS_RUNNING, warning);
                emitEvent(EQ_EVENT_PERMISSION_WARNING, warning);
                break;
            }
        }
    }

    // Detects mid-session HALS_MultiTap cursor desync (sparse blips slamming to 0.0f,
    // duty-cycle-independent high-rate abrupt-zero chopping, or active-to-abrupt-silence
    // writer-overload wedges) and rebuilds with a bounded retry budget.
    void checkForTapDesync(bool playing) {
        const uint64_t cb = io.callbacks.load(std::memory_order_relaxed);
        const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const uint64_t dropouts = io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
        const uint64_t prev_dropouts = desync_policy.has_baseline ? desync_policy.last_abrupt_zero_dropouts : dropouts;
        const uint64_t dropout_delta = dropouts >= prev_dropouts ? (dropouts - prev_dropouts) : 0;
        const EqTapDesyncAction action =
            eq_tap_desync_evaluate(&desync_policy, cb, nz, dropouts, playing);

        switch (action) {
            case EQ_TAP_DESYNC_ACTION_NONE:
                return;
            case EQ_TAP_DESYNC_ACTION_RECOVER: {
                const EqTapDesyncTrigger trigger = desync_policy.last_trigger;
                const bool is_abrupt_silence = (trigger == EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE);
                withMetrics([is_abrupt_silence](EqMetrics& m) {
                    ++m.recovery_count;
                    if (is_abrupt_silence) {
                        ++m.silent_recovery_count;
                    } else {
                        ++m.desync_recovery_count;
                    }
                });
                std::string detail;
                if (is_abrupt_silence) {
                    detail = "Mid-session abrupt silent tap detected; recovery attempt " +
                             std::to_string(desync_policy.retries) + "/" +
                             std::to_string(EQ_TAP_DESYNC_MAX_RETRIES) +
                             " (onset_dropouts=+" + std::to_string(desync_policy.abrupt_silence_onset_dropouts) +
                             ", silent_ticks=" + std::to_string(EQ_TAP_DESYNC_ABRUPT_SILENCE_TICKS) +
                             ", total=" + std::to_string(dropouts) + ")";
                } else {
                    const std::string kind_text = (trigger == EQ_TAP_DESYNC_TRIGGER_CHOP)
                                                      ? "Mid-session tap chopping detected"
                                                      : "Mid-session tap desync detected";
                    detail = kind_text + "; recovery attempt " +
                             std::to_string(desync_policy.retries) + "/" +
                             std::to_string(EQ_TAP_DESYNC_MAX_RETRIES) +
                             " (dropouts=+" + std::to_string(dropout_delta) +
                             ", total=" + std::to_string(dropouts) + ")";
                }
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(is_abrupt_silence ? EQ_EVENT_MID_SESSION_SILENT_RECOVERY : EQ_EVENT_TAP_DESYNC_RECOVERY,
                          detail);
                const SilentVerifyMode verify_mode =
                    eq_tap_desync_should_arm_silent_verify(&desync_policy)
                        ? SilentVerifyMode::IfRecentSignal
                        : SilentVerifyMode::Suppress;
                rebuild(detail, EQ_SILENT_RECOVERY_SETTLE_MS, verify_mode);
                return;
            }
            case EQ_TAP_DESYNC_ACTION_EXHAUSTED: {
                const std::string detail =
                    "Tap desync recovery exhausted after " + std::to_string(EQ_TAP_DESYNC_MAX_RETRIES) +
                    " attempts; halting automatic retries until clean playback resumes (dropouts=+" +
                    std::to_string(dropout_delta) + ", total=" + std::to_string(dropouts) + ")";
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(EQ_EVENT_TAP_DESYNC_EXHAUSTED, detail);
                return;
            }
        }
    }

    void scheduleOverloadWatchTick() {
        scheduleAfter(EQ_OVERLOAD_WATCH_TICK_MS, overload_watch_generation, ^(EqEngine* engine) {
            engine->overloadWatchTick();
        });
    }

    // Watches tap signal health at 1s granularity right after an ignored HAL overload so a
    // single SafetyViolation that wedges HALS_MultiTap into silence (~2s) or chopping (1-2s)
    // recovers cleanly without waiting for the slower fallback watchdog.
    void overloadWatchTick() {
        if (phase != Phase::Live || !overload_watch.armed) return;
        const bool playing =
            otherProcessPlaysTo(target, voice_exclusion.applied_ids, voice_exclusion.applied_count);
        const uint64_t cb = io.callbacks.load(std::memory_order_relaxed);
        const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const uint64_t dropouts = io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
        const uint64_t prev_dropouts =
            overload_watch.has_baseline ? overload_watch.last_abrupt_zero_dropouts : dropouts;
        const uint64_t dropout_delta = dropouts >= prev_dropouts ? (dropouts - prev_dropouts) : 0;
        const EqOverloadWatchAction action =
            eq_overload_watch_evaluate(&overload_watch, cb, nz, dropouts, playing);

        switch (action) {
            case EQ_OVERLOAD_WATCH_ACTION_NONE:
                if (overload_watch.armed && phase == Phase::Live) {
                    scheduleOverloadWatchTick();
                }
                return;
            case EQ_OVERLOAD_WATCH_ACTION_RECOVER: {
                const bool is_chop = overload_watch.last_trigger_was_chop;
                withMetrics([is_chop](EqMetrics& m) {
                    ++m.recovery_count;
                    if (is_chop) {
                        ++m.desync_recovery_count;
                    } else {
                        ++m.silent_recovery_count;
                    }
                });
                const std::string detail =
                    std::string(is_chop ? "Post-overload tap chopping detected" : "Post-overload silent tap detected") +
                    "; recovery attempt " + std::to_string(overload_watch.retries) + "/" +
                    std::to_string(EQ_OVERLOAD_WATCH_MAX_RETRIES) +
                    " (dropouts=+" + std::to_string(dropout_delta) +
                    ", total=" + std::to_string(dropouts) + ")";
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(is_chop ? EQ_EVENT_OVERLOAD_CHOP_RECOVERY : EQ_EVENT_OVERLOAD_SILENT_RECOVERY, detail);
                // Arm post-rebuild silent-tap verification as well so the rebuilt tap is confirmed live.
                eq_silent_tap_reset_attempts(&silent_policy);
                eq_silent_tap_prepare_rebuild(&silent_policy, true, false);
                rebuild(detail, EQ_SILENT_RECOVERY_SETTLE_MS, SilentVerifyMode::ForceArm);
                return;
            }
            case EQ_OVERLOAD_WATCH_ACTION_EXHAUSTED: {
                const bool is_chop = overload_watch.last_trigger_was_chop;
                const std::string detail =
                    std::string(is_chop ? "Post-overload tap chopping recovery exhausted after "
                                        : "Post-overload silent tap recovery exhausted after ") +
                    std::to_string(EQ_OVERLOAD_WATCH_MAX_RETRIES) +
                    " attempts; halting automatic retries until clean playback resumes (dropouts=+" +
                    std::to_string(dropout_delta) + ", total=" + std::to_string(dropouts) + ")";
                os_log_error(engineLog(), "%{public}s on %{public}s", detail.c_str(),
                             target_uid ? target_uid.UTF8String : "unknown");
                emitEvent(is_chop ? EQ_EVENT_OVERLOAD_CHOP_EXHAUSTED : EQ_EVENT_OVERLOAD_SILENT_EXHAUSTED, detail);
                return;
            }
        }
    }

    void observeOverloadWatchPlayback(bool playing) {
        if (phase != Phase::Live || overload_watch.armed) return;
        const uint64_t cb = io.callbacks.load(std::memory_order_relaxed);
        const uint64_t nz = io.nonzero_callbacks.load(std::memory_order_relaxed);
        const uint64_t dropouts = io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
        eq_overload_watch_observe_playback(&overload_watch, cb, nz, dropouts, playing);
    }

    // ---- listeners ---------------------------------------------------------

    bool installListener(AudioObjectID object, AudioObjectPropertySelector selector,
                         AudioObjectPropertyListenerBlock __strong& slot, dispatch_block_t handler,
                         AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
        if (slot) return true;
        AudioObjectPropertyListenerBlock block = ^(UInt32, const AudioObjectPropertyAddress*) { handler(); };
        const auto addr = propAddress(selector, scope);
        if (AudioObjectAddPropertyListenerBlock(object, &addr, control, block) != noErr) return false;
        slot = block;
        return true;
    }

    void removeListener(AudioObjectID object, AudioObjectPropertySelector selector,
                        AudioObjectPropertyListenerBlock __strong& slot,
                        AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
        if (!slot) return;
        if (object != kAudioObjectUnknown) {
            const auto addr = propAddress(selector, scope);
            AudioObjectRemovePropertyListenerBlock(object, &addr, control, slot);
        }
        slot = nil;
    }

    void addSystemListeners() {
        const auto token = live;
        installListener(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, default_listener, ^{
            if (token->engine) token->engine->defaultDeviceChanged();
        });
        installListener(kAudioObjectSystemObject, kAudioHardwarePropertyServiceRestarted, restart_listener, ^{
            if (token->engine) token->engine->serviceRestarted();
        });
        installListener(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, process_list_listener, ^{
            if (token->engine) {
                @autoreleasepool {
                    token->engine->processListChanged();
                }
            }
        });
    }

    void removeSystemListeners() {
        removeListener(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, default_listener);
        removeListener(kAudioObjectSystemObject, kAudioHardwarePropertyServiceRestarted, restart_listener);
        removeListener(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, process_list_listener);
    }

    void detachObservedProcess(ObservedProcess& entry, bool remove_from_hal) {
        if (remove_from_hal) {
            removeListener(entry.object_id, kAudioProcessPropertyIsRunningInput, entry.in_running);
            removeListener(entry.object_id, kAudioProcessPropertyIsRunningOutput, entry.out_running);
            removeListener(entry.object_id, kAudioProcessPropertyDevices, entry.in_devices,
                           kAudioObjectPropertyScopeInput);
            removeListener(entry.object_id, kAudioProcessPropertyDevices, entry.out_devices,
                           kAudioObjectPropertyScopeOutput);
        } else {
            entry.in_running = nil;
            entry.out_running = nil;
            entry.in_devices = nil;
            entry.out_devices = nil;
        }
    }

    void syncProcessListeners() {
        const AudioObjectID self = translateOwnProcess();
        const auto current = getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList);

        // Detach listeners from process objects that disappeared or are our own process.
        // Skip HAL removal when the process object is already gone to avoid spurious
        // CoreAudio "no object with given ID" warnings on transient exited processes.
        auto it = observed_processes.begin();
        while (it != observed_processes.end()) {
            const bool still_listed = std::find(current.begin(), current.end(), it->object_id) != current.end();
            const bool keep = it->object_id != self && still_listed;
            if (!keep) {
                detachObservedProcess(*it, still_listed);
                it = observed_processes.erase(it);
            } else {
                ++it;
            }
        }

        // Attach listeners to newly discovered audio processes.
        const auto token = live;
        dispatch_block_t on_change = ^{
            if (token->engine) {
                @autoreleasepool {
                    token->engine->processActivityChanged();
                }
            }
        };
        for (AudioObjectID process : current) {
            if (process == self || process == kAudioObjectUnknown) continue;
            const bool already = std::any_of(observed_processes.begin(), observed_processes.end(),
                                             [process](const ObservedProcess& e) { return e.object_id == process; });
            if (already) continue;

            ObservedProcess entry{};
            entry.object_id = process;
            installListener(process, kAudioProcessPropertyIsRunningInput, entry.in_running, on_change);
            installListener(process, kAudioProcessPropertyIsRunningOutput, entry.out_running, on_change);
            installListener(process, kAudioProcessPropertyDevices, entry.in_devices, on_change,
                            kAudioObjectPropertyScopeInput);
            installListener(process, kAudioProcessPropertyDevices, entry.out_devices, on_change,
                            kAudioObjectPropertyScopeOutput);
            observed_processes.push_back(std::move(entry));
        }
    }

    void removeProcessListeners(bool remove_from_hal = true) {
        std::vector<AudioObjectID> current;
        if (remove_from_hal && !observed_processes.empty()) {
            current = getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList);
        }
        for (ObservedProcess& entry : observed_processes) {
            const bool still_listed =
                remove_from_hal && std::find(current.begin(), current.end(), entry.object_id) != current.end();
            detachObservedProcess(entry, still_listed);
        }
        observed_processes.clear();
    }

    void addRateListener(AudioObjectID device) {
        removeRateListener();
        const auto token = live;
        if (installListener(device, kAudioDevicePropertyNominalSampleRate, rate_listener, ^{
                if (token->engine) token->engine->sampleRateChanged();
            })) {
            rate_listener_device = device;
        }
    }

    void removeRateListener() {
        removeListener(rate_listener_device, kAudioDevicePropertyNominalSampleRate, rate_listener);
        rate_listener_device = kAudioObjectUnknown;
    }

    void addAliveListener(AudioObjectID device) {
        removeAliveListener();
        const auto token = live;
        if (installListener(device, kAudioDevicePropertyDeviceIsAlive, alive_listener, ^{
                if (token->engine) token->engine->deviceAliveChanged();
            })) {
            alive_listener_device = device;
        }
    }

    void removeAliveListener() {
        removeListener(alive_listener_device, kAudioDevicePropertyDeviceIsAlive, alive_listener);
        alive_listener_device = kAudioObjectUnknown;
    }

    void addOverloadListener(AudioObjectID device, uint64_t session) {
        removeOverloadListener();
        if (!overload_source) return;
        // CoreAudio dispatches kAudioDeviceProcessorOverload synchronously from the IO thread when
        // given a dispatch queue; passing a null queue and coalescing onto a DATA_ADD source avoids
        // blocking the IO thread or deadlocking with AudioDeviceStop on the control queue.
        dispatch_source_t source = overload_source;
        const auto session_slot = overload_session;
        AudioObjectPropertyListenerBlock block = ^(UInt32, const AudioObjectPropertyAddress*) {
            session_slot->store(session, std::memory_order_release);
            dispatch_source_merge_data(source, 1);
        };
        const auto addr = propAddress(kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeWildcard);
        if (AudioObjectAddPropertyListenerBlock(device, &addr, nullptr, block) == noErr) {
            overload_listener = block;
            overload_listener_device = device;
        }
    }

    void removeOverloadListener() {
        if (!overload_listener) return;
        if (overload_listener_device != kAudioObjectUnknown) {
            const auto addr = propAddress(kAudioDeviceProcessorOverload, kAudioObjectPropertyScopeWildcard);
            AudioObjectRemovePropertyListenerBlock(overload_listener_device, &addr, nullptr, overload_listener);
        }
        overload_listener = nil;
        overload_listener_device = kAudioObjectUnknown;
    }

    void addBufferSizeListener(AudioObjectID device) {
        removeBufferSizeListener();
        const auto token = live;
        if (installListener(device, kAudioDevicePropertyBufferFrameSize, buffer_listener, ^{
                if (token->engine) token->engine->bufferSizeChanged();
            })) {
            buffer_listener_device = device;
        }
    }

    void removeBufferSizeListener() {
        removeListener(buffer_listener_device, kAudioDevicePropertyBufferFrameSize, buffer_listener);
        buffer_listener_device = kAudioObjectUnknown;
    }

    void startOverloadSource() {
        if (overload_source) return;
        overload_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, control);
        dispatch_source_t source = overload_source;
        const auto token = live;
        dispatch_source_set_event_handler(overload_source, ^{
            if (token->engine) {
                const uint64_t merged = static_cast<uint64_t>(dispatch_source_get_data(source));
                @autoreleasepool {
                    token->engine->processorOverloaded(merged);
                }
            }
        });
        dispatch_resume(overload_source);
    }

    void stopOverloadSource() {
        if (overload_source) dispatch_source_cancel(overload_source);
        overload_source = nil;
    }

    // Delivered on the main thread; the synchronous hop holds off sleep until teardown is done.
    void addPowerObservers() {
        if (sleep_observer) return;
        const auto token = live;
        const auto cancelled = destroyed;
        dispatch_queue_t queue = control;
        NSNotificationCenter* center = NSWorkspace.sharedWorkspace.notificationCenter;
        sleep_observer = [center addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:nil
                                         usingBlock:^(NSNotification*) {
                                             if (cancelled->load(std::memory_order_acquire)) return;
                                             dispatch_sync(queue, ^{
                                                 if (token->engine) token->engine->willSleep();
                                             });
                                         }];
        wake_observer = [center addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
                                        usingBlock:^(NSNotification*) {
                                            if (cancelled->load(std::memory_order_acquire)) return;
                                            dispatch_async(queue, ^{
                                                if (token->engine) token->engine->didWake();
                                            });
                                        }];
    }

    void removePowerObservers() {
        NSNotificationCenter* center = NSWorkspace.sharedWorkspace.notificationCenter;
        if (sleep_observer) [center removeObserver:sleep_observer];
        if (wake_observer) [center removeObserver:wake_observer];
        sleep_observer = nil;
        wake_observer = nil;
    }

    void startWatchdog() {
        if (watchdog) return;
        watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, control);
        dispatch_source_set_timer(watchdog, afterMs(kWatchdogPeriodMs),
                                  static_cast<uint64_t>(kWatchdogPeriodMs) * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
        const auto token = live;
        dispatch_source_set_event_handler(watchdog, ^{
            if (token->engine) {
                @autoreleasepool {
                    token->engine->watchdogTick();
                }
            }
        });
        dispatch_resume(watchdog);
    }

    void stopWatchdog() {
        if (watchdog) dispatch_source_cancel(watchdog);
        watchdog = nil;
    }

    // Keeps listeners, power observers, and watchdog active even when the initial build fails
    // so device hot-plug, coreaudiod restart, wake, or transient HAL recovery all happen here.
    bool start(uint32_t frames) {
        if (!live->engine) return false;
        stopInternal(false);
        target_frames = frames ? frames : kDefaultBufferFrames;
        effective_frames = target_frames;
        last_teardown_ms = 0;
        eq_silent_tap_on_start(&silent_policy);
        os_log_info(engineLog(), "Engine starting: requested_buffer=%{public}u", target_frames);
        startOverloadSource();
        addSystemListeners();
        syncProcessListeners();
        addPowerObservers();
        startWatchdog();
        buildAndPublish(false, "Initial start");
        return phase == Phase::Live;
    }

    void stopInternal(bool emit_stopped) {
        phase = Phase::Idle;
        ++rebuild_generation;
        ++device_generation;
        ++rate_generation;
        ++overload_generation;
        ++overload_watch_generation;
        ++alive_generation;
        ++voice_generation;
        voice_enter_pending = false;
        overload_pending = false;
        eq_overload_policy_reset(&overload_policy);
        eq_overload_backoff_reset(&overload_backoff);
        eq_overload_burst_reset(&overload_burst);
        eq_tap_desync_reset(&desync_policy);
        eq_overload_watch_reset(&overload_watch);
        eq_voice_exclusion_reset(&voice_exclusion);
        voice_exclusion_target = kAudioObjectUnknown;
        clearExcludedVoiceMetrics();
        last_teardown_ms = 0;
        notified_uid = nil;
        backoff = {};
        stopWatchdog();
        removePowerObservers();
        removeProcessListeners();
        removeSystemListeners();
        teardownAudio();
        stopOverloadSource();
        if (!emit_stopped) return;
        EqEngineStatus previous = EQ_STATUS_STOPPED;
        withMetrics([&](EqMetrics& m) { previous = m.status; });
        if (previous != EQ_STATUS_STOPPED) {
            os_log_info(engineLog(), "Engine stopped");
            setStatus(EQ_STATUS_STOPPED, "Stopped");
            emitEvent(EQ_EVENT_STOPPED, "Stopped");
        }
    }
};

// ---------------------------------------------------------------------------
// C ABI

extern "C" {

EqEngine* eq_engine_create(void) {
    @autoreleasepool { return new (std::nothrow) EqEngine(); }
}

void eq_engine_destroy(EqEngine* engine) {
    if (!engine) return;
    @autoreleasepool {
        engine->destroyed->store(true, std::memory_order_release);
        engine->onControl(^{
            engine->stopInternal(false);
            engine->live->engine = nullptr;
        });
        if (dispatch_get_specific(&EqEngine::notify_key) != engine) {
            dispatch_sync(engine->notify, ^{});
        }
        delete engine;
    }
}

bool eq_engine_start(EqEngine* engine, uint32_t target_buffer_frames) {
    if (!engine) return false;
    __block bool started = false;
    engine->onControl(^{ @autoreleasepool { started = engine->start(target_buffer_frames); } });
    return started;
}

void eq_engine_stop(EqEngine* engine) {
    if (!engine) return;
    engine->onControl(^{ @autoreleasepool { engine->stopInternal(true); } });
}

void eq_engine_set_params(EqEngine* engine, const EqParams* params) {
    if (!engine || !params) return;
    std::lock_guard<std::mutex> lock(engine->dsp_mutex);
    engine->params = *params;
    engine->dsp.setParams(*params);
}

void eq_engine_set_buffer_frames(EqEngine* engine, uint32_t target_buffer_frames) {
    if (!engine) return;
    const uint32_t frames = target_buffer_frames ? target_buffer_frames : kDefaultBufferFrames;
    engine->onControl(^{
        @autoreleasepool {
            if (!engine->live->engine || engine->target_frames == frames) return;
            engine->target_frames = frames;
            engine->rebuild("Buffer size changed");
        }
    });
}

void eq_engine_set_band_metering(EqEngine* engine, bool enabled) {
    if (!engine) return;
    engine->dsp.setBandMetering(enabled);
}

void eq_engine_get_metrics(const EqEngine* engine, EqMetrics* out_metrics) {
    if (!out_metrics) return;
    std::memset(out_metrics, 0, sizeof(*out_metrics));
    out_metrics->input_peak_dbfs = DspKernel::kMeterFloorDbfs;
    out_metrics->output_peak_dbfs = DspKernel::kMeterFloorDbfs;
    std::fill_n(out_metrics->band_levels_dbfs, EQ_NUM_BANDS, DspKernel::kMeterFloorDbfs);
    if (!engine) return;
    {
        std::lock_guard<std::mutex> lock(engine->metrics_mutex);
        *out_metrics = engine->snapshot;
    }
    const uint64_t cb = engine->io.callbacks.load(std::memory_order_relaxed);
    const uint64_t nz = engine->io.nonzero_callbacks.load(std::memory_order_relaxed);
    const uint64_t last_sig = engine->io.last_signal_callback.load(std::memory_order_relaxed);
    const uint64_t dropouts = engine->io.abrupt_zero_dropouts.load(std::memory_order_relaxed);
    const uint64_t session_start_nz = engine->session_start_nonzero_atomic.load(std::memory_order_relaxed);
    const uint64_t session_nz = nz >= session_start_nz ? (nz - session_start_nz) : 0;
    out_metrics->callbacks_processed = cb;
    out_metrics->nonzero_callbacks = nz;
    out_metrics->abrupt_zero_dropouts = dropouts;
    out_metrics->signal_active =
        (out_metrics->status == EQ_STATUS_RUNNING) &&
        eq_tap_has_recent_signal(cb, session_nz, last_sig, out_metrics->sample_rate, out_metrics->buffer_frames);

    std::lock_guard<std::mutex> lock(engine->dsp_mutex);
    const auto now = std::chrono::steady_clock::now();
    if (now - engine->peaks_read_at >= kPeakCacheWindow) {
        engine->dsp.getPeaksAndReset(&engine->input_peak, &engine->output_peak, &engine->clipped);
        engine->peaks_read_at = now;
    }
    const bool running = out_metrics->status == EQ_STATUS_RUNNING;
    out_metrics->effective_preamp_db = engine->dsp.effectivePreampDb();
    out_metrics->input_peak_dbfs = running ? engine->input_peak : DspKernel::kMeterFloorDbfs;
    out_metrics->output_peak_dbfs = running ? engine->output_peak : DspKernel::kMeterFloorDbfs;
    out_metrics->clipping_prevented = running && engine->clipped;
    if (running) {
        engine->dsp.getBandLevels(out_metrics->band_levels_dbfs);
    } else {
        std::fill_n(out_metrics->band_levels_dbfs, EQ_NUM_BANDS, DspKernel::kMeterFloorDbfs);
    }
}

void eq_engine_set_device_change_callback(EqEngine* engine, EqDeviceChangeCallback cb, void* ctx) {
    if (!engine) return;
    engine->onControl(^{
        if (!engine->live->engine) return;
        engine->device_callback = cb;
        engine->device_context = ctx;
    });
}

void eq_engine_set_status_change_callback(EqEngine* engine, EqStatusChangeCallback cb, void* ctx) {
    if (!engine) return;
    engine->onControl(^{
        if (!engine->live->engine) return;
        engine->status_callback = cb;
        engine->status_context = ctx;
    });
}

void eq_engine_set_event_callback(EqEngine* engine, EqEngineEventCallback cb, void* ctx) {
    if (!engine) return;
    engine->onControl(^{
        if (!engine->live->engine) return;
        engine->event_callback = cb;
        engine->event_context = ctx;
    });
}

// With a null buffer, returns the number of output devices; otherwise the number written.
size_t eq_engine_list_output_devices(EqDeviceInfo* out_devices, size_t max_devices) {
    @autoreleasepool {
        size_t count = 0;
        for (AudioObjectID device : getObjectList(kAudioObjectSystemObject, kAudioHardwarePropertyDevices)) {
            if (out_devices && count >= max_devices) break;
            EqDeviceInfo info{};
            if (!fillDeviceInfo(device, info)) continue;
            if (out_devices) out_devices[count] = info;
            ++count;
        }
        return count;
    }
}

bool eq_engine_get_default_output_device(EqDeviceInfo* out_device) {
    if (!out_device) return false;
    @autoreleasepool { return fillDeviceInfo(defaultOutputDevice(), *out_device); }
}

bool eq_transport_is_wireless(uint32_t transport_type) {
    switch (transport_type) {
        case kAudioDeviceTransportTypeBluetooth:
        case kAudioDeviceTransportTypeBluetoothLE:
        case kAudioDeviceTransportTypeAirPlay:
#ifdef kAudioDeviceTransportTypeBluetoothA2DP
        case kAudioDeviceTransportTypeBluetoothA2DP:
#endif
            return true;
        default:
            return false;
    }
}

uint32_t eq_engine_effective_buffer_frames(
    uint32_t target_frames,
    uint32_t transport_type,
    uint32_t min_range_frames,
    uint32_t max_range_frames
) {
    uint32_t frames = target_frames ? target_frames : kDefaultBufferFrames;
    if (eq_transport_is_wireless(transport_type)) {
        frames = std::max(frames, kWirelessMinBufferFrames);
    }
    if (max_range_frames > 0) {
        const uint32_t lo = std::min(min_range_frames, max_range_frames);
        frames = std::clamp(frames, lo, max_range_frames);
    }
    return frames;
}

EqLatencyEstimate eq_engine_compute_latency(const EqLatencyInput* input) {
    EqLatencyEstimate out{};
    if (!input || !std::isfinite(input->sample_rate) || input->sample_rate <= 0.0) return out;

    // A device-bound Process Tap captures audio before the output device's hardware/A2DP
    // transmitter, and hardware input streams on the aggregate are disabled. CoreAudio often
    // mirrors the output sub-device's latency into aggregate Input kAudioDevicePropertyLatency
    // (e.g. Bluetooth A2DP's 9900-frame transmit buffer), so subtract any already-counted
    // device latency rather than double-counting it on the capture side.
    const uint32_t mirrored = std::max(input->output_device_latency, input->target_input_latency);
    const uint32_t tap_device_latency =
        input->aggregate_input_latency > mirrored ? (input->aggregate_input_latency - mirrored) : 0;

    const double output_frames = static_cast<double>(input->output_device_latency) +
                                 input->output_stream_latency + input->output_safety_offset + input->buffer_frames;
    const double capture_frames = static_cast<double>(input->buffer_frames) + tap_device_latency +
                                  input->tap_stream_latency + input->aggregate_input_safety_offset;

    out.output_latency_ms = output_frames * 1000.0 / input->sample_rate;
    out.estimated_total_latency_ms = (output_frames + capture_frames) * 1000.0 / input->sample_rate;
    return out;
}

void eq_overload_backoff_reset(EqOverloadBackoff* state) {
    if (!state) return;
    state->last_recovery_ms = 0;
    state->consecutive_count = 0;
    state->has_recovered = false;
}

int64_t eq_overload_backoff_next_delay_ms(EqOverloadBackoff* state, int64_t now_ms) {
    if (!state || !state->has_recovered) return kOverloadDebounceMs;

    const int64_t elapsed = now_ms >= state->last_recovery_ms ? (now_ms - state->last_recovery_ms) : 0;
    if (elapsed >= kOverloadStableResetMs) {
        state->consecutive_count = 0;
        return kOverloadDebounceMs;
    }
    if (state->consecutive_count == 0) return kOverloadDebounceMs;

    constexpr size_t kStepCount = sizeof(kOverloadBackoffStepsMs) / sizeof(kOverloadBackoffStepsMs[0]);
    const size_t idx = std::min(static_cast<size_t>(state->consecutive_count - 1), kStepCount - 1);
    const int64_t cooldown = kOverloadBackoffStepsMs[idx];
    const int64_t remaining = cooldown > elapsed ? (cooldown - elapsed) : 0;
    return std::max(kOverloadDebounceMs, remaining);
}

void eq_overload_backoff_record_recovery(EqOverloadBackoff* state, int64_t now_ms) {
    if (!state) return;
    state->has_recovered = true;
    state->last_recovery_ms = now_ms;
    constexpr uint32_t kMaxConsecutive =
        static_cast<uint32_t>(sizeof(kOverloadBackoffStepsMs) / sizeof(kOverloadBackoffStepsMs[0]));
    if (state->consecutive_count < kMaxConsecutive) {
        ++state->consecutive_count;
    }
}

void eq_overload_burst_reset(EqOverloadBurst* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

bool eq_overload_burst_record(EqOverloadBurst* state, int64_t now_ms) {
    if (!state) return false;
    uint32_t kept = 0;
    const uint32_t existing = std::min<uint32_t>(state->count, EQ_OVERLOAD_BURST_THRESHOLD);
    for (uint32_t i = 0; i < existing; ++i) {
        const int64_t ts = state->timestamps_ms[i];
        if (now_ms >= ts && (now_ms - ts) <= EQ_OVERLOAD_BURST_WINDOW_MS) {
            state->timestamps_ms[kept++] = ts;
        }
    }
    if (kept >= EQ_OVERLOAD_BURST_THRESHOLD) {
        // Defensive: shift so we can still record now_ms cleanly.
        for (uint32_t i = 1; i < EQ_OVERLOAD_BURST_THRESHOLD; ++i) {
            state->timestamps_ms[i - 1] = state->timestamps_ms[i];
        }
        kept = EQ_OVERLOAD_BURST_THRESHOLD - 1;
    }
    state->timestamps_ms[kept++] = now_ms;
    if (kept >= EQ_OVERLOAD_BURST_THRESHOLD) {
        state->count = 0;
        return true;
    }
    state->count = kept;
    return false;
}

void eq_overload_policy_reset(EqOverloadPolicy* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

void eq_overload_policy_cancel_pending(EqOverloadPolicy* state) {
    if (!state) return;
    state->active_debounce_pending = false;
}

EqOverloadAction eq_overload_policy_evaluate(
    EqOverloadPolicy* state,
    bool has_recent_signal,
    int64_t now_ms,
    int64_t* out_delay_ms
) {
    if (out_delay_ms) *out_delay_ms = 0;
    if (!state) return EQ_OVERLOAD_ACTION_IGNORE_IDLE;

    if (state->active_debounce_pending) {
        return EQ_OVERLOAD_ACTION_COALESCED;
    }
    if (!has_recent_signal) {
        return EQ_OVERLOAD_ACTION_IGNORE_IDLE;
    }

    if (state->has_active_recovery) {
        const int64_t elapsed =
            now_ms >= state->last_active_recovery_ms ? (now_ms - state->last_active_recovery_ms) : 0;
        if (elapsed < EQ_OVERLOAD_ACTIVE_COOLDOWN_MS) {
            return EQ_OVERLOAD_ACTION_COOLDOWN_WATCH;
        }
    }

    state->active_debounce_pending = true;
    state->has_active_recovery = true;
    state->last_active_recovery_ms = now_ms;
    if (out_delay_ms) *out_delay_ms = EQ_OVERLOAD_ACTIVE_DEBOUNCE_MS;
    return EQ_OVERLOAD_ACTION_SCHEDULE_ACTIVE_RECOVERY;
}

void eq_silent_tap_reset_all(EqSilentTapPolicy* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

void eq_silent_tap_on_start(EqSilentTapPolicy* state) {
    if (!state) return;
    state->expect_signal = false;
    state->permission_warned = false;
    state->exhaustion_reported = false;
    state->silent_ticks = 0;
    state->recovery_attempts = 0;
}

void eq_silent_tap_on_session_live(EqSilentTapPolicy* state) {
    if (!state) return;
    state->silent_ticks = 0;
    state->permission_warned = false;
    state->exhaustion_reported = false;
}

void eq_silent_tap_reset_attempts(EqSilentTapPolicy* state) {
    if (!state) return;
    state->recovery_attempts = 0;
    state->exhaustion_reported = false;
}

void eq_silent_tap_prepare_rebuild(EqSilentTapPolicy* state, bool had_recent_signal, bool preserve_expect_signal) {
    if (!state) return;
    state->silent_ticks = 0;
    if (preserve_expect_signal) {
        state->expect_signal = state->expect_signal || had_recent_signal;
    } else {
        state->expect_signal = had_recent_signal;
        if (!had_recent_signal) {
            state->exhaustion_reported = false;
        }
    }
}

bool eq_tap_has_recent_signal_within_ms(
    uint64_t callbacks,
    uint64_t session_nonzero_callbacks,
    uint64_t last_signal_callback,
    double sample_rate,
    uint32_t buffer_frames,
    int64_t window_ms
) {
    if (session_nonzero_callbacks == 0 || window_ms <= 0) return false;
    if (last_signal_callback >= callbacks) return true;
    const double window_sec = static_cast<double>(window_ms) / 1000.0;
    uint64_t window_callbacks = static_cast<uint64_t>(std::max(1.0, std::ceil(100.0 * window_sec)));
    if (std::isfinite(sample_rate) && sample_rate > 0.0 && buffer_frames > 0) {
        const double callbacks_per_sec = sample_rate / static_cast<double>(buffer_frames);
        const double raw_window = callbacks_per_sec * window_sec;
        window_callbacks = static_cast<uint64_t>(std::max(1.0, std::ceil(raw_window)));
    }
    return (callbacks - last_signal_callback) <= window_callbacks;
}

bool eq_tap_has_recent_signal(
    uint64_t callbacks,
    uint64_t session_nonzero_callbacks,
    uint64_t last_signal_callback,
    double sample_rate,
    uint32_t buffer_frames
) {
    return eq_tap_has_recent_signal_within_ms(
        callbacks, session_nonzero_callbacks, last_signal_callback,
        sample_rate, buffer_frames, EQ_RECENT_SIGNAL_WINDOW_MS);
}

EqSilentTapAction eq_silent_tap_evaluate(
    EqSilentTapPolicy* state,
    bool session_has_signal,
    bool other_process_playing
) {
    if (!state) return EQ_SILENT_ACTION_NONE;
    if (session_has_signal) {
        state->ever_had_signal = true;
        state->expect_signal = false;
        state->permission_warned = false;
        state->exhaustion_reported = false;
        state->silent_ticks = 0;
        state->recovery_attempts = 0;
        return EQ_SILENT_ACTION_NONE;
    }
    if (!other_process_playing) {
        state->silent_ticks = 0;
        return EQ_SILENT_ACTION_NONE;
    }
    ++state->silent_ticks;
    if (state->expect_signal) {
        if (state->recovery_attempts < EQ_SILENT_RECOVERY_MAX_ATTEMPTS) {
            if (state->silent_ticks >= EQ_SILENT_RECOVERY_TICKS) {
                ++state->recovery_attempts;
                state->silent_ticks = 0;
                return EQ_SILENT_ACTION_RECOVER;
            }
            return EQ_SILENT_ACTION_NONE;
        }
        if (!state->exhaustion_reported && state->silent_ticks >= EQ_SILENT_RECOVERY_TICKS) {
            state->exhaustion_reported = true;
            return EQ_SILENT_ACTION_EXHAUSTED;
        }
        return EQ_SILENT_ACTION_NONE;
    }
    if (!state->ever_had_signal && !state->permission_warned && state->silent_ticks >= EQ_SILENT_PERMISSION_TICKS) {
        state->permission_warned = true;
        return EQ_SILENT_ACTION_WARN_PERMISSION;
    }
    return EQ_SILENT_ACTION_NONE;
}

void eq_tap_desync_reset(EqTapDesyncPolicy* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

void eq_tap_desync_on_session_live(
    EqTapDesyncPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts
) {
    if (!state) return;
    std::memset(state->window, 0, sizeof(state->window));
    state->window_head = 0;
    state->window_count = 0;
    state->chop_ticks = 0;
    state->healthy_ticks = 0;
    state->abrupt_silence_ticks = 0;
    state->last_trigger = EQ_TAP_DESYNC_TRIGGER_NONE;
    state->had_active_playback = false;
    state->abrupt_silence_armed = false;
    state->abrupt_silence_onset_dropouts = 0;
    state->has_baseline = true;
    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;
}

bool eq_tap_desync_should_arm_silent_verify(const EqTapDesyncPolicy* state) {
    if (!state) return true;
    return state->last_trigger != EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE;
}

EqTapDesyncAction eq_tap_desync_evaluate(
    EqTapDesyncPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
) {
    if (!state) return EQ_TAP_DESYNC_ACTION_NONE;
    if (!state->has_baseline) {
        eq_tap_desync_on_session_live(state, callbacks, nonzero_callbacks, abrupt_zero_dropouts);
        return EQ_TAP_DESYNC_ACTION_NONE;
    }

    const uint64_t cb_delta =
        callbacks >= state->last_callbacks ? (callbacks - state->last_callbacks) : 0;
    const uint64_t raw_nz_delta =
        nonzero_callbacks >= state->last_nonzero_callbacks ? (nonzero_callbacks - state->last_nonzero_callbacks) : 0;
    const uint64_t nz_delta = std::min(raw_nz_delta, cb_delta);
    const uint64_t dropout_delta =
        abrupt_zero_dropouts >= state->last_abrupt_zero_dropouts
            ? (abrupt_zero_dropouts - state->last_abrupt_zero_dropouts)
            : 0;

    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;

    if (!other_process_playing || cb_delta == 0) {
        std::memset(state->window, 0, sizeof(state->window));
        state->window_head = 0;
        state->window_count = 0;
        state->chop_ticks = 0;
        state->healthy_ticks = 0;
        state->abrupt_silence_ticks = 0;
        state->had_active_playback = false;
        state->abrupt_silence_armed = false;
        state->abrupt_silence_onset_dropouts = 0;
        return EQ_TAP_DESYNC_ACTION_NONE;
    }

    state->window[state->window_head] = {
        .cb_delta = cb_delta,
        .nz_delta = nz_delta,
        .dropout_delta = dropout_delta,
    };
    state->window_head = (state->window_head + 1) % EQ_TAP_DESYNC_WINDOW_TICKS;
    if (state->window_count < EQ_TAP_DESYNC_WINDOW_TICKS) {
        ++state->window_count;
    }

    uint64_t win_cb = 0;
    uint64_t win_nz = 0;
    uint64_t win_dropouts = 0;
    for (uint32_t i = 0; i < state->window_count; ++i) {
        win_cb += state->window[i].cb_delta;
        win_nz += state->window[i].nz_delta;
        win_dropouts += state->window[i].dropout_delta;
    }

    const double tick_nz_ratio = static_cast<double>(nz_delta) / static_cast<double>(cb_delta);
    if (tick_nz_ratio >= EQ_TAP_DESYNC_HEALTHY_RATIO &&
        dropout_delta <= EQ_TAP_DESYNC_HEALTHY_MAX_DROPOUTS) {
        ++state->healthy_ticks;
        if (state->healthy_ticks >= EQ_TAP_DESYNC_SILENCE_ARM_HEALTHY_TICKS) {
            state->had_active_playback = true;
        }
        if (state->healthy_ticks >= EQ_TAP_DESYNC_HEALTHY_RESET_TICKS) {
            state->retries = 0;
            state->exhausted_reported = false;
            state->healthy_ticks = EQ_TAP_DESYNC_HEALTHY_RESET_TICKS;
        }
    } else {
        state->healthy_ticks = 0;
    }

    bool abrupt_silence_triggered = false;
    if (nz_delta > 0) {
        state->abrupt_silence_ticks = 0;
        if (dropout_delta > 0 && state->had_active_playback) {
            state->abrupt_silence_armed = true;
            state->abrupt_silence_onset_dropouts = dropout_delta;
        } else if (dropout_delta == 0) {
            state->abrupt_silence_armed = false;
            state->abrupt_silence_onset_dropouts = 0;
        }
    } else {
        if (dropout_delta > 0 && state->had_active_playback && !state->abrupt_silence_armed) {
            state->abrupt_silence_armed = true;
            state->abrupt_silence_onset_dropouts = dropout_delta;
        }
        if (state->abrupt_silence_armed) {
            ++state->abrupt_silence_ticks;
            if (state->abrupt_silence_ticks >= EQ_TAP_DESYNC_ABRUPT_SILENCE_TICKS) {
                abrupt_silence_triggered = true;
            }
        } else if (dropout_delta == 0) {
            // Smooth fade-out reached pure silence without an abrupt cut: clear active latch so a
            // later isolated chime/beep while an idle tab holds runningOutput=1 cannot false-trigger.
            state->had_active_playback = false;
        }
    }

    bool chop_triggered = false;
    if (dropout_delta >= EQ_TAP_DESYNC_CHOP_FAST_DROPOUTS) {
        chop_triggered = true;
    } else if (dropout_delta >= EQ_TAP_DESYNC_CHOP_DROPOUTS_PER_TICK) {
        ++state->chop_ticks;
        if (state->chop_ticks >= EQ_TAP_DESYNC_CHOP_TICKS) {
            chop_triggered = true;
        }
    } else {
        state->chop_ticks = 0;
    }

    const bool sparse_triggered =
        state->window_count >= EQ_TAP_DESYNC_MIN_TICKS &&
        win_cb > 0 &&
        win_nz > 0 &&
        (static_cast<double>(win_nz) / static_cast<double>(win_cb)) < EQ_TAP_DESYNC_MAX_NONZERO_RATIO &&
        win_dropouts >= EQ_TAP_DESYNC_MIN_DROPOUTS;

    if (chop_triggered || abrupt_silence_triggered || sparse_triggered) {
        std::memset(state->window, 0, sizeof(state->window));
        state->window_head = 0;
        state->window_count = 0;
        state->chop_ticks = 0;
        state->abrupt_silence_ticks = 0;
        state->had_active_playback = false;
        state->abrupt_silence_armed = false;
        if (chop_triggered) {
            state->last_trigger = EQ_TAP_DESYNC_TRIGGER_CHOP;
        } else if (abrupt_silence_triggered) {
            state->last_trigger = EQ_TAP_DESYNC_TRIGGER_ABRUPT_SILENCE;
        } else {
            state->last_trigger = EQ_TAP_DESYNC_TRIGGER_SPARSE;
        }
        if (state->retries < EQ_TAP_DESYNC_MAX_RETRIES) {
            ++state->retries;
            return EQ_TAP_DESYNC_ACTION_RECOVER;
        }
        if (!state->exhausted_reported) {
            state->exhausted_reported = true;
            return EQ_TAP_DESYNC_ACTION_EXHAUSTED;
        }
    }

    return EQ_TAP_DESYNC_ACTION_NONE;
}

void eq_overload_watch_reset(EqOverloadWatchPolicy* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

void eq_overload_watch_disarm(EqOverloadWatchPolicy* state) {
    if (!state) return;
    state->armed = false;
    state->elapsed_ticks = 0;
    state->silent_ticks = 0;
    state->chop_ticks = 0;
    state->healthy_ticks = 0;
}

void eq_overload_watch_on_session_live(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts
) {
    if (!state) return;
    eq_overload_watch_disarm(state);
    state->has_baseline = true;
    state->last_trigger_was_chop = false;
    state->reset_healthy_ticks = 0;
    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;
}

bool eq_overload_watch_on_overload(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool had_recent_signal
) {
    if (!state) return false;
    if (state->armed) {
        state->elapsed_ticks = 0;
        state->healthy_ticks = 0;
        return true;
    }
    if (!had_recent_signal || state->exhausted_reported) {
        return false;
    }
    state->armed = true;
    state->has_baseline = true;
    state->last_trigger_was_chop = false;
    state->elapsed_ticks = 0;
    state->silent_ticks = 0;
    state->chop_ticks = 0;
    state->healthy_ticks = 0;
    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;
    return true;
}

EqOverloadWatchAction eq_overload_watch_evaluate(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
) {
    if (!state || !state->armed) return EQ_OVERLOAD_WATCH_ACTION_NONE;

    const uint64_t cb_delta =
        state->has_baseline && callbacks >= state->last_callbacks ? (callbacks - state->last_callbacks) : 0;
    const uint64_t raw_nz_delta =
        state->has_baseline && nonzero_callbacks >= state->last_nonzero_callbacks
            ? (nonzero_callbacks - state->last_nonzero_callbacks)
            : 0;
    const uint64_t nz_delta = std::min(raw_nz_delta, cb_delta);
    const uint64_t dropout_delta =
        state->has_baseline && abrupt_zero_dropouts >= state->last_abrupt_zero_dropouts
            ? (abrupt_zero_dropouts - state->last_abrupt_zero_dropouts)
            : 0;

    state->has_baseline = true;
    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;

    if (!other_process_playing) {
        eq_overload_watch_disarm(state);
        return EQ_OVERLOAD_WATCH_ACTION_NONE;
    }

    ++state->elapsed_ticks;

    if (cb_delta == 0) {
        state->silent_ticks = 0;
        state->chop_ticks = 0;
        state->healthy_ticks = 0;
        if (state->elapsed_ticks >= EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
            eq_overload_watch_disarm(state);
        }
        return EQ_OVERLOAD_WATCH_ACTION_NONE;
    }

    auto trigger = [&](bool was_chop) -> EqOverloadWatchAction {
        eq_overload_watch_disarm(state);
        state->last_trigger_was_chop = was_chop;
        state->reset_healthy_ticks = 0;
        if (state->retries < EQ_OVERLOAD_WATCH_MAX_RETRIES) {
            ++state->retries;
            return EQ_OVERLOAD_WATCH_ACTION_RECOVER;
        }
        if (!state->exhausted_reported) {
            state->exhausted_reported = true;
            return EQ_OVERLOAD_WATCH_ACTION_EXHAUSTED;
        }
        return EQ_OVERLOAD_WATCH_ACTION_NONE;
    };

    if (dropout_delta >= EQ_OVERLOAD_WATCH_CHOP_FAST_DROPOUTS) {
        return trigger(true);
    }

    if (dropout_delta >= EQ_OVERLOAD_WATCH_CHOP_DROPOUTS) {
        state->healthy_ticks = 0;
        state->silent_ticks = 0;
        ++state->chop_ticks;
        if (state->chop_ticks >= EQ_OVERLOAD_WATCH_CHOP_TICKS) {
            return trigger(true);
        }
    } else {
        state->chop_ticks = 0;
        if (nz_delta == 0) {
            state->healthy_ticks = 0;
            ++state->silent_ticks;
            if (state->silent_ticks >= EQ_OVERLOAD_WATCH_SILENT_TICKS) {
                return trigger(false);
            }
        } else {
            state->silent_ticks = 0;
            const double tick_nz_ratio = static_cast<double>(nz_delta) / static_cast<double>(cb_delta);
            if (tick_nz_ratio >= EQ_OVERLOAD_WATCH_HEALTHY_RATIO &&
                dropout_delta <= EQ_OVERLOAD_WATCH_HEALTHY_MAX_DROPOUTS) {
                ++state->healthy_ticks;
                if (state->healthy_ticks >= EQ_OVERLOAD_WATCH_HEALTHY_TICKS) {
                    eq_overload_watch_disarm(state);
                    state->retries = 0;
                    state->exhausted_reported = false;
                    state->reset_healthy_ticks = 0;
                    return EQ_OVERLOAD_WATCH_ACTION_NONE;
                }
            } else {
                state->healthy_ticks = 0;
            }
        }
    }

    if (state->elapsed_ticks >= EQ_OVERLOAD_WATCH_WINDOW_TICKS) {
        eq_overload_watch_disarm(state);
    }
    return EQ_OVERLOAD_WATCH_ACTION_NONE;
}

void eq_overload_watch_observe_playback(
    EqOverloadWatchPolicy* state,
    uint64_t callbacks,
    uint64_t nonzero_callbacks,
    uint64_t abrupt_zero_dropouts,
    bool other_process_playing
) {
    if (!state || state->armed) return;
    if (!state->has_baseline) {
        state->has_baseline = true;
        state->last_callbacks = callbacks;
        state->last_nonzero_callbacks = nonzero_callbacks;
        state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;
        state->reset_healthy_ticks = 0;
        return;
    }

    const uint64_t cb_delta = callbacks >= state->last_callbacks ? (callbacks - state->last_callbacks) : 0;
    const uint64_t raw_nz_delta =
        nonzero_callbacks >= state->last_nonzero_callbacks ? (nonzero_callbacks - state->last_nonzero_callbacks) : 0;
    const uint64_t nz_delta = std::min(raw_nz_delta, cb_delta);
    const uint64_t dropout_delta =
        abrupt_zero_dropouts >= state->last_abrupt_zero_dropouts
            ? (abrupt_zero_dropouts - state->last_abrupt_zero_dropouts)
            : 0;

    state->last_callbacks = callbacks;
    state->last_nonzero_callbacks = nonzero_callbacks;
    state->last_abrupt_zero_dropouts = abrupt_zero_dropouts;

    if (!other_process_playing || cb_delta == 0) {
        state->reset_healthy_ticks = 0;
        return;
    }

    const double tick_nz_ratio = static_cast<double>(nz_delta) / static_cast<double>(cb_delta);
    if (tick_nz_ratio >= EQ_OVERLOAD_WATCH_HEALTHY_RATIO &&
        dropout_delta <= EQ_OVERLOAD_WATCH_HEALTHY_MAX_DROPOUTS) {
        ++state->reset_healthy_ticks;
        if (state->reset_healthy_ticks >= EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS) {
            state->retries = 0;
            state->exhausted_reported = false;
            state->reset_healthy_ticks = EQ_OVERLOAD_WATCH_RESET_HEALTHY_TICKS;
        }
    } else {
        state->reset_healthy_ticks = 0;
    }
}

bool eq_process_is_duplex_voice_candidate(const EqProcessAudioActivity* activity) {
    if (!activity) return false;
    // A VoiceProcessingIO unit (FaceTime/avconferenced, WhatsApp, Zoom, Teams, Discord) opens the
    // output device as its echo-cancellation reference, so the target shows up in the process's
    // input-scope device list next to the mic. Plain AUHAL apps (Hex dictation: mic capture plus an
    // output-only feedback chime) never list an output-only speaker as an input, so requiring the
    // reference keeps them in the tap. Verified on macOS 26.6 against the live HAL.
    return !activity->is_self && activity->process_object_id != 0 && activity->running_input &&
           activity->running_output && activity->has_input_device && activity->outputs_to_target &&
           activity->target_in_input_scope;
}

void eq_voice_exclusion_reset(EqVoiceExclusionPolicy* state) {
    if (!state) return;
    std::memset(state, 0, sizeof(*state));
}

namespace {

bool containsUInt32(const uint32_t* items, size_t count, uint32_t value) {
    if (!items || count == 0) return false;
    for (size_t i = 0; i < count; ++i) {
        if (items[i] == value) return true;
    }
    return false;
}

void sortUniqueBounded(const uint32_t* src, size_t src_count, uint32_t* dst, uint32_t& dst_count, uint32_t cap) {
    dst_count = 0;
    if (!src || src_count == 0 || !dst || cap == 0) return;
    std::vector<uint32_t> tmp;
    tmp.reserve(src_count);
    for (size_t i = 0; i < src_count; ++i) {
        if (src[i] != 0) tmp.push_back(src[i]);
    }
    std::sort(tmp.begin(), tmp.end());
    tmp.erase(std::unique(tmp.begin(), tmp.end()), tmp.end());
    const size_t n = std::min<size_t>(tmp.size(), cap);
    for (size_t i = 0; i < n; ++i) dst[i] = tmp[i];
    dst_count = static_cast<uint32_t>(n);
}

}  // namespace

EqTapExclusionUpdate eq_tap_exclusion_update_strategy(
    bool tap_live,
    bool in_place_rejected_this_session,
    const uint32_t* applied_ids,
    size_t applied_count,
    const uint32_t* desired_ids,
    size_t desired_count
) {
    uint32_t applied[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t desired[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t applied_n = 0;
    uint32_t desired_n = 0;
    sortUniqueBounded(applied_ids, applied_count, applied, applied_n, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
    sortUniqueBounded(desired_ids, desired_count, desired, desired_n, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
    if (applied_n == desired_n && std::equal(applied, applied + applied_n, desired)) {
        return EQ_TAP_EXCLUSION_UPDATE_NONE;
    }
    if (!tap_live || in_place_rejected_this_session) return EQ_TAP_EXCLUSION_UPDATE_REBUILD;
    return EQ_TAP_EXCLUSION_UPDATE_IN_PLACE;
}

void eq_voice_exclusion_mark_applied(
    EqVoiceExclusionPolicy* state,
    const uint32_t* applied_ids,
    size_t applied_count
) {
    if (!state) return;

    uint32_t normalized[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t normalized_count = 0;
    sortUniqueBounded(applied_ids, applied_count, normalized, normalized_count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);

    EqVoiceExclusionEntry next_entries[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t next_count = 0;
    const uint32_t existing_count = std::min<uint32_t>(state->count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);

    for (uint32_t i = 0; i < normalized_count; ++i) {
        const uint32_t id = normalized[i];
        EqVoiceExclusionEntry entry{};
        entry.process_object_id = id;
        entry.active_now = true;
        entry.inactive_since_ms = 0;
        for (uint32_t j = 0; j < existing_count; ++j) {
            if (state->entries[j].process_object_id == id) {
                entry = state->entries[j];
                break;
            }
        }
        next_entries[next_count++] = entry;
    }

    std::memset(state, 0, sizeof(*state));
    state->count = next_count;
    state->applied_count = normalized_count;
    for (uint32_t i = 0; i < next_count; ++i) state->entries[i] = next_entries[i];
    for (uint32_t i = 0; i < normalized_count; ++i) state->applied_ids[i] = normalized[i];
}

EqVoiceExclusionAction eq_voice_exclusion_evaluate(
    EqVoiceExclusionPolicy* state,
    const uint32_t* observed_ids,
    size_t observed_count,
    int64_t now_ms,
    int64_t* out_next_check_ms
) {
    if (out_next_check_ms) *out_next_check_ms = 0;
    if (!state) return EQ_VOICE_EXCLUSION_NO_CHANGE;

    uint32_t observed[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t norm_obs_count = 0;
    sortUniqueBounded(observed_ids, observed_count, observed, norm_obs_count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);

    const uint32_t applied_count = std::min<uint32_t>(state->applied_count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
    const uint32_t existing_count = std::min<uint32_t>(state->count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);

    EqVoiceExclusionEntry next[EQ_MAX_EXCLUDED_VOICE_PROCESSES]{};
    uint32_t next_count = 0;
    bool has_inactive_hold = false;
    int64_t min_remaining_ms = EQ_VOICE_CALL_EXIT_HOLD_MS;

    // 1. Update existing entries: refresh active ones, keep applied ones in exit-hold until expired,
    //    and drop non-applied transient entries immediately if they stopped.
    for (uint32_t i = 0; i < existing_count; ++i) {
        EqVoiceExclusionEntry entry = state->entries[i];
        if (entry.process_object_id == 0) continue;

        if (containsUInt32(observed, norm_obs_count, entry.process_object_id)) {
            entry.active_now = true;
            entry.inactive_since_ms = 0;
            if (next_count < EQ_MAX_EXCLUDED_VOICE_PROCESSES) next[next_count++] = entry;
            continue;
        }

        const bool was_applied = containsUInt32(state->applied_ids, applied_count, entry.process_object_id);
        if (!was_applied) {
            continue;
        }

        if (entry.active_now) {
            entry.active_now = false;
            entry.inactive_since_ms = now_ms;
        }

        const int64_t elapsed = now_ms >= entry.inactive_since_ms ? (now_ms - entry.inactive_since_ms) : 0;
        if (elapsed >= EQ_VOICE_CALL_EXIT_HOLD_MS) {
            continue;
        }

        const int64_t remaining = EQ_VOICE_CALL_EXIT_HOLD_MS - elapsed;
        if (!has_inactive_hold || remaining < min_remaining_ms) {
            min_remaining_ms = remaining;
        }
        has_inactive_hold = true;
        if (next_count < EQ_MAX_EXCLUDED_VOICE_PROCESSES) next[next_count++] = entry;
    }

    // 2. Add newly observed duplex voice processes.
    for (uint32_t i = 0; i < norm_obs_count; ++i) {
        const uint32_t id = observed[i];
        bool found = false;
        for (uint32_t j = 0; j < next_count; ++j) {
            if (next[j].process_object_id == id) {
                found = true;
                break;
            }
        }
        if (!found && next_count < EQ_MAX_EXCLUDED_VOICE_PROCESSES) {
            next[next_count++] = {.process_object_id = id, .active_now = true, .inactive_since_ms = 0};
        }
    }

    // Keep entries deterministically sorted by process_object_id.
    std::sort(next, next + next_count, [](const EqVoiceExclusionEntry& a, const EqVoiceExclusionEntry& b) {
        return a.process_object_id < b.process_object_id;
    });

    state->count = next_count;
    for (uint32_t i = 0; i < next_count; ++i) state->entries[i] = next[i];
    for (uint32_t i = next_count; i < EQ_MAX_EXCLUDED_VOICE_PROCESSES; ++i) state->entries[i] = {};

    // Compare desired set against currently applied set.
    bool has_addition = false;
    bool has_removal = false;
    for (uint32_t i = 0; i < next_count; ++i) {
        if (!containsUInt32(state->applied_ids, applied_count, next[i].process_object_id)) {
            has_addition = true;
        }
    }
    for (uint32_t i = 0; i < applied_count; ++i) {
        bool still_desired = false;
        for (uint32_t j = 0; j < next_count; ++j) {
            if (next[j].process_object_id == state->applied_ids[i]) {
                still_desired = true;
                break;
            }
        }
        if (!still_desired) {
            has_removal = true;
        }
    }

    if (has_addition) return EQ_VOICE_EXCLUSION_ENTER;
    if (has_removal) return EQ_VOICE_EXCLUSION_EXIT;
    if (has_inactive_hold) {
        if (out_next_check_ms) *out_next_check_ms = min_remaining_ms;
        return EQ_VOICE_EXCLUSION_WAIT_EXIT_HOLD;
    }
    return EQ_VOICE_EXCLUSION_NO_CHANGE;
}

size_t eq_voice_exclusion_desired_ids(
    const EqVoiceExclusionPolicy* state,
    uint32_t* out_ids,
    size_t max_ids
) {
    if (!state) return 0;
    const uint32_t count = std::min<uint32_t>(state->count, EQ_MAX_EXCLUDED_VOICE_PROCESSES);
    if (!out_ids) return count;
    const size_t n = std::min<size_t>(count, max_ids);
    for (size_t i = 0; i < n; ++i) {
        out_ids[i] = state->entries[i].process_object_id;
    }
    return n;
}

}  // extern "C"
