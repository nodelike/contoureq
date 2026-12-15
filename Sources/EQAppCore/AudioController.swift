import Combine
import EQCoreC
import Foundation
import os

// MARK: - Telemetry model (isolated 30 Hz updates)

/// Fast-changing engine readings, isolated from `AudioController` so 30 Hz meter ticks
/// only redraw the telemetry, preamp, and per-band level meter views.
@MainActor
public final class TelemetryModel: ObservableObject {
    @Published public private(set) var value = EngineTelemetry()

    private static let meterFallDbPerSecond: Float = 30
    private static let clipHold: TimeInterval = 1.5

    private var lastUpdate: TimeInterval?
    private var clipHoldUntil: TimeInterval = 0

    public init() {}

    func clearBandLevels() {
        let silent = [Float](repeating: EngineTelemetry.silenceDb, count: EQBands.count)
        guard value.bandLevelsDbfs != silent else { return }
        var next = value
        next.bandLevelsDbfs = silent
        value = next
    }

    func update(with metrics: EqMetrics, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let elapsed = Float(max(now - (lastUpdate ?? now), 0))
        lastUpdate = now

        let isRunning = EngineStatus(metrics.status) == .running
        var next = EngineTelemetry()
        next.sampleRate = metrics.sample_rate
        next.bufferFrames = Int(metrics.buffer_frames)
        next.outputLatencyMs = metrics.output_latency_ms
        next.totalLatencyMs = metrics.estimated_total_latency_ms
        next.effectivePreampDb = metrics.effective_preamp_db

        if isRunning {
            if metrics.clipping_prevented {
                clipHoldUntil = now + Self.clipHold
            }
            next.inputPeakDb = meterLevel(metrics.input_peak_dbfs, previous: value.inputPeakDb, elapsed: elapsed)
            next.outputPeakDb = meterLevel(metrics.output_peak_dbfs, previous: value.outputPeakDb, elapsed: elapsed)
            let rawBands = floats(fromCArray: metrics.band_levels_dbfs)
            next.bandLevelsDbfs = (0..<EQBands.count).map { index in
                guard index < rawBands.count, rawBands[index].isFinite else {
                    return EngineTelemetry.silenceDb
                }
                return max(rawBands[index], EngineTelemetry.silenceDb)
            }
            next.clippingPrevented = now < clipHoldUntil
        } else {
            clipHoldUntil = 0
        }

        if next != value {
            value = next
        }
    }

    /// Instant attack, smooth linear decay.
    private func meterLevel(_ peak: Float, previous: Float, elapsed: Float) -> Float {
        let current = peak.isFinite ? peak : EngineTelemetry.silenceDb
        let fallen = previous - Self.meterFallDbPerSecond * elapsed
        return max(current, fallen, EngineTelemetry.silenceDb)
    }
}

// MARK: - Synchronous device-switch resolver & C callback bridge

private struct ResolverState: Sendable {
    var snapshot: ProfileResolverSnapshot
    var isBypassed: Bool

    func params(for device: OutputDevice) -> EqParams {
        snapshot.profileForDevice(uid: device.uid, name: device.name).toCParams(bypass: isBypassed)
    }
}

/// Opaque `ctx` handed to the C engine. Retained via one `Unmanaged` reference until
/// `eq_engine_destroy` completes, while holding only a weak reference to `AudioController`.
///
/// The leaf `OSAllocatedUnfairLock` resolves `EqParams` synchronously on the engine's control
/// queue before `AudioDeviceStart` without ever waiting on `@MainActor`, preventing both
/// wrong-EQ transients on device switches and deadlocks with `eq_engine_destroy`.
private final class EngineCallbackContext: @unchecked Sendable {
    @MainActor weak var controller: AudioController?
    private let resolver: OSAllocatedUnfairLock<ResolverState>

    init(snapshot: ProfileResolverSnapshot, isBypassed: Bool) {
        resolver = OSAllocatedUnfairLock(initialState: ResolverState(snapshot: snapshot, isBypassed: isBypassed))
    }

