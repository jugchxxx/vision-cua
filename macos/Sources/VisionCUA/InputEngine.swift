import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import Carbon

// MARK: - Global Double-Esc + Foreground Physical Mouse-Move Kill-Switch

final class KillSwitch {
    static let shared = KillSwitch()
    static let syntheticEventMagic: Int64 = 0x56435541 // "VCUA"

    private let lock = NSLock()
    private var started = false
    private var activeDepth = 0
    private var aborted = false
    private var abortReasonValue: String? = nil
    private var lastEscTime: CFAbsoluteTime = 0
    private var fgMouseAbortArmed = false
    private var fgMouseAccumPx: Double = 0.0
    private var fgMouseLastTime: CFAbsoluteTime = 0
    private var escTap: CFMachPort? = nil
    private var mouseTap: CFMachPort? = nil

    private init() {}

    /// Starts the background tap RunLoop lazily (taps start DISABLED so idle CPU is 0.00%).
    func ensureStarted() {
        guard AXIsProcessTrusted() else { return }
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let escMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            let escCallback: CGEventTapCallBack = { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    KillSwitch.shared.reEnableIfNeeded(isMouse: false)
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown {
                    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                    if keyCode == 53 { // Escape
                        KillSwitch.shared.recordEscPress()
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            let mouseMask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
            let mouseCallback: CGEventTapCallBack = { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    KillSwitch.shared.reEnableIfNeeded(isMouse: true)
                    return Unmanaged.passUnretained(event)
                }
                if type == .mouseMoved {
                    // Ignore our own synthetic foreground events (stamped with syntheticEventMagic)
                    if event.getIntegerValueField(.eventSourceUserData) != KillSwitch.syntheticEventMagic {
                        let dx = event.getDoubleValueField(.mouseEventDeltaX)
                        let dy = event.getDoubleValueField(.mouseEventDeltaY)
                        KillSwitch.shared.recordPhysicalMouseDelta(dx: dx, dy: dy)
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            let eTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: escMask,
                callback: escCallback,
                userInfo: nil
            )
            let mTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mouseMask,
                callback: mouseCallback,
                userInfo: nil
            )

            guard eTap != nil || mTap != nil else {
                KillSwitch.shared.markStartFailed()
                ready.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            if let t = eTap {
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
                CFRunLoopAddSource(rl, src, .commonModes)
            }
            if let t = mTap {
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
                CFRunLoopAddSource(rl, src, .commonModes)
            }

            KillSwitch.shared.installTaps(esc: eTap, mouse: mTap)
            ready.signal()
            CFRunLoopRun()
        }
        _ = ready.wait(timeout: .now() + 0.5)
    }

    private func markStartFailed() {
        lock.lock()
        started = false
        lock.unlock()
    }

    private func installTaps(esc: CFMachPort?, mouse: CFMachPort?) {
        lock.lock()
        escTap = esc
        mouseTap = mouse
        let enableEsc = activeDepth > 0
        let enableMouse = activeDepth > 0 && fgMouseAbortArmed
        lock.unlock()
        if let t = esc { CGEvent.tapEnable(tap: t, enable: enableEsc) }
        if let t = mouse { CGEvent.tapEnable(tap: t, enable: enableMouse) }
    }

    private func reEnableIfNeeded(isMouse: Bool) {
        lock.lock()
        let tap = isMouse ? mouseTap : escTap
        let shouldEnable = isMouse ? (activeDepth > 0 && fgMouseAbortArmed) : (activeDepth > 0)
        lock.unlock()
        if let t = tap, shouldEnable {
            CGEvent.tapEnable(tap: t, enable: true)
        }
    }

    /// Enables the double-Esc kill-switch ONLY for the duration of an active `act` or recording call.
    /// Pair with `defer { KillSwitch.shared.disarm() }` so idle CPU stays 0.00% with zero WindowServer IPC.
    func arm() {
        ensureStarted()
        lock.lock()
        activeDepth += 1
        let tap = escTap
        lock.unlock()
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: true)
        }
    }

    /// Disables event taps immediately once no `act`/recording is running.
    func disarm() {
        lock.lock()
        activeDepth = max(0, activeDepth - 1)
        let shouldDisable = (activeDepth == 0)
        if shouldDisable {
            fgMouseAbortArmed = false
            fgMouseAccumPx = 0.0
        }
        let eTap = escTap
        let mTap = mouseTap
        lock.unlock()
        if shouldDisable {
            if let t = mTap { CGEvent.tapEnable(tap: t, enable: false) }
            if let t = eTap { CGEvent.tapEnable(tap: t, enable: false) }
        }
    }

    /// Force-disables all taps on shutdown.
    func disarmAll() {
        lock.lock()
        activeDepth = 0
        fgMouseAbortArmed = false
        fgMouseAccumPx = 0.0
        let eTap = escTap
        let mTap = mouseTap
        lock.unlock()
        if let t = mTap { CGEvent.tapEnable(tap: t, enable: false) }
        if let t = eTap { CGEvent.tapEnable(tap: t, enable: false) }
    }

    func abortExternally(reason: String = "cancelled") {
        lock.lock()
        aborted = true
        abortReasonValue = reason
        lock.unlock()
    }

    private func recordEscPress() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if (now - lastEscTime) < 0.45 {
            aborted = true
            abortReasonValue = "double_esc"
        }
        lastEscTime = now
        lock.unlock()
    }

    private func recordPhysicalMouseDelta(dx: Double, dy: Double) {
        let dist = hypot(dx, dy)
        guard dist > 0.5 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if fgMouseAbortArmed && !aborted {
            if (now - fgMouseLastTime) > 0.6 {
                fgMouseAccumPx = 0.0
            }
            fgMouseLastTime = now
            fgMouseAccumPx += dist
            // 48pt threshold ignores tiny desk/sensor micro-jitter while immediately halting on intentional human mouse takeover
            if fgMouseAccumPx >= 48.0 {
                aborted = true
                abortReasonValue = "mouse_move"
            }
        }
        lock.unlock()
    }

    func armForegroundMouseAbort(_ armed: Bool) {
        if armed { ensureStarted() }
        lock.lock()
        fgMouseAbortArmed = armed
        fgMouseAccumPx = 0.0
        fgMouseLastTime = CFAbsoluteTimeGetCurrent()
        let mTap = mouseTap
        let enableMouse = armed && activeDepth > 0
        lock.unlock()
        if let t = mTap {
            CGEvent.tapEnable(tap: t, enable: enableMouse)
        }
    }

    func reset() {
        lock.lock()
        aborted = false
        abortReasonValue = nil
        fgMouseAccumPx = 0.0
        lock.unlock()
    }

    func isAborted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }

    func abortReason() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return abortReasonValue
    }
}

// MARK: - Input Engine (Background AX + Verified NSEvent/SkyLight PID + Foreground CGEvent)

struct StepOutcome {
    let op: String
    let ok: Bool
    let backend: String
    let detail: String?

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "op": .string(op),
            "ok": .bool(ok),
            "backend": .string(backend)
        ]
        if let d = detail, !d.isEmpty {
            obj["detail"] = .string(d)
        }
        return .object(obj)
    }
}

