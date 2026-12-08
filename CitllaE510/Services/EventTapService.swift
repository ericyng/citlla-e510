import AppKit
@preconcurrency import CoreFoundation
@preconcurrency import CoreGraphics
import Foundation
import os

@MainActor
final class EventTapService: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastAction: String?

    private let config: ConfigStore
    private let tagger: MouseKeyTagger
    /// Shared frontmost-app cache. Read per event; `nil` in tests or before the
    /// app starts, which simply means "use the global map".
    private let activeApp: ActiveAppMonitor?
    private let logger = Logger(subsystem: "com.ericng.citillae510", category: "event-tap")
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pressedButtons = Set<Int>()
    /// Key codes whose mouse press was turned into an action, with the number
    /// of presses still waiting for their release.
    private var pressedShortcutKeys: [UInt16: Int] = [:]
    /// Releases owed to real keyboard presses that we let through while a
    /// mouse key was held. Their key-up must not be swallowed: the target app
    /// saw the key-down and would keep the key stuck.
    private var passedThroughKeys: [UInt16: Int] = [:]
    private var pressedConsumerKeys = Set<Int32>()
    private var hasPromptedForAccessibility = false
    private var scrollController = ScrollController()
    /// Tracks the remapping switch so the transition to off can cancel runs.
    private var remappingWasEnabled = true

    /// The event types the tap watches. Kept as a property so tests can assert
    /// that a new type really is in the mask.
    static let eventTypes: [CGEventType] = [
        .leftMouseDown, .leftMouseUp,
        .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
        .scrollWheel,
        .keyDown, .keyUp,
        SystemDefinedEvent.type
    ]

    init(config: ConfigStore, tagger: MouseKeyTagger, activeApp: ActiveAppMonitor? = nil) {
        self.config = config
        self.tagger = tagger
        self.activeApp = activeApp
    }

    /// The cached frontmost app, read from the monitor without touching
    /// `NSWorkspace`. `nil` means no profile can apply.
    private var frontmostBundleID: String? { activeApp?.frontmostBundleID }

    /// Starts the event tap if Accessibility access has been granted. Safe to
    /// call repeatedly (for example after the user grants permission).
    func startIfNeeded() {
        guard !isRunning else { return }

        guard AXIsProcessTrusted() else {
            lastError = "Accessibility permission is required. Open Settings → Permissions."
            if !hasPromptedForAccessibility {
                hasPromptedForAccessibility = true
                _ = PermissionManager.requestAccessibility()
            }
            return
        }

        let mask = Self.eventTypes.reduce(CGEventMask(0)) { partial, type in
            partial | (CGEventMask(1) << CGEventMask(type.rawValue))
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            lastError = "Could not create the event tap. Check Accessibility permission, then press Retry."
            logger.error("CGEvent.tapCreate returned nil")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.tap = tap
        self.runLoopSource = source
        isRunning = true
        lastError = nil
        logger.info("Event tap started")

        // The thumb buttons arrive as keystrokes from the mouse's own keyboard
        // interface, so the HID listener is what lets us tell them apart from
        // the real keyboard. That needs Input Monitoring as well.
        if !PermissionManager.hasInputMonitoring {
            PermissionManager.requestInputMonitoring()
        }
        tagger.start()
    }

    func stop() {
        // No run may outlive the tap: a sequence posts events directly and does
        // not go through the tap, so it would keep firing after remapping is off.
        MacroRunner.cancelAll()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        pressedButtons.removeAll()
        pressedShortcutKeys.removeAll()
        passedThroughKeys.removeAll()
        pressedConsumerKeys.removeAll()
        scrollController = ScrollController()
        isRunning = false
    }

    func restart() {
        stop()
        startIfNeeded()
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                logger.notice("Event tap was disabled by the system; re-enabled")
            }
            return Unmanaged.passUnretained(event)
        }

        // Never reprocess events we posted ourselves.
        if event.getIntegerValueField(.eventSourceUserData) == EventMarker.value {
            return Unmanaged.passUnretained(event)
        }

        guard config.config.enabled else {
            // Turning remapping off must stop a sequence already in flight, not
            // just stop new presses: otherwise the remaining steps keep posting
            // events for up to three seconds after the switch is off.
            if remappingWasEnabled {
                remappingWasEnabled = false
                MacroRunner.cancelAll()
            }
            return Unmanaged.passUnretained(event)
        }
        remappingWasEnabled = true

        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return handleMouseDown(event)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return handleMouseUp(event)
        case .scrollWheel:
            return handleScroll(event)
        case .keyDown:
            return handleKeyDown(event)
        case .keyUp:
            return handleKeyUp(event)
        case SystemDefinedEvent.type:
            return handleSystemDefined(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Mouse buttons

    private func handleMouseDown(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        // CGEvent button numbers are 0-based; HID Button usages are 1-based.
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber)) + 1
        guard let action = config.config.action(for: button, frontmostBundleID: frontmostBundleID),
              action.isBound else {
            return Unmanaged.passUnretained(event)
        }
        if pressedButtons.contains(button) {
            return nil
        }
        pressedButtons.insert(button)
        trigger(button: button, action: action)
        return nil
    }

    private func handleMouseUp(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber)) + 1
        if pressedButtons.remove(button) != nil {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - Scrolling

    /// Inverts scroll direction and turns the side wheel into actions, in
    /// place. The same event object is handed back, so phase, momentum,
    /// timestamp and every field we do not touch reach the app untouched, and
    /// there is no re-post for the tap to see again.
    private func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let settings = config.config.scroll
        switch scrollController.handle(event, settings: settings) {
        case .passThrough, .rewritten:
            return Unmanaged.passUnretained(event)
        case .tilt(let direction, let fire):
            // A bound tilt swallows the gesture, the same way a bound button
            // swallows its click: the side wheel stops scrolling sideways.
            if fire {
                trigger(tilt: direction, action: settings.action(for: direction))
            }
            return nil
        }
    }

    // MARK: - Keys the mouse sends

    private func handleKeyDown(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = ShortcutBinding.masked(event.flags)

        // A held mouse key repeats without new HID reports, so swallow the
        // repeat as well once its first press has been turned into an action.
        // Only repeats: a fresh press of the same key from the real keyboard
        // must go through.
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if isRepeat, pressedShortcutKeys[keyCode] != nil {
            return nil
        }

        // Match before claiming a sample. The mouse sends its modifier and key
        // as separate events, and the modifier's key-down must not use up the
        // tag meant for the key that follows it.
        if let (binding, action) = config.config.action(
            forKeyboardKeyCode: keyCode,
            modifiers: modifiers,
            frontmostBundleID: frontmostBundleID
        ),
           action.isBound,
           // Only keys the mouse itself just sent are candidates; the keyboard
           // must keep working exactly as before.
           tagger.claimKeyPress() != nil {
            pressedShortcutKeys[keyCode, default: 0] += 1
            trigger(shortcut: binding, action: action)
            return nil
        }

        if pressedShortcutKeys[keyCode] != nil {
            passedThroughKeys[keyCode, default: 0] += 1
        }
        return Unmanaged.passUnretained(event)
    }

    private func handleKeyUp(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        // A release that belongs to a real keyboard press we let through is
        // never swallowed, even while the mouse key is held.
        if let owed = passedThroughKeys[keyCode], owed > 0 {
            passedThroughKeys[keyCode] = owed == 1 ? nil : owed - 1
            return Unmanaged.passUnretained(event)
        }
        // Match on the key alone: the mouse may release its modifier before the
        // key itself, and the release still has to be swallowed.
        guard let count = pressedShortcutKeys[keyCode] else {
            return Unmanaged.passUnretained(event)
        }
        pressedShortcutKeys[keyCode] = count <= 1 ? nil : count - 1
        return nil
    }

    private func handleSystemDefined(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        guard let nsEvent = NSEvent(cgEvent: event) else {
            return Unmanaged.passUnretained(event)
        }
        let key = Int32((nsEvent.data1 >> 16) & 0xFFFF)
        // data1 holds the key type in bits 16-31 and the state in bits 8-15,
        // where 0xA is down and 0xB is up.
        let isDown = ((nsEvent.data1 >> 8) & 0xFF) == 0xA

        if !isDown {
            if pressedConsumerKeys.remove(key) != nil {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if pressedConsumerKeys.contains(key) {
            return nil
        }

        guard let (binding, action) = config.config.action(
            forConsumerKey: key,
            frontmostBundleID: frontmostBundleID
        ),
              action.isBound else {
            return Unmanaged.passUnretained(event)
        }
        guard tagger.claimKeyPress() != nil else {
            return Unmanaged.passUnretained(event)
        }
        pressedConsumerKeys.insert(key)
        trigger(shortcut: binding, action: action)
        return nil
    }

    // MARK: - Acting

    private func trigger(button: Int, action: MouseAction) {
        lastAction = "Button \(button) → \(action.summary)"
        logger.debug("Button \(button, privacy: .public) triggered \(action.summary, privacy: .public)")
        ActionExecutor.perform(action, owner: .button(button))
    }

    private func trigger(shortcut: ShortcutBinding, action: MouseAction) {
        lastAction = "\(shortcut.name) → \(action.summary)"
        logger.debug("Mouse key \(shortcut.name, privacy: .public) triggered \(action.summary, privacy: .public)")
        ActionExecutor.perform(action, owner: .shortcut(shortcut.id))
    }

    private func trigger(tilt direction: TiltDirection, action: MouseAction) {
        lastAction = "\(direction.title) → \(action.summary)"
        logger.debug("\(direction.title, privacy: .public) triggered \(action.summary, privacy: .public)")
        ActionExecutor.perform(action, owner: direction.owner)
    }
}

private let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let service = Unmanaged<EventTapService>.fromOpaque(userInfo).takeUnretainedValue()
    return MainActor.assumeIsolated {
        service.handle(type: type, event: event)
    }
}