    func update(snapshot: ProfileResolverSnapshot, isBypassed: Bool) {
        resolver.withLock { state in
            state.snapshot = snapshot
            state.isBypassed = isBypassed
        }
    }

    func resolveParams(for device: OutputDevice) -> EqParams {
        resolver.withLock { $0.params(for: device) }
    }
}

// File-scope `@convention(c)` trampolines carry no actor isolation because the C engine
// invokes them from its serial control/notification queues.

private let engineDeviceDidChange: @convention(c) (
    UnsafePointer<EqDeviceInfo>?,
    UnsafeMutablePointer<EqParams>?,
    UnsafeMutableRawPointer?
) -> Bool = { devicePointer, outParams, opaque in
    guard let opaque, let devicePointer else { return false }
    let context = Unmanaged<EngineCallbackContext>.fromOpaque(opaque).takeUnretainedValue()
    let device = OutputDevice(devicePointer.pointee)
    let resolved = context.resolveParams(for: device)
    let applied: Bool
    if let outParams {
        outParams.pointee = resolved
        applied = true
    } else {
        applied = false
    }

    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            context.controller?.engineDidChangeDevice(device)
        }
    }
    return applied
}

private let engineStatusDidChange: @convention(c) (
    EqEngineStatus,
    UnsafePointer<CChar>?,
    UnsafeMutableRawPointer?
) -> Void = { status, messagePointer, opaque in
    guard let opaque else { return }
    let context = Unmanaged<EngineCallbackContext>.fromOpaque(opaque).takeUnretainedValue()
    let message = messagePointer.map { String(cString: $0) } ?? ""
    let newStatus = EngineStatus(status)

    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            context.controller?.engineDidChangeStatus(newStatus, message: message)
        }
    }
}

private let engineEventDidOccur: @convention(c) (
    UnsafePointer<EqEngineEvent>?,
    UnsafeMutableRawPointer?
) -> Void = { eventPointer, opaque in
    guard let opaque, let eventPointer else { return }
    let context = Unmanaged<EngineCallbackContext>.fromOpaque(opaque).takeUnretainedValue()
    let event = DiagnosticEvent(eventPointer.pointee)

    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            context.controller?.engineDidEmitEvent(event)
        }
    }
}

// MARK: - AudioController

/// Bridges the C audio engine (`EqEngine`), `ProfileStore`, and the SwiftUI interface.
///
/// Call `start()` once at launch and `shutdown()` before process exit.
@MainActor
public final class AudioController: ObservableObject {
    private enum DefaultsKey {
        static let bufferFrames = "targetBufferFrames"
        static let bypass = "eqBypassed"
    }

    private static let visiblePollInterval: TimeInterval = 1.0 / 30.0
    private static let hiddenPollInterval: TimeInterval = 1.0
    private static let diagnosticsHeartbeatInterval: TimeInterval = 15.0

    public let profileStore: ProfileStore
    public let telemetry = TelemetryModel()
    public let diagnostics: DiagnosticsRecorder

    @Published public private(set) var activeProfile: EQProfile
    @Published public private(set) var currentDevice: OutputDevice?
    @Published public private(set) var engineStatus: EngineStatus = .stopped
    @Published public private(set) var lastError = ""
    /// Combined filter response in dB, aligned with the 10 fader columns.
    @Published public private(set) var responseCurve: [Float] = []
    @Published public private(set) var isPopoverVisible = false
    @Published private var dismissedVirtualDeviceUIDs: Set<String> = []

    @Published public var isBypassed: Bool {
        didSet {
            guard isBypassed != oldValue else { return }
            defaults.set(isBypassed, forKey: DefaultsKey.bypass)
            applyActiveProfile()
        }
    }

    @Published public var bufferFrames: BufferFrames {
        didSet {
            guard bufferFrames != oldValue else { return }
            defaults.set(bufferFrames.rawValue, forKey: DefaultsKey.bufferFrames)
            if let engine {
                eq_engine_set_buffer_frames(engine, UInt32(bufferFrames.rawValue))
                persistDiagnosticState()
            }
        }
    }

