import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// While Sopro is running, take the Globe/fn action away from macOS
/// (input-source HUD, emoji, system dictation) and give it back on quit.
enum GlobeKeyClaim {
    private static let domain = "com.apple.HIToolbox" as CFString
    private static let key = "AppleFnUsageType" as CFString
    private static let claimedKey = "sopro.globeClaimed"
    private static let savedValueKey = "sopro.globeSavedFnUsage"
    private static let savedPresentKey = "sopro.globeSavedFnUsagePresent"

    static func claim() {
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: claimedKey) {
            if let current = read() {
                defaults.set(current, forKey: savedValueKey)
                defaults.set(true, forKey: savedPresentKey)
            } else {
                defaults.set(false, forKey: savedPresentKey)
            }
            defaults.set(true, forKey: claimedKey)
        }
        write(0)
        reloadKeyboardSettings()
    }

    static func restore() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: claimedKey) else { return }
        if defaults.bool(forKey: savedPresentKey) {
            write(defaults.integer(forKey: savedValueKey))
        } else {
            write(nil)
        }
        defaults.set(false, forKey: claimedKey)
        reloadKeyboardSettings()
    }

    static var isDoNothing: Bool {
        read() == 0
    }

    private static func read() -> Int? {
        guard let value = CFPreferencesCopyValue(
            key,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else { return nil }
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    private static func write(_ value: Int?) {
        if let value {
            CFPreferencesSetValue(
                key,
                value as CFNumber,
                domain,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        } else {
            CFPreferencesSetValue(
                key,
                nil,
                domain,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static func reloadKeyboardSettings() {
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)

        let notify = CFNotificationCenterGetDistributedCenter()
        for name in [
            "com.apple.HIToolbox.keyboardChanged",
            "com.apple.Carbon.TISNotifyEnabledKeyboardInputSourcesChanged",
            "com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"
        ] {
            CFNotificationCenterPostNotification(
                notify,
                CFNotificationName(name as CFString),
                nil,
                nil,
                true
            )
        }

        let path = "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"
        if FileManager.default.isExecutableFile(atPath: path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-u"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
        }

        // TextInputSwitcher owns the BR/US HUD and only rereads AppleFnUsageType on launch.
        for agent in ["TextInputSwitcher", "TextInputMenuAgent"] {
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            kill.arguments = [agent]
            kill.standardOutput = FileHandle.nullDevice
            kill.standardError = FileHandle.nullDevice
            try? kill.run()
        }
    }
}

private func soproFnEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<FnHotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
    return monitor.handleTap(proxy: proxy, type: type, event: event)
}

/// Fn / Globe: press, release. Consumes the event so macOS does not show the US/BR pill.
final class FnHotkeyMonitor: @unchecked Sendable {
    var onPress: (() -> Void)?
    /// fn + Control: command mode (speak an instruction for the selected text).
    var onCommandPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onInterrupted: (() -> Void)?
    var onEscape: (() -> Void)?
    var onPasteLast: (() -> Void)?
    /// Set by the app while a dictation can be cancelled, so Esc is only swallowed then.
    var escapeArmed = false
    var pasteLastArmed = false

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var keyMonitor: Any?
    private var fallbackGlobal: Any?
    private var fallbackLocal: Any?
    private var isDown = false
    private var claimedGlobe = false

    func start() {
        stop()
        GlobeKeyClaim.claim()
        claimedGlobe = true
        if !installTap() {
            installFallbackMonitors()
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
        }
    }

    func stop() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        removeFallbackMonitors()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        runLoopSource = nil
        isDown = false
    }

    func shutdown() {
        stop()
        if claimedGlobe {
            GlobeKeyClaim.restore()
            claimedGlobe = false
        }
    }

    func ensureTap() {
        guard tap == nil else { return }
        if installTap() {
            removeFallbackMonitors()
        }
    }

    fileprivate func handleTap(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            return handleShortcut(event)
        }

        guard type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        let others: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        let fnDown = event.flags.contains(.maskSecondaryFn)
        let extra = others.intersection(event.flags)
        let isCommand = extra == .maskControl
        let isFnEvent = (extra.isEmpty || isCommand) && (isGlobeKey(event) || fnDown != isDown)
        guard isFnEvent else {
            return Unmanaged.passUnretained(event)
        }
        if fnDown != isDown {
            isDown = fnDown
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if fnDown, isCommand {
                    self.onCommandPress?()
                } else if fnDown {
                    self.onPress?()
                } else {
                    self.onRelease?()
                }
            }
        }

        return nil
    }

    /// Esc cancels a dictation; ⌘⌃V pastes the last transcript again.
    private func handleShortcut(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let mods = event.flags.intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate])
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if keyCode == Int64(kVK_Escape), mods.isEmpty, escapeArmed {
            if !isRepeat {
                DispatchQueue.main.async { [weak self] in self?.onEscape?() }
            }
            return nil
        }
        if keyCode == Int64(kVK_ANSI_V), mods == [.maskCommand, .maskControl], pasteLastArmed {
            if !isRepeat {
                DispatchQueue.main.async { [weak self] in self?.onPasteLast?() }
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func handleKeyDown(_ event: NSEvent) {
        guard isDown else { return }
        if event.keyCode == UInt16(kVK_Function) { return }
        DispatchQueue.main.async { [weak self] in
            self?.onInterrupted?()
        }
    }

    private func isGlobeKey(_ event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if keyCode == Int64(kVK_Function) || keyCode == 179 { return true }
        return false
    }

    @discardableResult
    private func installTap() -> Bool {
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let locations: [(CGEventTapLocation, CGEventTapPlacement)] = [
            (.cghidEventTap, .headInsertEventTap),
            (.cgSessionEventTap, .headInsertEventTap)
        ]

        for (location, place) in locations {
            if let created = CGEvent.tapCreate(
                tap: location,
                place: place,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: soproFnEventTapCallback,
                userInfo: userInfo
            ) {
                tap = created
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
                runLoopSource = source
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                CGEvent.tapEnable(tap: created, enable: true)
                return true
            }
        }
        return false
    }

    private func installFallbackMonitors() {
        fallbackGlobal = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFallback(event)
        }
        fallbackLocal = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFallback(event)
            return event
        }
    }

    private func removeFallbackMonitors() {
        if let fallbackGlobal {
            NSEvent.removeMonitor(fallbackGlobal)
        }
        if let fallbackLocal {
            NSEvent.removeMonitor(fallbackLocal)
        }
        fallbackGlobal = nil
        fallbackLocal = nil
    }

    private func handleFallback(_ event: NSEvent) {
        let fnDown = event.modifierFlags.contains(.function)
        guard fnDown != isDown else { return }
        isDown = fnDown
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if fnDown {
                self.onPress?()
            } else {
                self.onRelease?()
            }
        }
    }
}
