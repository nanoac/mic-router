import Foundation

public enum RoutingMode: String, CaseIterable {
    /// Recommended: Keep system default input untouched (physical mic) and set voice input app
    /// (e.g. WeType) to `MiRemoteV 2ch`. Remote voice goes straight from SayAll -> MiRemoteV 2ch
    /// with 0ms delay / 0 pop / 0 speaker leak. Holding keyboard Fn bridges physical mic -> MiRemoteV 2ch.
    case audioBridge = "bridge"

    /// Legacy compatibility: Temporarily switch macOS system default input device while holding
    /// the Xiaomi remote voice button. Useful for apps that cannot select a fixed microphone.
    case defaultInputSwitch = "switch"
}

public struct MicRouterState: Equatable {
    public var isEnabled: Bool
    public var mode: RoutingMode
    public var hasInputMonitoringPermission: Bool
    public var hasMicrophonePermission: Bool
    public var isRemoteConnected: Bool
    public var remoteDeviceName: String?
    public var isVoiceActive: Bool
    public var isKeyboardBridgeActive: Bool
    public var activeRemoteMicName: String?
    public var savedInputName: String?

    /// Backwards-compatible alias for input monitoring check.
    public var hasPermission: Bool { hasInputMonitoringPermission }
}

public final class MicRouterEngine {
    public let hidMonitor: RemoteHIDMonitor
    public let keyboardFnMonitor: KeyboardFnMonitor
    private let audioBridge = AudioBridge()

    public var mode: RoutingMode = .audioBridge {
        didSet {
            guard mode != oldValue else { return }
            stopActiveSessions(reason: "Mode changed to \(mode.rawValue)")
            if mode == .audioBridge && hidMonitor.isRunning {
                _ = keyboardFnMonitor.start()
            } else if mode == .defaultInputSwitch {
                keyboardFnMonitor.stop()
            }
            emitState()
        }
    }