final class InputEngine {
    static let shared = InputEngine()

    private var eventNumberCounter: Int = 2000
    private let counterLock = NSLock()

    private init() {}

    private func nextEventNumber() -> Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        eventNumberCounter += 1
        return eventNumberCounter
    }

    private func runOnMainSync<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        return DispatchQueue.main.sync(execute: body)
    }

    /// Temporarily pulses Carbon TIS to the user's ASCII-capable layout (e.g. ABC / US) while posting
    /// physical shortcut keycodes (Cmd+A/C/V/Z, single-key shortcuts) so Qt (DaVinci Resolve), Blender,
    /// and Cocoa apps never misread `Cmd+A` as `Cmd+Ф` when RussianWin or another non-Latin layout is active.
    /// Zero-overhead no-op (<0.1ms) when the current layout is already ASCII-capable.
    private func withTemporaryASCIILayout<T>(_ body: () -> T) -> T {
        let savedSource: TISInputSource? = runOnMainSync {
            guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                  let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() else {
                return nil
            }
            let curID = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID)
                .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
            let asciiID = TISGetInputSourceProperty(ascii, kTISPropertyInputSourceID)
                .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }
            if curID == asciiID { return nil }
            TISSelectInputSource(ascii)
            return cur
        }
        if savedSource != nil {
            usleep(22_000)
        }
        let result = body()
        if let prev = savedSource {
            usleep(28_000)
            runOnMainSync {
                _ = TISSelectInputSource(prev)
            }
        }
        return result
    }

    func currentCursorLocation() -> CGPoint? {
        return CGEvent(source: nil)?.location
    }

    func restoreCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Captures current frontmost (pid, wid) so background batches can temporarily route key-window events
    /// without raising any window, then restore key focus right back to the user's app.
    func captureFrontmostProcess() -> (pid: pid_t, windowID: CGWindowID)? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = front.processIdentifier
        let raw = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let wid = (raw.first {
            (($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0) == pid
                && (($0[kCGWindowLayer as String] as? Int) ?? 0) == 0
        }?[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
        return (pid, wid)
    }

    private static func parseModifierFlags(_ modifiers: [String]) -> (cg: CGEventFlags, ns: NSEvent.ModifierFlags) {
        var cg: CGEventFlags = []
        var ns: NSEvent.ModifierFlags = []
        for m in modifiers.map({ $0.lowercased() }) {
            switch m {
            case "cmd", "command", "meta", "super":
                cg.insert(.maskCommand); ns.insert(.command)
            case "shift":
                cg.insert(.maskShift); ns.insert(.shift)
            case "alt", "opt", "option":
                cg.insert(.maskAlternate); ns.insert(.option)
            case "ctrl", "control":
                cg.insert(.maskControl); ns.insert(.control)
            case "fn":
                cg.insert(.maskSecondaryFn); ns.insert(.function)
            default:
                break
            }
        }
        return (cg, ns)
    }

    /// Converts a Quartz global top-left point inside `windowBounds` to the exact `NSEvent` location
    /// that serializes exact window-local top-left `(x - bounds.minX, y - bounds.minY)` into `CGEvent` tag `0x39`.
    /// Verified pixel-exact on macOS 27.2.1 across multi-monitor & Blender/Cocoa/Metal windows!
    private static func toNSEventWindowLocation(globalPoint: CGPoint, windowBounds: CGRect?) -> NSPoint {
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        if let b = windowBounds {
            let localX = globalPoint.x - b.minX
            let localY = globalPoint.y - b.minY
            return NSPoint(x: localX, y: primaryH - localY)
        }
        return NSPoint(x: globalPoint.x, y: primaryH - globalPoint.y)
    }

    private static func modifierKeyCode(for flags: CGEventFlags) -> CGKeyCode {
        if flags.contains(.maskCommand) { return 0x37 }     // Left Command
        if flags.contains(.maskShift) { return 0x38 }       // Left Shift
        if flags.contains(.maskAlternate) { return 0x3A }   // Left Option
        if flags.contains(.maskControl) { return 0x3B }     // Left Control
        if flags.contains(.maskSecondaryFn) { return 0x3F } // Fn / Globe
        return 0x37
    }

    /// Posts a window-bound `flagsChanged` event with an explicit modifier keyCode (never keyCode 0,
    /// which macOS 15+/27 misinterprets as Globe/Fn — triggering Emoji Picker or Fn+Return window tiling!).
    func postWindowBoundFlagsChanged(flags: CGEventFlags, pid: pid_t, windowID: CGWindowID, ownerCid: Int32, keyCode: CGKeyCode? = nil) {
        let kc = keyCode ?? Self.modifierKeyCode(for: flags)
        guard let fc = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: !flags.isEmpty) else { return }
        fc.type = .flagsChanged
        fc.flags = flags
        fc.setIntegerValueField(.keyboardEventKeycode, value: Int64(kc))
        fc.timestamp = SkyLightBridge.nowNanoseconds()
        if let f51 = CGEventField(rawValue: 51) { fc.setIntegerValueField(f51, value: Int64(windowID)) }
        if ownerCid != 0, let f52 = CGEventField(rawValue: 52) { fc.setIntegerValueField(f52, value: Int64(ownerCid)) }
        if let f91 = CGEventField(rawValue: 91) { fc.setIntegerValueField(f91, value: Int64(windowID)) }
        if let f92 = CGEventField(rawValue: 92) { fc.setIntegerValueField(f92, value: Int64(windowID)) }
        fc.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        fc.postToPid(pid)
    }

    private static func cgFlags(from ns: NSEvent.ModifierFlags) -> CGEventFlags {
        var cg: CGEventFlags = []
        if ns.contains(.command) { cg.insert(.maskCommand) }
        if ns.contains(.shift) { cg.insert(.maskShift) }
        if ns.contains(.option) { cg.insert(.maskAlternate) }
        if ns.contains(.control) { cg.insert(.maskControl) }
        if ns.contains(.function) { cg.insert(.maskSecondaryFn) }
        return cg
    }

    private static func cgMouseTypeAndButton(from type: NSEvent.EventType) -> (CGEventType, CGMouseButton)? {
        switch type {
        case .mouseMoved:        return (.mouseMoved, .left)
        case .leftMouseDown:     return (.leftMouseDown, .left)
        case .leftMouseUp:       return (.leftMouseUp, .left)
        case .leftMouseDragged:  return (.leftMouseDragged, .left)
        case .rightMouseDown:    return (.rightMouseDown, .right)
        case .rightMouseUp:      return (.rightMouseUp, .right)
        case .rightMouseDragged: return (.rightMouseDragged, .right)
        case .otherMouseDown:    return (.otherMouseDown, .center)
        case .otherMouseUp:      return (.otherMouseUp, .center)
        case .otherMouseDragged: return (.otherMouseDragged, .center)
        default:                 return nil
        }
    }

    /// Posts a pixel-exact window-bound mouse CGEvent directly to `pid` with:
    /// - exact global Quartz `cg.location = globalPoint` (works on any window offset & multi-monitor!)
    /// - exact window-local Quartz `tag 0x0002c039 = (localX, localY)` (decodes pixel-exact `NSEvent.locationInWindow`!)
    /// - stamped windowID (`51/91/92`), `ownerCid` (`52`), and `.eventTargetUnixProcessID`.
    private func postWindowBoundMouse(
        type: NSEvent.EventType,
        globalPoint: CGPoint,
        windowBounds: CGRect?,
        pid: pid_t,
        windowID: CGWindowID,
        ownerCid: Int32,
        buttonNumber: Int64 = 0,
        clickCount: Int = 1,
        eventNumber: Int,
        pressure: Float = 1.0,
        modifiers: NSEvent.ModifierFlags = [],
        dx: Int64 = 0,
        dy: Int64 = 0
    ) -> Bool {
        guard let (cgType, cgBtn) = Self.cgMouseTypeAndButton(from: type),
              let raw = CGEvent(mouseEventSource: nil, mouseType: cgType, mouseCursorPosition: globalPoint, mouseButton: cgBtn) else {
            return false
        }
        raw.flags = Self.cgFlags(from: modifiers)
        raw.setIntegerValueField(.mouseEventNumber, value: Int64(eventNumber))
        if clickCount > 0 {
            raw.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        }
        if buttonNumber != 0 {
            raw.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        if dx != 0 { raw.setIntegerValueField(.mouseEventDeltaX, value: dx) }
        if dy != 0 { raw.setIntegerValueField(.mouseEventDeltaY, value: dy) }
        if pressure > 0 {
            raw.setDoubleValueField(.mouseEventPressure, value: Double(pressure))
        }
        SkyLightBridge.stampBackgroundEvent(raw, pid: pid, windowID: windowID, ownerCid: ownerCid)
        let ev = Self.patchWindowLocation(raw, globalPoint: globalPoint, windowBounds: windowBounds)
        ev.timestamp = SkyLightBridge.nowNanoseconds()
        ev.postToPid(pid)
        return true
    }

    // MARK: - Click

    func click(
        at point: CGPoint,
        button: String = "left",
        count: Int = 1,
        modifiers: [String] = [],
        background: Bool,
        pid: pid_t?,
        windowID: CGWindowID?,
        windowBounds: CGRect?,
        method: String = "auto",
        focusHint: Bool = true
    ) -> StepOutcome {
        let btn = button.lowercased()
        let clickCount = max(1, min(count, 3))

        if background, let pid = pid {
            // Tier 1: Semantic AX press at (x, y) — 100% invisible for native Cocoa controls (no key-window switch needed!)
            // Skipped when clicking inside transient popup menus (`!focusHint` at popup layer) so QMenu/QComboBox always gets exact nsevent_pid.
            if btn == "left" && clickCount == 1 && modifiers.isEmpty && method != "event" && AXIsProcessTrusted() {
                if let axRes = tryBackgroundAXClick(pid: pid, point: point, windowID: windowID, windowBounds: windowBounds, allowUnverifiedToggle: method == "ax") {
                    return axRes
                }
                if method == "ax" {
                    return StepOutcome(op: "click", ok: false, backend: "ax_miss", detail: "No pressable AX element at coordinate")
                }
            }

            // Tier 2: Verified NSEvent(H - localY, windowNumber) + field 52 (ownerCid) + postToPid
            if let wid = windowID, wid != 0 {
                let ownerCid = SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
                if focusHint {
                    _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: pid, windowID: wid)
                    usleep(14_000)
                }
                let (cgMods, nsMods) = Self.parseModifierFlags(modifiers)
                if !cgMods.isEmpty {
                    postWindowBoundFlagsChanged(flags: cgMods, pid: pid, windowID: wid, ownerCid: ownerCid)
                    usleep(4_000)
                }
                let (downType, upType, btnNum): (NSEvent.EventType, NSEvent.EventType, Int64)
                switch btn {
                case "right": (downType, upType, btnNum) = (.rightMouseDown, .rightMouseUp, 1)
                case "middle": (downType, upType, btnNum) = (.otherMouseDown, .otherMouseUp, 2)
                default: (downType, upType, btnNum) = (.leftMouseDown, .leftMouseUp, 0)
                }

                let moveNum = nextEventNumber()
                _ = postWindowBoundMouse(
                    type: .mouseMoved, globalPoint: point, windowBounds: windowBounds,
                    pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                    clickCount: 0, eventNumber: moveNum, pressure: 0, modifiers: nsMods
                )
                usleep(16_000)

                for cIdx in 1...clickCount {
                    let evNum = nextEventNumber()
                    _ = postWindowBoundMouse(
                        type: downType, globalPoint: point, windowBounds: windowBounds,
                        pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                        clickCount: cIdx, eventNumber: evNum, pressure: 1.0, modifiers: nsMods
                    )
                    usleep(26_000)
                    _ = postWindowBoundMouse(
                        type: upType, globalPoint: point, windowBounds: windowBounds,
                        pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                        clickCount: cIdx, eventNumber: evNum, pressure: 0.0, modifiers: nsMods
                    )
                    if cIdx < clickCount { usleep(32_000) }
                }
                if !cgMods.isEmpty {
                    usleep(8_000)
                    postWindowBoundFlagsChanged(flags: [], pid: pid, windowID: wid, ownerCid: ownerCid, keyCode: Self.modifierKeyCode(for: cgMods))
                }
                return StepOutcome(op: "click", ok: true, backend: "nsevent_pid", detail: "\(btn)x\(clickCount) @(\(Int(point.x)),\(Int(point.y)))")
            }
        }

        // Foreground global HID click
        return postForegroundMouseClick(at: point, button: btn, count: clickCount, modifiers: modifiers)
    }

    private func axWindowID(for elem: AXUIElement) -> CGWindowID? {
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXWindowAttribute as CFString, &winRef) == .success,
           let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
            return SkyLightBridge.shared.windowID(for: w as! AXUIElement)
        }
        return nil
    }

    private func tryBackgroundAXClick(
        pid: pid_t,
        point: CGPoint,
        windowID: CGWindowID?,
        windowBounds: CGRect?,
        allowUnverifiedToggle: Bool = false
    ) -> StepOutcome? {
        WindowManager.shared.ensureAppAXEnabled(pid: pid)
        let appAX = AXUIElementCreateApplication(pid)
        var rawHit: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appAX, Float(point.x), Float(point.y), &rawHit)
        guard err == .success, let hitElem = rawHit else {
            return nil
        }

        // Window ownership guard: reject AX hits belonging to a DIFFERENT window underneath a floating NSPanel/QMenu!
        if let expectedWID = windowID, expectedWID != 0,
           let hitWID = axWindowID(for: hitElem), hitWID != 0, hitWID != expectedWID {
            return nil
        }

        // Skip containers and non-button text/media nodes so static text & photo bubbles never falsely swallow clicks
        let skipContainerRoles: Set<String> = [
            "AXWindow", "AXApplication", "AXScrollArea", "AXGroup", "AXSplitGroup", "AXWebArea", "AXLayoutArea",
            "AXStaticText", "AXImage", "AXHeading", "AXTable", "AXOutline", "AXRow", "AXCell", "AXColumn", "AXList"
        ]
        // Do NOT use ax_press/ax_focus for dropdowns or Qt/Cocoa checkboxes/radios in `method: "auto"`:
        // Qt's AXPress on AXCheckBox only calls toggle() (flipping AXValue without firing Qt's clicked() slot!),
        // and AXComboBox/AXPopUpButton need real nsevent_pid clicks to open their popup menus cleanly.
        let textInputRoles: Set<String> = [
            "AXTextField", "AXTextArea", "AXSearchField"
        ]
        let preferEventRoles: Set<String> = [
            "AXComboBox", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle"
        ]

        var current: AXUIElement? = hitElem
        for _ in 0..<5 {
            guard let el = current else { break }
            let role = WindowManager.shared.axString(el, kAXRoleAttribute) ?? ""
            let title = WindowManager.shared.axString(el, kAXTitleAttribute)
                ?? WindowManager.shared.axString(el, kAXDescriptionAttribute)
                ?? ""

            if !allowUnverifiedToggle && preferEventRoles.contains(role) {
                return nil // Let Tier 2 nsevent_pid deliver real mouseDown/mouseUp (fires Qt clicked() + opens popups!)
            }

            if textInputRoles.contains(role) {
                let setRes = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if setRes == .success {
                    return StepOutcome(op: "click", ok: true, backend: "ax_focus", detail: "\(role) \(title)".trimmingCharacters(in: .whitespaces))
                }
            }

            var tooBig = false
            if let wb = windowBounds, let ef = WindowManager.shared.axFrame(el) {
                let winArea = max(wb.width * wb.height, 1.0)
                if (ef.width * ef.height) / winArea > 0.65 && skipContainerRoles.contains(role) {
                    tooBig = true
                }
            }

            if !tooBig && !skipContainerRoles.contains(role) {
                var actionsRef: CFArray?
                if AXUIElementCopyActionNames(el, &actionsRef) == .success,
                   let actions = actionsRef as? [String] {
                    let preferred = [kAXPressAction as String, kAXConfirmAction as String, kAXPickAction as String]
                    if let action = preferred.first(where: { actions.contains($0) }) {
                        let perf = AXUIElementPerformAction(el, action as CFString)
                        if perf == .success {
                            return StepOutcome(
                                op: "click",
                                ok: true,
                                backend: "ax_press",
                                detail: "\(role) \(title)".trimmingCharacters(in: .whitespaces)
                            )
                        }
                    }
                }
            }

            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let p = parentRef, CFGetTypeID(p) == AXUIElementGetTypeID() {
                current = (p as! AXUIElement)
            } else {
                break
            }
        }
        return nil
    }

    private func postForegroundMouseClick(at point: CGPoint, button: String, count: Int, modifiers: [String]) -> StepOutcome {
        let (downType, upType, cgBtn): (CGEventType, CGEventType, CGMouseButton)
        switch button {
        case "right": (downType, upType, cgBtn) = (.rightMouseDown, .rightMouseUp, .right)
        case "middle": (downType, upType, cgBtn) = (.otherMouseDown, .otherMouseUp, .center)
        default: (downType, upType, cgBtn) = (.leftMouseDown, .leftMouseUp, .left)
        }
        let (cgMods, _) = Self.parseModifierFlags(modifiers)
        let src = CGEventSource(stateID: .hidSystemState)

        if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: cgBtn) {
            moveEv.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            moveEv.timestamp = SkyLightBridge.nowNanoseconds()
            moveEv.post(tap: .cghidEventTap)
            usleep(12_000)
        }

        for clickIdx in 1...count {
            guard let downEv = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: cgBtn),
                  let upEv = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: cgBtn) else {
                return StepOutcome(op: "click", ok: false, backend: "hid_global", detail: "Failed to construct CGEvent")
            }
            let evNum = Int64(nextEventNumber())
            downEv.flags = cgMods; upEv.flags = cgMods
            downEv.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            upEv.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            downEv.setIntegerValueField(.mouseEventClickState, value: Int64(clickIdx))
            upEv.setIntegerValueField(.mouseEventClickState, value: Int64(clickIdx))
            downEv.setIntegerValueField(.mouseEventNumber, value: evNum)
            upEv.setIntegerValueField(.mouseEventNumber, value: evNum)
            if button == "middle" {
                downEv.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                upEv.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            }
            downEv.timestamp = SkyLightBridge.nowNanoseconds()
            downEv.post(tap: .cghidEventTap)
            usleep(28_000)
            upEv.timestamp = SkyLightBridge.nowNanoseconds()
            upEv.post(tap: .cghidEventTap)
            if clickIdx < count { usleep(45_000) }
        }
        return StepOutcome(op: "click", ok: true, backend: "hid_global", detail: "\(button)x\(count) @(\(Int(point.x)),\(Int(point.y)))")
    }

    // MARK: - Move, Drag (Left / Middle / Right + Modifiers!), Scroll

    func move(at point: CGPoint, background: Bool, pid: pid_t?, windowID: CGWindowID?, windowBounds: CGRect?) -> StepOutcome {
        if background, let pid = pid, let wid = windowID, wid != 0 {
            let ownerCid = SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
            let ok = postWindowBoundMouse(
                type: .mouseMoved, globalPoint: point, windowBounds: windowBounds,
                pid: pid, windowID: wid, ownerCid: ownerCid, clickCount: 0,
                eventNumber: nextEventNumber(), pressure: 0
            )
            return StepOutcome(op: "move", ok: ok, backend: "nsevent_pid", detail: nil)
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let ev = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return StepOutcome(op: "move", ok: false, backend: "error", detail: "Failed to create move event")
        }
        ev.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
        ev.timestamp = SkyLightBridge.nowNanoseconds()
        ev.post(tap: .cghidEventTap)
        return StepOutcome(op: "move", ok: true, backend: "hid_global", detail: nil)
    }

    func drag(
        from: CGPoint,
        to: CGPoint,
        button: String = "left",
        modifiers: [String] = [],
        durationMs: Int = 360,
        background: Bool,
        pid: pid_t?,
        windowID: CGWindowID?,
        windowBounds: CGRect?,
        focusHint: Bool = true,
        onStepPoint: ((CGPoint) -> Void)? = nil
    ) -> StepOutcome {
        let btn = button.lowercased()
        let steps = max(10, min(32, durationMs / 18))
        let stepSleepUs = UInt32(max(10_000, (durationMs * 1000) / steps))
        let (cgMods, nsMods) = Self.parseModifierFlags(modifiers)

        if background, let pid = pid, let wid = windowID, wid != 0 {
            let ownerCid = SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
            let cursorBeforeDrag = currentCursorLocation()
            if focusHint {
                _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: pid, windowID: wid)
                usleep(22_000)
            }
            if !cgMods.isEmpty {
                postWindowBoundFlagsChanged(flags: cgMods, pid: pid, windowID: wid, ownerCid: ownerCid)
                usleep(6_000)
            }

            let (downType, dragType, upType, btnNum): (NSEvent.EventType, NSEvent.EventType, NSEvent.EventType, Int64)
            switch btn {
            case "right": (downType, dragType, upType, btnNum) = (.rightMouseDown, .rightMouseDragged, .rightMouseUp, 1)
            case "middle": (downType, dragType, upType, btnNum) = (.otherMouseDown, .otherMouseDragged, .otherMouseUp, 2)
            default: (downType, dragType, upType, btnNum) = (.leftMouseDown, .leftMouseDragged, .leftMouseUp, 0)
            }

            let evNum = nextEventNumber()
            onStepPoint?(from)
            _ = postWindowBoundMouse(
                type: .mouseMoved, globalPoint: from, windowBounds: windowBounds,
                pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                clickCount: 0, eventNumber: nextEventNumber(), pressure: 0, modifiers: nsMods
            )
            usleep(30_000)
            _ = postWindowBoundMouse(
                type: downType, globalPoint: from, windowBounds: windowBounds,
                pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                clickCount: 1, eventNumber: evNum, pressure: 1.0, modifiers: nsMods
            )
            usleep(28_000)

            var prev = from
            for i in 1...steps {
                if KillSwitch.shared.isAborted() { break }
                let t = CGFloat(i) / CGFloat(steps)
                let pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
                let dx = Int64((pt.x - prev.x).rounded())
                let dy = Int64((pt.y - prev.y).rounded())
                onStepPoint?(pt)
                _ = postWindowBoundMouse(
                    type: dragType, globalPoint: pt, windowBounds: windowBounds,
                    pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                    clickCount: 1, eventNumber: evNum, pressure: 1.0, modifiers: nsMods,
                    dx: dx, dy: dy
                )
                prev = pt
                usleep(stepSleepUs)
            }

            _ = postWindowBoundMouse(
                type: upType, globalPoint: to, windowBounds: windowBounds,
                pid: pid, windowID: wid, ownerCid: ownerCid, buttonNumber: btnNum,
                clickCount: 1, eventNumber: evNum, pressure: 0.0, modifiers: nsMods
            )
            if !cgMods.isEmpty {
                usleep(8_000)
                postWindowBoundFlagsChanged(flags: [], pid: pid, windowID: wid, ownerCid: ownerCid, keyCode: Self.modifierKeyCode(for: cgMods))
            }
            // Guard against apps with Continuous Grab (like Blender 3D orbit) warping the hardware cursor from another display
            if let before = cursorBeforeDrag, let wb = windowBounds, !wb.contains(before),
               let after = currentCursorLocation(), wb.contains(after),
               abs(after.x - before.x) <= 2.0, abs(after.y - before.y) > 80.0 {
                restoreCursor(to: before)
            }
            return StepOutcome(op: "drag", ok: true, backend: "nsevent_pid", detail: "\(btn) \(steps)steps")
        }

        // Foreground drag
        let src = CGEventSource(stateID: .hidSystemState)
        let (downType, dragType, upType, cgBtn, btnNum): (CGEventType, CGEventType, CGEventType, CGMouseButton, Int64)
        switch btn {
        case "right": (downType, dragType, upType, cgBtn, btnNum) = (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right, 1)
        case "middle": (downType, dragType, upType, cgBtn, btnNum) = (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center, 2)
        default: (downType, dragType, upType, cgBtn, btnNum) = (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left, 0)
        }
        let evNum = Int64(nextEventNumber())

        if let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: from, mouseButton: cgBtn) {
            down.flags = cgMods
            down.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setIntegerValueField(.mouseEventNumber, value: evNum)
            if btnNum != 0 { down.setIntegerValueField(.mouseEventButtonNumber, value: btnNum) }
            down.timestamp = SkyLightBridge.nowNanoseconds()
            down.post(tap: .cghidEventTap)
        }
        usleep(30_000)

        var prev = from
        for i in 1...steps {
            if KillSwitch.shared.isAborted() { break }
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            onStepPoint?(pt)
            if let dragEv = CGEvent(mouseEventSource: src, mouseType: dragType, mouseCursorPosition: pt, mouseButton: cgBtn) {
                dragEv.flags = cgMods
                dragEv.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
                dragEv.setIntegerValueField(.mouseEventNumber, value: evNum)
                dragEv.setIntegerValueField(.mouseEventDeltaX, value: Int64((pt.x - prev.x).rounded()))
                dragEv.setIntegerValueField(.mouseEventDeltaY, value: Int64((pt.y - prev.y).rounded()))
                if btnNum != 0 { dragEv.setIntegerValueField(.mouseEventButtonNumber, value: btnNum) }
                dragEv.timestamp = SkyLightBridge.nowNanoseconds()
                dragEv.post(tap: .cghidEventTap)
            }
            prev = pt
            usleep(stepSleepUs)
        }

        if let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: to, mouseButton: cgBtn) {
            up.flags = cgMods
            up.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.setIntegerValueField(.mouseEventNumber, value: evNum)
            if btnNum != 0 { up.setIntegerValueField(.mouseEventButtonNumber, value: btnNum) }
            up.timestamp = SkyLightBridge.nowNanoseconds()
            up.post(tap: .cghidEventTap)
        }
        return StepOutcome(op: "drag", ok: true, backend: "hid_global", detail: "\(btn) \(steps)steps")
    }

    /// Patches serialized CGEvent tag `0x0002c039` (`windowLocation`) from `(-1.0f, -1.0f)` to exact window-local
    /// `(localX, localY)` in big-endian IEEE-754 Float32 so Chromium/Electron/Cocoa/Telegram accept background scrollWheel!
    private static func patchWindowLocation(_ event: CGEvent, globalPoint: CGPoint, windowBounds: CGRect?) -> CGEvent {
        guard let wb = windowBounds, let cfData = event.data else { return event }
        var bytes = [UInt8](cfData as Data)
        let marker: [UInt8] = [0x00, 0x02, 0xc0, 0x39]
        guard bytes.count >= 16,
              let idx = (0..<(bytes.count - 12)).first(where: {
                  bytes[$0] == marker[0] && bytes[$0 + 1] == marker[1]
                      && bytes[$0 + 2] == marker[2] && bytes[$0 + 3] == marker[3]
              }) else {
            return event
        }
        let lx = Float32(globalPoint.x - wb.minX).bitPattern.bigEndian
        let ly = Float32(globalPoint.y - wb.minY).bitPattern.bigEndian
        withUnsafeBytes(of: lx) { raw in for i in 0..<4 { bytes[idx + 4 + i] = raw[i] } }
        withUnsafeBytes(of: ly) { raw in for i in 0..<4 { bytes[idx + 8 + i] = raw[i] } }
        return CGEvent(withDataAllocator: nil, data: Data(bytes) as CFData) ?? event
    }

    func scroll(at point: CGPoint, dx: Int, dy: Int, modifiers: [String] = [], background: Bool, pid: pid_t?, windowID: CGWindowID?, windowBounds: CGRect?) -> StepOutcome {
        let (cgMods, nsMods) = Self.parseModifierFlags(modifiers)
        let src = CGEventSource(stateID: .hidSystemState)

        if background, let pid = pid {
            if let wid = windowID, wid != 0 {
                let ownerCid = SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
                if !cgMods.isEmpty {
                    _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: pid, windowID: wid)
                    usleep(14_000)
                    postWindowBoundFlagsChanged(flags: cgMods, pid: pid, windowID: wid, ownerCid: ownerCid)
                    usleep(4_000)
                }
                _ = postWindowBoundMouse(
                    type: .mouseMoved, globalPoint: point, windowBounds: windowBounds,
                    pid: pid, windowID: wid, ownerCid: ownerCid, clickCount: 0,
                    eventNumber: nextEventNumber(), pressure: 0, modifiers: nsMods
                )
                usleep(12_000)

                // Smooth multi-pulse pixel scroll with exact patched tag 0x39 windowLocation
                let totalPxY = dy * 28
                let totalPxX = dx * 28
                let pulses = max(1, min(6, max(abs(dy), abs(dx)) / 3))
                for p in 0..<pulses {
                    if KillSwitch.shared.isAborted() { break }
                    let stepY = Int32(totalPxY / pulses + (p == pulses - 1 ? totalPxY % pulses : 0))
                    let stepX = Int32(totalPxX / pulses + (p == pulses - 1 ? totalPxX % pulses : 0))
                    guard let rawEv = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) else {
                        continue
                    }
                    rawEv.location = point
                    rawEv.flags = cgMods
                    rawEv.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    SkyLightBridge.stampBackgroundEvent(rawEv, pid: pid, windowID: wid, ownerCid: ownerCid)
                    let ev = Self.patchWindowLocation(rawEv, globalPoint: point, windowBounds: windowBounds)
                    ev.timestamp = SkyLightBridge.nowNanoseconds()
                    ev.postToPid(pid)
                    if p + 1 < pulses { usleep(16_000) }
                }

                if !cgMods.isEmpty {
                    usleep(8_000)
                    postWindowBoundFlagsChanged(flags: [], pid: pid, windowID: wid, ownerCid: ownerCid, keyCode: Self.modifierKeyCode(for: cgMods))
                }
                return StepOutcome(op: "scroll", ok: true, backend: "cg_window_scroll", detail: "dx=\(dx),dy=\(dy)")
            } else {
                guard let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else {
                    return StepOutcome(op: "scroll", ok: false, backend: "error", detail: "Failed to create scroll event")
                }
                ev.location = point
                ev.flags = cgMods
                SkyLightBridge.stampBackgroundEvent(ev, pid: pid, windowID: windowID)
                let res = SkyLightBridge.shared.postToPid(pid, event: ev)
                return StepOutcome(op: "scroll", ok: true, backend: res.backend, detail: "dx=\(dx),dy=\(dy)")
            }
        } else {
            guard let ev = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else {
                return StepOutcome(op: "scroll", ok: false, backend: "error", detail: "Failed to create scroll event")
            }
            ev.location = point
            ev.flags = cgMods
            if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                moveEv.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
                moveEv.timestamp = SkyLightBridge.nowNanoseconds()
                moveEv.post(tap: .cghidEventTap)
                usleep(10_000)
            }
            ev.setIntegerValueField(.eventSourceUserData, value: KillSwitch.syntheticEventMagic)
            ev.timestamp = SkyLightBridge.nowNanoseconds()
            ev.post(tap: .cghidEventTap)
            return StepOutcome(op: "scroll", ok: true, backend: "hid_global", detail: "dx=\(dx),dy=\(dy)")
        }
    }

    // MARK: - Type & Paste (Unicode Cyrillic/Emoji Safe!)

    /// Checks whether the currently focused AX element is known to be a NON-editable widget (e.g. Media Pool list,
    /// Timeline group, static text label, button). Returns the blocking role name if unsafe to blast `cmd+a + BackSpace`,
    /// or `nil` if it IS editable (or if the app exposes no granular AX focus, like Blender/SDL).
    private func nonEditableFocusedRole(pid: pid_t?) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let rootAX: AXUIElement = (pid != nil && pid! > 0)
            ? AXUIElementCreateApplication(pid!)
            : AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(rootAX, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let rawF = focusedRef, CFGetTypeID(rawF) == AXUIElementGetTypeID() else {
            return nil
        }
        let elem = (rawF as! AXUIElement)
        let role = WindowManager.shared.axString(elem, kAXRoleAttribute) ?? ""
        let editableOrOpaqueRoles: Set<String> = [
            "", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
            "AXWebArea", "AXIncrementor", "AXWindow", "AXApplication", "AXUnknown"
        ]
        if editableOrOpaqueRoles.contains(role) {
            return nil
        }
        var valSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(elem, kAXValueAttribute as CFString, &valSettable) == .success, valSettable.boolValue {
            return nil
        }
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute as CFString, &selSettable) == .success, selSettable.boolValue {
            return nil
        }
        return role
    }

    func typeText(
        _ text: String,
        replace: Bool,
        background: Bool,
        pid: pid_t?,
        windowID: CGWindowID?,
        windowBounds: CGRect?,
        lastPoint: CGPoint?,
        method: String = "auto",
        focusHint: Bool = true,
        forceReplace: Bool = false
    ) -> StepOutcome {
        if background, let pid = pid, method != "event", AXIsProcessTrusted() {
            if let axOutcome = tryBackgroundAXType(pid: pid, text: text, replace: replace, lastPoint: lastPoint) {
                return axOutcome
            }
        }

        // Safety guard: refuse blind `cmd+a + BackSpace` when AX proves focus is on a non-editable widget
        // (prevents accidental deletion of Timeline clips / Media Pool items in DAW/NLE apps!).
        if replace && !forceReplace, let badRole = nonEditableFocusedRole(pid: pid) {
            return StepOutcome(
                op: "type",
                ok: false,
                backend: "ax_guard",
                detail: "Refused replace:true — focused AX element is non-editable '\(badRole)'; click inside an editable field first or pass force_replace:true"
            )
        }

        var backendUsed = background ? "skylight_pid" : "hid_global"
        let ownerCid = (windowID ?? 0) != 0 ? SkyLightBridge.shared.windowOwnerConnectionID(for: windowID!) : 0

        if background, let pid = pid, let wid = windowID, wid != 0 {
            if focusHint {
                _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: pid, windowID: wid)
                usleep(20_000)
            }
        }

        func sendKeyEvent(_ ev: CGEvent) {
            if background, let pid = pid {
                SkyLightBridge.stampBackgroundEvent(ev, pid: pid, windowID: windowID, ownerCid: ownerCid)
                backendUsed = SkyLightBridge.shared.postToPid(pid, event: ev).backend
            } else {
                ev.timestamp = SkyLightBridge.nowNanoseconds()
                ev.post(tap: .cghidEventTap)
            }
        }

        if replace {
            _ = pressKey(spec: "cmd+a", modifiers: [], background: background, pid: pid, windowID: windowID, windowBounds: windowBounds, lastPoint: lastPoint, focusHint: focusHint, alreadyKey: true)
            usleep(22_000)
            _ = pressKey(spec: "BackSpace", modifiers: [], background: background, pid: pid, windowID: windowID, windowBounds: windowBounds, lastPoint: lastPoint, focusHint: focusHint, alreadyKey: true)
            usleep(16_000)
        }

        let pt = lastPoint ?? windowBounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
        let nsLoc = Self.toNSEventWindowLocation(globalPoint: pt, windowBounds: windowBounds)

        for ch in text {
            if KillSwitch.shared.isAborted() { break }
            if ch == "\n" {
                _ = pressKey(spec: "Return", modifiers: [], background: background, pid: pid, windowID: windowID, windowBounds: windowBounds, lastPoint: lastPoint, focusHint: focusHint)
                usleep(12_000)
                continue
            }
            if ch == "\t" {
                _ = pressKey(spec: "Tab", modifiers: [], background: background, pid: pid, windowID: windowID, windowBounds: windowBounds, lastPoint: lastPoint, focusHint: focusHint)
                usleep(12_000)
                continue
            }

            // For ASCII characters in background windows, prefer NSEvent.keyEvent with true hardware keyCode
            // so Metal/SDL/Blender/Qt/Electron text fields all accept input cleanly.
            if background, let pid = pid, let wid = windowID, wid != 0,
               let mapped = Self.asciiKeyCodeAndShift(for: ch) {
                let nsFlags: NSEvent.ModifierFlags = mapped.shift ? [.shift] : []
                let s = String(ch)
                let unshifted = mapped.unshifted
                let now = { ProcessInfo.processInfo.systemUptime }
                if let rawKd = NSEvent.keyEvent(with: .keyDown, location: nsLoc, modifierFlags: nsFlags, timestamp: now(), windowNumber: Int(wid), context: nil, characters: s, charactersIgnoringModifiers: unshifted, isARepeat: false, keyCode: mapped.keyCode)?.cgEvent,
                   let rawKu = NSEvent.keyEvent(with: .keyUp, location: nsLoc, modifierFlags: nsFlags, timestamp: now(), windowNumber: Int(wid), context: nil, characters: s, charactersIgnoringModifiers: unshifted, isARepeat: false, keyCode: mapped.keyCode)?.cgEvent {
                    rawKd.location = pt
                    rawKu.location = pt
                    SkyLightBridge.stampBackgroundEvent(rawKd, pid: pid, windowID: wid, ownerCid: ownerCid)
                    SkyLightBridge.stampBackgroundEvent(rawKu, pid: pid, windowID: wid, ownerCid: ownerCid)
                    let kd = Self.patchWindowLocation(rawKd, globalPoint: pt, windowBounds: windowBounds)
                    let ku = Self.patchWindowLocation(rawKu, globalPoint: pt, windowBounds: windowBounds)
                    kd.timestamp = SkyLightBridge.nowNanoseconds()
                    kd.postToPid(pid)
                    usleep(5_000)
                    ku.timestamp = SkyLightBridge.nowNanoseconds()
                    ku.postToPid(pid)
                    backendUsed = "nsevent_pid"
                    usleep(7_000)
                    continue
                }
            }

            var utf16 = Array(String(ch).utf16)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                sendKeyEvent(down)
                usleep(4_000)
                sendKeyEvent(up)
                usleep(6_000)
            }
        }

        return StepOutcome(op: "type", ok: true, backend: backendUsed, detail: "chars=\(text.count)")
    }

    private func tryBackgroundAXType(pid: pid_t, text: String, replace: Bool, lastPoint: CGPoint?) -> StepOutcome? {
        WindowManager.shared.ensureAppAXEnabled(pid: pid)
        let appAX = AXUIElementCreateApplication(pid)
        var targetElem: AXUIElement? = nil

        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let f = focusedRef, CFGetTypeID(f) == AXUIElementGetTypeID() {
            targetElem = (f as! AXUIElement)
        } else if let pt = lastPoint {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(appAX, Float(pt.x), Float(pt.y), &hit) == .success {
                targetElem = hit
            }
        }

        guard let elem = targetElem else { return nil }

        if replace {
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(elem, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
                if AXUIElementSetAttributeValue(elem, kAXValueAttribute as CFString, text as CFString) == .success {
                    return StepOutcome(op: "type", ok: true, backend: "ax_value", detail: "replaced chars=\(text.count)")
                }
            }
        } else {
            var selSettable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute as CFString, &selSettable) == .success, selSettable.boolValue {
                if AXUIElementSetAttributeValue(elem, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                    return StepOutcome(op: "type", ok: true, backend: "ax_selected_text", detail: "inserted chars=\(text.count)")
                }
            }
        }
        return nil
    }

    func pasteText(_ text: String, background: Bool, pid: pid_t?, windowID: CGWindowID?, windowBounds: CGRect?, lastPoint: CGPoint?, focusHint: Bool = true) -> StepOutcome {
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)

        // Mark transient clipboard writes using nspasteboard.org standard markers so clipboard managers
        // (Raycast, Maccy, Paste, Alfred, 1Password) never record pasted secrets/text into history.
        let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let autoGenType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

        pb.clearContents()
        pb.declareTypes([.string, transientType, concealedType, autoGenType], owner: nil)
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: transientType)
        pb.setData(Data(), forType: concealedType)
        pb.setData(Data(), forType: autoGenType)
        usleep(25_000)

        let res = pressKey(spec: "cmd+v", modifiers: [], background: background, pid: pid, windowID: windowID, windowBounds: windowBounds, lastPoint: lastPoint, focusHint: focusHint)
        // Wait 220ms before restoring previous clipboard so async Electron/Chromium renderers finish reading Cmd+V
        usleep(220_000)

        pb.clearContents()
        if let old = savedString {
            pb.declareTypes([.string, transientType, autoGenType], owner: nil)
            pb.setString(old, forType: .string)
            pb.setData(Data(), forType: transientType)
            pb.setData(Data(), forType: autoGenType)
        }
        return StepOutcome(op: "paste", ok: res.ok, backend: res.backend, detail: "chars=\(text.count)")
    }

    // MARK: - Key & Hotkey (NSEvent-backed in Background!)

    func pressKey(
        spec: String,
        modifiers: [String],
        background: Bool,
        pid: pid_t?,
        windowID: CGWindowID?,
        windowBounds: CGRect?,
        lastPoint: CGPoint?,
        focusHint: Bool = true,
        alreadyKey: Bool = false
    ) -> StepOutcome {
        let parts = spec.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
        var modList = modifiers.map { $0.lowercased() }
        var keyName = spec.lowercased()

        if parts.count > 1 {
            modList.append(contentsOf: parts.dropLast())
            keyName = parts.last ?? ""
        }

        guard let keyCode = Self.virtualKeyCode(for: keyName) else {
            return StepOutcome(op: "key", ok: false, backend: "error", detail: "Unknown key: \(spec)")
        }

        let (baseCGFlags, baseNSFlags) = Self.parseModifierFlags(modList)
        let extraNSFlags = Self.implicitModifierFlags(for: keyName)
        let nsFlags = baseNSFlags.union(extraNSFlags)
        var cgFlags = baseCGFlags
        if extraNSFlags.contains(.numericPad) { cgFlags.insert(.maskNumericPad) }
        if extraNSFlags.contains(.function) { cgFlags.insert(.maskSecondaryFn) }
        let needsASCIILayout = (keyName.count == 1)

        let dispatchKey: () -> StepOutcome = {
            if background, let pid = pid, let wid = windowID, wid != 0 {
                let ownerCid = SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
                if focusHint && !alreadyKey {
                    _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: pid, windowID: wid)
                    usleep(18_000)
                }
                if !baseCGFlags.isEmpty {
                    self.postWindowBoundFlagsChanged(flags: baseCGFlags, pid: pid, windowID: wid, ownerCid: ownerCid)
                    usleep(5_000)
                }

                let pt = lastPoint ?? windowBounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
                if let lp = lastPoint, focusHint && !alreadyKey {
                    _ = self.postWindowBoundMouse(
                        type: .mouseMoved, globalPoint: lp, windowBounds: windowBounds,
                        pid: pid, windowID: wid, ownerCid: ownerCid, clickCount: 0,
                        eventNumber: self.nextEventNumber(), pressure: 0, modifiers: baseNSFlags
                    )
                    usleep(10_000)
                }
                let nsLoc = Self.toNSEventWindowLocation(globalPoint: pt, windowBounds: windowBounds)
                let chars = Self.charactersForKey(keyName)
                let now = { ProcessInfo.processInfo.systemUptime }

                if let rawKd = NSEvent.keyEvent(with: .keyDown, location: nsLoc, modifierFlags: nsFlags, timestamp: now(), windowNumber: Int(wid), context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode)?.cgEvent,
                   let rawKu = NSEvent.keyEvent(with: .keyUp, location: nsLoc, modifierFlags: nsFlags, timestamp: now(), windowNumber: Int(wid), context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode)?.cgEvent {
                    rawKd.location = pt
                    rawKu.location = pt
                    SkyLightBridge.stampBackgroundEvent(rawKd, pid: pid, windowID: wid, ownerCid: ownerCid)
                    SkyLightBridge.stampBackgroundEvent(rawKu, pid: pid, windowID: wid, ownerCid: ownerCid)
                    let kd = Self.patchWindowLocation(rawKd, globalPoint: pt, windowBounds: windowBounds)
                    let ku = Self.patchWindowLocation(rawKu, globalPoint: pt, windowBounds: windowBounds)
                    kd.timestamp = SkyLightBridge.nowNanoseconds()
                    kd.postToPid(pid)
                    usleep((alreadyKey && baseCGFlags.isEmpty) ? 14_000 : 24_000)
                    ku.timestamp = SkyLightBridge.nowNanoseconds()
                    ku.postToPid(pid)
                    if !baseCGFlags.isEmpty {
                        usleep(8_000)
                        self.postWindowBoundFlagsChanged(flags: [], pid: pid, windowID: wid, ownerCid: ownerCid, keyCode: Self.modifierKeyCode(for: baseCGFlags))
                    }
                    return StepOutcome(op: "key", ok: true, backend: "nsevent_pid", detail: spec)
                }
            }

            let src = CGEventSource(stateID: .hidSystemState)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
                return StepOutcome(op: "key", ok: false, backend: "error", detail: "Failed to build key CGEvent")
            }
            down.flags = cgFlags
            up.flags = cgFlags
            down.timestamp = SkyLightBridge.nowNanoseconds()
            down.post(tap: .cghidEventTap)
            usleep((alreadyKey && baseCGFlags.isEmpty) ? 14_000 : 22_000)
            up.timestamp = SkyLightBridge.nowNanoseconds()
            up.post(tap: .cghidEventTap)
            return StepOutcome(op: "key", ok: true, backend: "hid_global", detail: spec)
        }

        return needsASCIILayout ? withTemporaryASCIILayout(dispatchKey) : dispatchKey()
    }

    static func asciiKeyCodeAndShift(for ch: Character) -> (keyCode: CGKeyCode, shift: Bool, unshifted: String)? {
        let shiftedMap: [Character: String] = [
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
            "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`"
        ]
        if let base = shiftedMap[ch], let code = virtualKeyCode(for: base) {
            return (code, true, base)
        }
        let s = String(ch)
        let lower = s.lowercased()
        if let code = virtualKeyCode(for: lower) {
            let isUpper = (s != lower) && (s == s.uppercased())
            return (code, isUpper, lower)
        }
        return nil
    }

    static func implicitModifierFlags(for name: String) -> NSEvent.ModifierFlags {
        switch name {
        case "up", "arrowup", "down", "arrowdown", "left", "arrowleft", "right", "arrowright":
            return [.numericPad, .function]
        case "home", "end", "pageup", "pagedown", "forwarddelete", "del",
             "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12":
            return [.function]
        case "numpad0", "numpad1", "numpad2", "numpad3", "numpad4",
             "numpad5", "numpad6", "numpad7", "numpad8", "numpad9":
            return [.numericPad]
        default:
            return []
        }
    }

    static func charactersForKey(_ name: String) -> String {
        switch name {
        case "return", "enter": return "\r"
        case "tab": return "\t"
        case "space", " ": return " "
        case "escape", "esc": return "\u{1B}"
        case "backspace", "delete": return "\u{7F}"
        case "up", "arrowup": return "\u{F700}"
        case "down", "arrowdown": return "\u{F701}"
        case "left", "arrowleft": return "\u{F702}"
        case "right", "arrowright": return "\u{F703}"
        case "forwarddelete", "del": return "\u{F728}"
        case "home": return "\u{F729}"
        case "end": return "\u{F72B}"
        case "pageup": return "\u{F72C}"
        case "pagedown": return "\u{F72D}"
        case "f1": return "\u{F704}"
        case "f2": return "\u{F705}"
        case "f3": return "\u{F706}"
        case "f4": return "\u{F707}"
        case "f5": return "\u{F708}"
        case "f6": return "\u{F709}"
        case "f7": return "\u{F70A}"
        case "f8": return "\u{F70B}"
        case "f9": return "\u{F70C}"
        case "f10": return "\u{F70D}"
        case "f11": return "\u{F70E}"
        case "f12": return "\u{F70F}"
        default: return name.count == 1 ? name : ""
        }
    }

    static func virtualKeyCode(for name: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
            "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
            "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
            "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
            "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
            "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
            "numpad0": 0x52, "numpad1": 0x53, "numpad2": 0x54, "numpad3": 0x55, "numpad4": 0x56,
            "numpad5": 0x57, "numpad6": 0x58, "numpad7": 0x59, "numpad8": 0x5B, "numpad9": 0x5C,
            "return": 0x24, "enter": 0x24,
            "tab": 0x30,
            "space": 0x31, " ": 0x31,
            "backspace": 0x33, "delete": 0x33,
            "forwarddelete": 0x75, "del": 0x75,
            "escape": 0x35, "esc": 0x35,
            "left": 0x7B, "arrowleft": 0x7B,
            "right": 0x7C, "arrowright": 0x7C,
            "down": 0x7D, "arrowdown": 0x7D,
            "up": 0x7E, "arrowup": 0x7E,
            "home": 0x73, "end": 0x77,
            "pageup": 0x74, "pagedown": 0x79,
            "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
            "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
            "plus": 0x18, "minus": 0x1B
        ]
        return map[name]
    }
}
