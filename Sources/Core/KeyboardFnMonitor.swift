import Cocoa
import CoreGraphics
import Foundation

/// Monitors standalone keyboard Fn/Globe hold events.
/// - In GUI app mode (`NSApp != nil`), uses `NSEvent.addGlobalMonitorForEvents` (the same
///   reliable path used by SayAll across Apple keyboards, Keychron, Karabiner, etc.).
/// - In pure headless CLI mode (`NSApp == nil`), falls back to a listen-only `CGEventTap`.
public final class KeyboardFnMonitor {
    public var onFnStateChanged: ((Bool) -> Void)?
    public var onComboKeyPressed: (() -> Void)?
    public var onLog: ((String) -> Void)?

    public private(set) var isRunning = false
    public private(set) var isFnHeld = false

    // AppKit global/local monitors
    private var globalFlagsMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localFlagsMonitor: Any?
    private var localKeyDownMonitor: Any?

    // CLI fallback CGEventTap
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public init() {}

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        if isRunning { return true }

        if NSApp != nil {
            globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.handleNSEventFlags(event.modifierFlags)
            }
            globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                self?.handleKeyDown()
            }
            localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                self?.handleNSEventFlags(event.modifierFlags)
                return event
            }
            localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleKeyDown()
                return event
            }
            isRunning = (globalFlagsMonitor != nil)
            if isRunning {
                onLog?("KeyboardFnMonitor started (NSEvent monitor)")
            } else {
                onLog?("KeyboardFnMonitor WARNING: failed to register NSEvent global monitor")
            }
            return isRunning
        }

        // Headless CLI fallback via CGEventTap
        let mask = CGEventMask(
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)
        )
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: keyboardFnTapCallback,
            userInfo: refCon
        ) else {
            onLog?("KeyboardFnMonitor: CGEventTap creation failed (Input Monitoring required)")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        self.isRunning = true
        onLog?("KeyboardFnMonitor started (CGEventTap)")
        return true
    }

    public func stop() {
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }

        isRunning = false
        if isFnHeld {
            isFnHeld = false
            onFnStateChanged?(false)
        }
    }

    private func handleKeyDown() {
        if isFnHeld {
            onComboKeyPressed?()
        }
    }

    private func handleNSEventFlags(_ flags: NSEvent.ModifierFlags) {
        let fnDown = flags.contains(.function)
        let otherMods: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        updateFnState(fnDown: fnDown, hasOtherMods: !flags.intersection(otherMods).isEmpty)
    }

    fileprivate func handleCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }
        if type == .keyDown {
            handleKeyDown()
            return
        }
        guard type == .flagsChanged else { return }
        let flags = event.flags
        let fnDown = flags.contains(.maskSecondaryFn)
        let otherMods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        updateFnState(fnDown: fnDown, hasOtherMods: !flags.intersection(otherMods).isEmpty)
    }

    private func updateFnState(fnDown: Bool, hasOtherMods: Bool) {
        if fnDown && !hasOtherMods {
            if !isFnHeld {
                isFnHeld = true
                onFnStateChanged?(true)
            }
        } else {
            if isFnHeld {
                isFnHeld = false
                onFnStateChanged?(false)
            }
        }
    }
}

private func keyboardFnTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if let refcon {
        let monitor = Unmanaged<KeyboardFnMonitor>.fromOpaque(refcon).takeUnretainedValue()
        monitor.handleCGEvent(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}