    public var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                stopActiveSessions(reason: "Disabled")
            }
            emitState()
        }
    }

    /// `nil` means auto-detect from SayAll preferences or known virtual mics.
    public var remoteMicOverride: String? {
        didSet { emitState() }
    }

    /// Tail delay after releasing voice key / Fn before stopping bridge or restoring previous mic.
    public var restoreDelay: TimeInterval = 0.4

    /// Short debounce on keyboard Fn to avoid opening mic on Fn+key shortcuts or remote-mapped Fn.
    public var fnDebounceDelay: TimeInterval = 0.12

    /// Safety timeout in case a Bluetooth key-up packet is ever lost.
    public var maxHoldDuration: TimeInterval = 120.0

    public var onLog: ((String) -> Void)?
    public var onStateChanged: ((MicRouterState) -> Void)?

    // Remote state
    private var isRemoteKeyHeld = false
    private var lastRemoteEventTime: Date = .distantPast
    private var isRemoteVoiceActive = false

    // Legacy switch mode state
    private var savedInputUID: String?
    private var savedInputName: String?
    private var pendingRestore: DispatchWorkItem?
    private var safetyTimer: DispatchWorkItem?

    // Bridge mode state
    private var pendingFnStart: DispatchWorkItem?
    private var pendingBridgeStop: DispatchWorkItem?
    private var bridgeSafetyTimer: DispatchWorkItem?
    private var comboCancelledCurrentFn = false

    public init(hidConfig: RemoteHIDConfig = .xiaomiRC003, mode: RoutingMode = .audioBridge) {
        self.hidMonitor = RemoteHIDMonitor(config: hidConfig)
        self.keyboardFnMonitor = KeyboardFnMonitor()
        self.mode = mode
        setupCallbacks()
    }

    private func setupCallbacks() {
        hidMonitor.onLog = { [weak self] msg in self?.log(msg) }
        keyboardFnMonitor.onLog = { [weak self] msg in self?.log(msg) }
        audioBridge.onLog = { [weak self] msg in self?.log(msg) }

        hidMonitor.onConnectionChanged = { [weak self] connected, _ in
            guard let self else { return }
            if !connected {
                self.isRemoteKeyHeld = false
                self.restoreDefaultInput(reason: "Remote disconnected")
                if self.isRemoteVoiceActive {
                    self.isRemoteVoiceActive = false
                }
            }
            self.emitState()
        }

        hidMonitor.onVoiceKeyChanged = { [weak self] pressed in
            guard let self else { return }
            self.lastRemoteEventTime = Date()
            self.isRemoteKeyHeld = pressed
            if pressed {
                self.onRemoteVoiceDown()
            } else {
                self.onRemoteVoiceUp()
            }
        }

        keyboardFnMonitor.onFnStateChanged = { [weak self] pressed in
            guard let self else { return }
            if pressed {
                self.onKeyboardFnDown()
            } else {
                self.onKeyboardFnUp()
            }
        }

        keyboardFnMonitor.onComboKeyPressed = { [weak self] in
            guard let self else { return }
            self.comboCancelledCurrentFn = true
            self.pendingFnStart?.cancel()
            self.pendingFnStart = nil
            if self.audioBridge.isRunning {
                self.stopAudioBridge(reason: "Fn shortcut detected", fadeOut: false)
            }
        }
    }

    public func currentState() -> MicRouterState {
        let resolvedRemote = AudioDeviceManager.resolveRemoteMic(overrideQuery: remoteMicOverride)
        return MicRouterState(
            isEnabled: isEnabled,
            mode: mode,
            hasInputMonitoringPermission: RemoteHIDMonitor.hasInputMonitoringPermission,
            hasMicrophonePermission: AudioDeviceManager.hasMicrophonePermission,
            isRemoteConnected: hidMonitor.isConnected,
            remoteDeviceName: hidMonitor.connectedDeviceName,
            isVoiceActive: isRemoteVoiceActive || audioBridge.isRunning,
            isKeyboardBridgeActive: audioBridge.isRunning,
            activeRemoteMicName: resolvedRemote?.name,
            savedInputName: savedInputName
        )
    }

    /// Starts HID monitoring (and keyboard Fn monitoring in bridge mode).
    @discardableResult
    public func start(recoverStuckVirtualMic: Bool = true) -> Bool {
        if recoverStuckVirtualMic {
            recoverIfStuckOnRemoteMic()
        }
        let hidOK = hidMonitor.start()
        if hidOK && mode == .audioBridge {
            let fnOK = keyboardFnMonitor.start()
            if !fnOK {
                log("WARNING: KeyboardFnMonitor could not start (Input Monitoring required)")
            }
        }
        emitState()
        return hidOK
    }

    public func stop() {
        stopActiveSessions(reason: "Stopped")
        keyboardFnMonitor.stop()
        hidMonitor.stop()
        emitState()
    }

    public func stopActiveSessions(reason: String) {
        pendingFnStart?.cancel()
        pendingFnStart = nil
        stopAudioBridge(reason: reason, fadeOut: false)
        restoreDefaultInput(reason: reason)
        if isRemoteVoiceActive {
            isRemoteVoiceActive = false
        }
    }

    /// If the system default input was left on the virtual remote mic (e.g. after a crash),
    /// restore it to the best available physical microphone.
    public func recoverIfStuckOnRemoteMic() {
        guard let remoteMic = AudioDeviceManager.resolveRemoteMic(overrideQuery: remoteMicOverride),
              let current = AudioDeviceManager.defaultInputDevice(),
              current.uid == remoteMic.uid else {
            return
        }
        if let physical = AudioDeviceManager.bestPhysicalFallback(excludingUID: remoteMic.uid) {
            if AudioDeviceManager.setDefaultInputDevice(physical.id) {
                log("Startup recovery -> switched default input from '\(current.name)' to '\(physical.name)'")
            }
        }
    }

    // MARK: - Xiaomi Remote Voice Key Handling

    private func onRemoteVoiceDown() {
        guard isEnabled else { return }

        // Always abort any keyboard Fn bridge immediately so physical mic never mixes into remote audio
        pendingFnStart?.cancel()
        pendingFnStart = nil
        if audioBridge.isRunning {
            stopAudioBridge(reason: "Remote voice preempted", fadeOut: false)
        }

        switch mode {
        case .audioBridge:
            // Zero CoreAudio changes: SayAll streams straight to MiRemoteV 2ch with 0ms delay!
            if !isRemoteVoiceActive {
                isRemoteVoiceActive = true
                log("Remote Voice DOWN (bridge mode -> SayAll direct to virtual mic, no default_input switch)")
                emitState()
            }

        case .defaultInputSwitch:
            switchDefaultInputToRemote()
        }
    }

    private func onRemoteVoiceUp() {
        switch mode {
        case .audioBridge:
            guard isRemoteVoiceActive else { return }
            isRemoteVoiceActive = false
            log("Remote Voice UP (bridge mode)")
            emitState()

        case .defaultInputSwitch:
            guard isRemoteVoiceActive else { return }
            pendingRestore?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.restoreDefaultInput(reason: "Voice UP")
            }
            pendingRestore = work
            DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: work)
        }
    }

    // MARK: - Keyboard Fn Handling (Audio Bridge Mode)

    private func onKeyboardFnDown() {
        guard isEnabled, mode == .audioBridge else { return }
        comboCancelledCurrentFn = false

        // Ignore Fn events generated by the Xiaomi remote itself
        if isRemoteKeyHeld || Date().timeIntervalSince(lastRemoteEventTime) < 0.2 {
            return
        }

        pendingBridgeStop?.cancel()
        pendingBridgeStop = nil

        if audioBridge.isRunning { return }

        pendingFnStart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.isEnabled, self.mode == .audioBridge else { return }
            guard self.keyboardFnMonitor.isFnHeld, !self.comboCancelledCurrentFn else { return }
            guard !self.isRemoteKeyHeld, Date().timeIntervalSince(self.lastRemoteEventTime) >= 0.15 else { return }
            self.startAudioBridge()
        }
        pendingFnStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + fnDebounceDelay, execute: work)
    }

    private func onKeyboardFnUp() {
        pendingFnStart?.cancel()
        pendingFnStart = nil
        comboCancelledCurrentFn = false

        guard mode == .audioBridge, audioBridge.isRunning else { return }

        pendingBridgeStop?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopAudioBridge(reason: "Keyboard Fn UP", fadeOut: true)
        }
        pendingBridgeStop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: work)
    }

    private func startAudioBridge() {
        guard !audioBridge.isRunning else { return }

        guard AudioDeviceManager.hasMicrophonePermission else {
            log("ERROR: Microphone permission required for Audio Bridge mode")
            emitState()
            return
        }

        guard let target = AudioDeviceManager.resolveRemoteMic(overrideQuery: remoteMicOverride) else {
            log("ERROR: target virtual mic not found (install MiRemoteV 2ch or set --remote-uid)")
            return
        }

        guard let source = AudioDeviceManager.resolvePhysicalSource(excludingUID: target.uid) else {
            log("ERROR: no physical microphone available to bridge")
            return
        }

        if audioBridge.start(source: source, target: target) {
            scheduleBridgeSafetyTimeout()
            emitState()
        }
    }

    private func stopAudioBridge(reason: String, fadeOut: Bool) {
        pendingBridgeStop?.cancel()
        pendingBridgeStop = nil
        bridgeSafetyTimer?.cancel()
        bridgeSafetyTimer = nil

        guard audioBridge.isRunning else { return }
        log("Stopping AudioBridge (\(reason))...")
        audioBridge.stop(fadeOut: fadeOut)
        emitState()
    }

    private func scheduleBridgeSafetyTimeout() {
        bridgeSafetyTimer?.cancel()
        guard maxHoldDuration > 0 else { return }
        let timer = DispatchWorkItem { [weak self] in
            self?.stopAudioBridge(reason: "Safety timeout (\(Int(self?.maxHoldDuration ?? 0))s)", fadeOut: true)
        }
        bridgeSafetyTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + maxHoldDuration, execute: timer)
    }

    // MARK: - Legacy Default-Input Switch Mode

    private func switchDefaultInputToRemote() {
        pendingRestore?.cancel()
        pendingRestore = nil

        if isRemoteVoiceActive { return }

        guard let remoteMic = AudioDeviceManager.resolveRemoteMic(overrideQuery: remoteMicOverride) else {
            log("ERROR: no target virtual mic found (install MiRemoteV 2ch or set --remote-uid)")
            return
        }

        let current = AudioDeviceManager.defaultInputDevice()
        if let cur = current, cur.uid != remoteMic.uid {
            savedInputUID = cur.uid
            savedInputName = cur.name
        }

        if current?.id != remoteMic.id {
            if AudioDeviceManager.setDefaultInputDevice(remoteMic.id) {
                log("Voice DOWN -> '\(remoteMic.name)' (saved: '\(current?.name ?? "none")')")
            } else {
                log("ERROR: failed to set default input to '\(remoteMic.name)'")
                return
            }
        } else {
            log("Voice DOWN -> already on '\(remoteMic.name)'")
        }

        isRemoteVoiceActive = true
        scheduleSwitchSafetyTimeout()
        emitState()
    }

    public func restoreDefaultInput(reason: String) {
        pendingRestore?.cancel()
        pendingRestore = nil
        safetyTimer?.cancel()
        safetyTimer = nil

        guard mode == .defaultInputSwitch, isRemoteVoiceActive else { return }
        isRemoteVoiceActive = false

        let remoteUID = AudioDeviceManager.resolveRemoteMic(overrideQuery: remoteMicOverride)?.uid ?? ""
        let target: AudioInputDevice?
        if let savedUID = savedInputUID, let found = AudioDeviceManager.findInputDevice(matching: savedUID) {
            target = found
        } else {
            target = AudioDeviceManager.bestPhysicalFallback(excludingUID: remoteUID)
        }

        guard let restoreDev = target else {
            log("\(reason) -> WARNING: no physical microphone available to restore")
            emitState()
            return
        }

        if AudioDeviceManager.defaultInputDevice()?.id != restoreDev.id {
            if AudioDeviceManager.setDefaultInputDevice(restoreDev.id) {
                log("\(reason) -> restored '\(restoreDev.name)'")
            } else {
                log("\(reason) -> ERROR: failed to restore '\(restoreDev.name)'")
            }
        }
        emitState()
    }

    private func scheduleSwitchSafetyTimeout() {
        safetyTimer?.cancel()
        guard maxHoldDuration > 0 else { return }
        let timer = DispatchWorkItem { [weak self] in
            self?.restoreDefaultInput(reason: "Safety timeout (\(Int(self?.maxHoldDuration ?? 0))s)")
        }
        safetyTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + maxHoldDuration, execute: timer)
    }

    private func emitState() {
        onStateChanged?(currentState())
    }

    private func log(_ msg: String) {
        onLog?(msg)
    }
}