    private let defaults: UserDefaults
    private let callbackState: EngineCallbackContext
    private var engine: OpaquePointer?
    private var callbackContext: Unmanaged<EngineCallbackContext>?
    private var pollTimer: Timer?
    private var diagnosticsHeartbeatTimer: Timer?
    private var curveSampleRate: Double = 48_000
    private var storeObservation: AnyCancellable?
    private var reloadObservation: AnyCancellable?

    public init(
        profileStore: ProfileStore? = nil,
        defaults: UserDefaults = .standard,
        diagnostics: DiagnosticsRecorder = DiagnosticsRecorder()
    ) {
        let store = profileStore ?? ProfileStore()
        self.profileStore = store
        self.defaults = defaults
        self.diagnostics = diagnostics

        let initialBuffer = BufferFrames(rawValue: defaults.integer(forKey: DefaultsKey.bufferFrames)) ?? .default
        let initialBypass = defaults.bool(forKey: DefaultsKey.bypass)
        bufferFrames = initialBuffer
        isBypassed = initialBypass
        activeProfile = store.flatProfile
        callbackState = EngineCallbackContext(snapshot: store.resolverSnapshot(), isBypassed: initialBypass)
        callbackState.controller = self

        storeObservation = store.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        reloadObservation = store.externalReloadPublisher.sink { [weak self] in
            self?.handleExternalProfileReload()
        }
        refreshResponseCurve()
    }

    // MARK: - Derived state

    public var isEnabled: Bool {
        get { !isBypassed }
        set { isBypassed = !newValue }
    }

    public var isUsingVirtualDevice: Bool {
        currentDevice?.isVirtualRoute ?? false
    }

    public var showsVirtualDeviceTip: Bool {
        guard isUsingVirtualDevice, let uid = currentDevice?.uid else { return false }
        return !dismissedVirtualDeviceUIDs.contains(uid)
    }

    public func dismissVirtualDeviceTip() {
        guard let uid = currentDevice?.uid else { return }
        dismissedVirtualDeviceUIDs.insert(uid)
    }

    // MARK: - Lifecycle

    public func start() {
        guard engine == nil else { return }
        guard let created = eq_engine_create() else {
            engineStatus = .error
            lastError = "The audio engine couldn't be created."
            return
        }
        engine = created

        syncResolverSnapshot()
        let retained = Unmanaged.passRetained(callbackState)
        callbackContext = retained
        eq_engine_set_device_change_callback(created, engineDeviceDidChange, retained.toOpaque())
        eq_engine_set_status_change_callback(created, engineStatusDidChange, retained.toOpaque())
        eq_engine_set_event_callback(created, engineEventDidOccur, retained.toOpaque())
        eq_engine_set_band_metering(created, isPopoverVisible)

        // Push initial parameters before starting IO so the first buffer is already equalised.
        refreshOutputDevice()
        applyActiveProfile()
        startEngine()
        schedulePolling()
        scheduleDiagnosticsHeartbeat()
        persistDiagnosticState()
    }

    /// Stops and destroys the engine and flushes pending profile edits. Safe to call twice.
    public func shutdown() {
        pollTimer?.invalidate()
        pollTimer = nil
        diagnosticsHeartbeatTimer?.invalidate()
        diagnosticsHeartbeatTimer = nil

        if let engine {
            eq_engine_set_device_change_callback(engine, nil, nil)
            eq_engine_set_status_change_callback(engine, nil, nil)
            eq_engine_set_event_callback(engine, nil, nil)
            eq_engine_stop(engine)
            eq_engine_destroy(engine)
            self.engine = nil
        }
        callbackContext?.release()
        callbackContext = nil

        engineStatus = .stopped
        persistDiagnosticState()
        diagnostics.flush()
        profileStore.flush()
    }

    public func restartEngine() {
        guard engine != nil else {
            start()
            return
        }
        applyActiveProfile()
        startEngine()
    }

    private func startEngine() {
        guard let engine else { return }
        _ = eq_engine_start(engine, UInt32(bufferFrames.rawValue))
        pollMetrics()
    }

    // MARK: - Popover visibility & metrics

    public func setPopoverVisible(_ visible: Bool) {
        guard visible != isPopoverVisible else { return }
        isPopoverVisible = visible

        if let engine {
            eq_engine_set_band_metering(engine, visible)
        }

        if visible {
            refreshOutputDevice()
            // Retries a failed engine, picking up Audio Capture permission granted in System Settings.
            if engineStatus.hasFailed {
                restartEngine()
            }
            pollMetrics()
        } else {
            telemetry.clearBandLevels()
            profileStore.flush()
        }

        if engine != nil {
            schedulePolling()
        }
    }

    private func schedulePolling() {
        pollTimer?.invalidate()
        let interval = isPopoverVisible ? Self.visiblePollInterval : Self.hiddenPollInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollMetrics()
            }
        }
        timer.tolerance = interval * (isPopoverVisible ? 0.1 : 0.5)
        // `.common` keeps meters responsive while a menu is open or a fader is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func pollMetrics() {
        guard let engine else { return }
        var metrics = EqMetrics()
        eq_engine_get_metrics(engine, &metrics)

        telemetry.update(with: metrics)

        let status = EngineStatus(metrics.status)
        if status != engineStatus {
            engineStatus = status
        }

        let error = string(fromCCharArray: metrics.last_error)
        if !error.isEmpty {
            if error != lastError { lastError = error }
        } else if status == .running, !lastError.isEmpty {
            lastError = ""
        }

        if metrics.sample_rate > 0, metrics.sample_rate != curveSampleRate {
            curveSampleRate = metrics.sample_rate
            refreshResponseCurve()
        }
    }

    // MARK: - Engine callbacks & external config hot-reload

    fileprivate func engineDidChangeDevice(_ device: OutputDevice) {
        guard engine != nil else { return }
        adopt(device)
        pollMetrics()
    }

    fileprivate func engineDidChangeStatus(_ status: EngineStatus, message: String) {
        guard engine != nil else { return }
        if status != engineStatus {
            engineStatus = status
        }
        if status == .running {
            pollMetrics()
        } else if status == .stopped {
            if !lastError.isEmpty { lastError = "" }
        } else if status.hasFailed, !message.isEmpty, message != lastError {
            lastError = message
        }
    }

    fileprivate func engineDidEmitEvent(_ event: DiagnosticEvent) {
        let snapshot = makeDiagnosticSnapshot()
        diagnostics.recordEvent(event, updatedState: snapshot)
    }

    private func scheduleDiagnosticsHeartbeat() {
        diagnosticsHeartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: Self.diagnosticsHeartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.persistDiagnosticState()
            }
        }
        timer.tolerance = 2.0
        RunLoop.main.add(timer, forMode: .common)
        diagnosticsHeartbeatTimer = timer
    }

    private func persistDiagnosticState() {
        diagnostics.writeState(makeDiagnosticSnapshot())
    }

    private func makeDiagnosticSnapshot() -> DiagnosticStateSnapshot {
        var metrics = EqMetrics()
        if let engine {
            eq_engine_get_metrics(engine, &metrics)
        } else {
            metrics.status = EQ_STATUS_STOPPED
            metrics.input_peak_dbfs = EngineTelemetry.silenceDb
            metrics.output_peak_dbfs = EngineTelemetry.silenceDb
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? "dev"

        let deviceSnapshot: DiagnosticStateSnapshot.DeviceInfo?
        if let device = currentDevice {
            deviceSnapshot = .init(
                uid: device.uid,
                name: device.name,
                connection: device.connection.diagnosticName,
                sampleRate: metrics.sample_rate > 0 ? metrics.sample_rate : device.sampleRate,
                isVirtual: device.isVirtual
            )
        } else {
            let uid = string(fromCCharArray: metrics.active_device_uid)
            let name = string(fromCCharArray: metrics.active_device_name)
            deviceSnapshot = uid.isEmpty ? nil : .init(
                uid: uid,
                name: name.isEmpty ? uid : name,
                connection: "other",
                sampleRate: metrics.sample_rate,
                isVirtual: false
            )
        }

        let effectiveStatus = engine != nil ? EngineStatus(metrics.status) : engineStatus
        let metricError = string(fromCCharArray: metrics.last_error)
        let resolvedError = !metricError.isEmpty ? metricError : lastError

        return DiagnosticStateSnapshot(
            pid: ProcessInfo.processInfo.processIdentifier,
            appVersion: version,
            updatedAt: DiagnosticsTimestamp.format(),
            status: effectiveStatus.diagnosticName,
            lastError: resolvedError,
            device: deviceSnapshot,
            latency: .init(
                sampleRate: metrics.sample_rate,
                requestedBufferFrames: bufferFrames.rawValue,
                effectiveBufferFrames: Int(metrics.buffer_frames),
                outputMs: metrics.output_latency_ms,
                totalMs: metrics.estimated_total_latency_ms
            ),
            health: .init(
                callbacks: metrics.callbacks_processed,
                nonzeroCallbacks: metrics.nonzero_callbacks,
                abruptZeroDropouts: metrics.abrupt_zero_dropouts,
                overloadCount: metrics.overload_count,
                recoveryCount: metrics.recovery_count,
                silentRecoveryCount: metrics.silent_recovery_count,
                desyncRecoveryCount: metrics.desync_recovery_count,
                signalActive: metrics.signal_active,
                inputPeakDb: metrics.input_peak_dbfs,
                outputPeakDb: metrics.output_peak_dbfs,
                clippingPrevented: metrics.clipping_prevented,
                excludedVoiceProcessCount: metrics.excluded_voice_process_count,
                excludedVoiceProcesses: string(fromCCharArray: metrics.excluded_voice_processes)
            ),
            profile: .init(
                id: activeProfile.id,
                name: activeProfile.name,
                headroomMode: activeProfile.headroomMode.rawValue,
                isBypassed: isBypassed,
                effectivePreampDb: metrics.effective_preamp_db
            )
        )
    }

    private func handleExternalProfileReload() {
        if let device = currentDevice {
            activeProfile = profileStore.profileForDevice(uid: device.uid, name: device.name)
        } else if let updated = profileStore.profile(id: activeProfile.id) {
            activeProfile = updated
        } else {
            activeProfile = profileStore.flatProfile
        }
        applyActiveProfile()
    }

    /// Simulates the exact synchronous C callback path invoked by `TapEngine` before `AudioDeviceStart`.
    nonisolated func invokeDeviceChangeCallback(for info: EqDeviceInfo) -> (applied: Bool, params: EqParams) {
        var deviceInfo = info
        var outParams = eq_params_default_flat()
        let applied = Unmanaged.passUnretained(callbackState).withOpaque { opaque in
            engineDeviceDidChange(&deviceInfo, &outParams, opaque)
        }
        return (applied, outParams)
    }

    // MARK: - Output device

    @discardableResult
    private func refreshOutputDevice() -> Bool {
        var info = EqDeviceInfo()
        guard eq_engine_get_default_output_device(&info) else { return false }
        let previousUID = currentDevice?.uid
        adopt(OutputDevice(info))
        return currentDevice?.uid != previousUID
    }

    /// Switches to the device's bound profile (or Flat for unseen devices) whenever output changes.
    func adopt(_ device: OutputDevice) {
        guard device != currentDevice else { return }
        let isNewOutput = device.uid != currentDevice?.uid
        currentDevice = device

        if device.sampleRate > 0 {
            curveSampleRate = device.sampleRate
        }

        if isNewOutput {
            activeProfile = profileStore.profileForDevice(uid: device.uid, name: device.name)
            applyActiveProfile()
        } else {
            refreshResponseCurve()
        }
    }

    // MARK: - Editing the active profile

    public var activeProfileID: String {
        get { activeProfile.id }
        set { selectProfile(id: newValue) }
    }

    public var headroomMode: HeadroomMode {
        get { activeProfile.headroomMode }
        set { editActiveProfile { $0.headroomMode = newValue } }
    }

    public var manualPreampDb: Float {
        get { activeProfile.manualPreampDb }
        set { editActiveProfile { $0.manualPreampDb = newValue } }
    }

    /// `nil` when the active profile's bandwidth matches no preset.
    public var bandwidthPreset: BandwidthPreset? {
        get { BandwidthPreset.allCases.first { $0.octaves == activeProfile.bandwidthOct } }
        set {
            guard let newValue else { return }
            editActiveProfile { $0.bandwidthOct = newValue.octaves }
        }
    }

    public func setGain(_ gainDb: Float, band: Int) {
        guard activeProfile.gainsDb.indices.contains(band) else { return }
        editActiveProfile { $0.gainsDb[band] = gainDb }
    }

    /// Applies an edit. Editing a built-in preset smoothly forks a personal profile named after
    /// the current output device and binds it so that output remembers its curve automatically.
    private func editActiveProfile(_ change: (inout EQProfile) -> Void) {
        var edited = activeProfile
        change(&edited)
        guard edited != activeProfile else { return }

        if edited.isProtected {
            let forkName = currentDevice?.name ?? "Custom"
            let created = profileStore.createProfile(name: forkName, from: edited)
            activate(created)
        } else {
            profileStore.updateProfile(edited)
            activeProfile = edited
            applyActiveProfile()
        }
    }

    // MARK: - Profile management

    /// Selects a profile and binds it to the current output device.
    public func selectProfile(id: String) {
        guard let profile = profileStore.profile(id: id) else { return }
        activate(profile)
    }

    public func createProfile(named name: String) {
        activate(profileStore.createProfile(name: name))
    }

    public func duplicateActiveProfile() {
        activate(profileStore.duplicateProfile(activeProfile))
    }

    public func renameActiveProfile(to name: String) {
        guard profileStore.renameProfile(id: activeProfile.id, name: name),
              let updated = profileStore.profile(id: activeProfile.id)
        else { return }
        activeProfile = updated
        syncResolverSnapshot()
    }

    public func resetActiveProfile() {
        guard profileStore.resetProfileToFlat(id: activeProfile.id),
              let updated = profileStore.profile(id: activeProfile.id)
        else { return }
        activeProfile = updated
        applyActiveProfile()
    }

    /// Deletes the active custom profile and returns the current output to Flat.
    public func deleteActiveProfile() {
        guard profileStore.deleteProfile(id: activeProfile.id) else { return }
        activate(profileStore.flatProfile)
    }

    private func activate(_ profile: EQProfile) {
        if let uid = currentDevice?.uid {
            profileStore.bindProfile(profile.id, toDeviceUID: uid)
        }
        activeProfile = profile
        applyActiveProfile()
    }

    // MARK: - DSP parameters & curve

    private func syncResolverSnapshot() {
        callbackState.update(snapshot: profileStore.resolverSnapshot(), isBypassed: isBypassed)
    }

    private func applyActiveProfile() {
        syncResolverSnapshot()
        if let engine {
            var params = activeProfile.toCParams(bypass: isBypassed)
            eq_engine_set_params(engine, &params)
        }
        refreshResponseCurve()
        if engine != nil {
            persistDiagnosticState()
        }
    }

    private func refreshResponseCurve() {
        let curve = ResponseCurve.magnitudes(
            params: activeProfile.toCParams(bypass: isBypassed),
            sampleRate: curveSampleRate
        )
        if curve != responseCurve {
            responseCurve = curve
        }
    }
}

private extension Unmanaged {
    func withOpaque<R>(_ body: (UnsafeMutableRawPointer) -> R) -> R {
        body(toOpaque())
    }
}
