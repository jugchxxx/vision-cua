import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

final class WindowManager {
    static let shared = WindowManager()
    private let axEnableLock = NSLock()
    private var axEnabledPids: Set<pid_t> = []
    private init() {}

    /// Activates Chromium/Electron/WebKit background Accessibility trees (disabled by default until requested).
    /// Cached per PID so subsequent calls cost 0ms.
    func ensureAppAXEnabled(pid: pid_t) {
        guard AXIsProcessTrusted(), pid > 0 else { return }
        let alreadyDone = axEnableLock.withLock { axEnabledPids.contains(pid) }
        if alreadyDone { return }
        _ = axEnableLock.withLock { axEnabledPids.insert(pid) }

        let appAX = AXUIElementCreateApplication(pid)
        let rManual = AXUIElementSetAttributeValue(appAX, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let rEnhanced = AXUIElementSetAttributeValue(appAX, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        if rManual == .success || rEnhanced == .success {
            // Brief one-time settle while Chromium/Electron materializes its live AX tree
            usleep(140_000)
        }
    }

    func primaryDisplayBounds() -> CGRect {
        return CGDisplayBounds(CGMainDisplayID())
    }

    /// Returns Quartz-coordinate rectangles of other applications' windows currently ABOVE `windowID`
    /// at the same or higher layer (`targetLayer...10`) that intersect `bounds`.
    /// Windows belonging to the target window's own PID (e.g. Resolve's own floating EQ / Plugin UI panels)
    /// are NOT counted as occluders so the virtual cursor & HUD stay visible over the app's own panels!
    func occludingRects(above windowID: CGWindowID, within bounds: CGRect) -> [CGRect] {
        guard windowID != 0, bounds.width > 1, bounds.height > 1 else { return [] }
        var targetPID: pid_t = -1
        var targetLayer: Int = 0
        if let selfList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
           let first = selfList.first {
            targetPID = (first[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
            targetLayer = (first[kCGWindowLayer as String] as? Int) ?? 0
        }
        guard let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], windowID) as? [[String: Any]] else {
            return []
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        var occluders: [CGRect] = []
        for entry in above {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            if layer < targetLayer || layer > 10 { continue }
            if let ownerPid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
               ownerPid == myPID || (targetPID > 0 && ownerPid == targetPID) {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha < 0.5 { continue }
            if let bd = entry[kCGWindowBounds as String] as? [String: Any],
               let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
               r.intersects(bounds) {
                occluders.append(r.intersection(bounds))
            }
        }
        return occluders
    }

    /// Resolves exact hardware Z-order levels and anchor windows for `borderPanel` and `cursorPanel`:
    /// - When NO other application overlaps `windowID` (`occludingRects.isEmpty` — e.g. target app is frontmost
    ///   OR sitting unobscured on its own monitor), elevates `borderPanel` (`level = max(targetLayer, topPanelLayer) + 1`,
    ///   at least `4`) and `cursorPanel` (`borderLevel + 1` or `popupLayer + 1`) strictly ABOVE the app's own windows
    ///   & floating panels so clicks / `makeKeyAndOrderFront` inside Resolve NEVER sink the HUD behind the app and
    ///   NEVER require WindowServer re-order fighting (zero flicker!).
    /// - When ANOTHER application overlaps `windowID` (partial occlusion), drops `borderPanel` & `cursorPanel` to
    ///   `targetLayer` with `order(.above, relativeTo:)` so macOS WindowServer natively clips the HUD behind the
    ///   overlapping app at 120 FPS with zero bleed!
    func hudAnchorInfo(for windowID: CGWindowID, bounds: CGRect? = nil) -> (
        borderLayer: Int,
        borderAnchorWID: CGWindowID,
        cursorLayer: Int,
        cursorAnchorWID: CGWindowID,
        elevated: Bool
    ) {
        guard windowID != 0,
              let selfList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let selfEntry = selfList.first else {
            return (0, windowID, 0, windowID, false)
        }

        let targetLayer = (selfEntry[kCGWindowLayer as String] as? Int) ?? 0
        let targetPID = (selfEntry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
        let targetRect: CGRect
        if let b = bounds, b.width > 1, b.height > 1 {
            targetRect = b
        } else if let bd = selfEntry[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary) {
            targetRect = r
        } else {
            targetRect = .zero
        }

        let otherAppOccluders = occludingRects(above: windowID, within: targetRect)
        let isUnobstructed = otherAppOccluders.isEmpty

        var topPanelLayer = targetLayer
        var topCursorLayer = targetLayer
        var topSameLayerWID = windowID

        if targetPID > 0,
           let allOnScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var foundTopCursor = false
            var foundTopPanel = false
            var foundTopSame = false
            for entry in allOnScreen {
                guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid == targetPID else { continue }
                guard let widNum = entry[kCGWindowNumber as String] as? NSNumber else { continue }
                let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
                let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
                if alpha < 0.2 { continue }
                guard let bd = entry[kCGWindowBounds as String] as? [String: Any],
                      let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                      r.width >= 60, r.height >= 40 else { continue }
                let w = CGWindowID(widNum.uint32Value)

                if !foundTopCursor && layer >= targetLayer && layer <= 105 {
                    topCursorLayer = layer
                    foundTopCursor = true
                }
                if !foundTopPanel && layer >= targetLayer && layer <= 10 {
                    topPanelLayer = layer
                    foundTopPanel = true
                }
                if !foundTopSame && layer == targetLayer {
                    topSameLayerWID = w
                    foundTopSame = true
                }
                if foundTopCursor && foundTopPanel && foundTopSame { break }
            }
        }

        if isUnobstructed {
            // Strictly above the target app's main window AND floating NSPanels (`layer 0..3`),
            // while remaining safely below Dock (20) and system Menu Bar (25)!
            let bLvl = min(18, max(max(targetLayer, topPanelLayer), 3) + 1)
            let cLvl = (topCursorLayer >= 100) ? (topCursorLayer + 1) : (bLvl + 1)
            return (bLvl, 0, cLvl, 0, true)
        }

        // Partially occluded by another app -> stay strictly on targetLayer so WindowServer clips behind the other app!
        return (targetLayer, topSameLayerWID, targetLayer, topSameLayerWID, false)
    }

    /// Returns `true` iff `topWID` currently appears strictly ABOVE `bottomWID` in WindowServer's on-screen Z-order.
    func isWindowStrictlyAbove(topWID: Int, bottomWID: CGWindowID) -> Bool {
        guard topWID > 0, bottomWID != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        var topIdx: Int? = nil
        var botIdx: Int? = nil
        for (i, entry) in list.enumerated() {
            guard let n = (entry[kCGWindowNumber as String] as? NSNumber)?.intValue else { continue }
            if n == topWID { topIdx = i }
            if n == Int(bottomWID) { botIdx = i }
            if topIdx != nil && botIdx != nil { break }
        }
        guard let t = topIdx, let b = botIdx else { return false }
        return t < b
    }

    /// Hit-tests the frontmost visible window of `pid` (including floating NSPanels & `layer=101` popup menus)
    /// containing `point`. Ensures pointer steps sent to a main window automatically land on any child panel or
    /// dropdown menu directly under the cursor instead of passing through to the main window behind it!
    func topmostWindowOfPid(
        _ pid: pid_t,
        containing point: CGPoint,
        fallbackWID: CGWindowID,
        fallbackBounds: CGRect
    ) -> (wid: CGWindowID, bounds: CGRect, layer: Int) {
        guard pid > 0,
              let allOnScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return (fallbackWID, fallbackBounds, 0)
        }
        for entry in allOnScreen {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            if layer < 0 || layer > 105 { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha < 0.2 { continue }
            guard let widNum = entry[kCGWindowNumber as String] as? NSNumber,
                  let bd = entry[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  r.width >= 24, r.height >= 24 else { continue }
            if r.contains(point) {
                return (CGWindowID(widNum.uint32Value), r, layer)
            }
        }
        return (fallbackWID, fallbackBounds, 0)
    }

    /// Returns the frontmost visible popup menu / dropdown window (`layer 100...105`, e.g. Qt `QMenu` / `QComboBox`)
    /// owned by `pid`, if one is currently open on screen.
    func activePopupWindowOfPid(_ pid: pid_t) -> (wid: CGWindowID, bounds: CGRect, layer: Int)? {
        guard pid > 0,
              let allOnScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in allOnScreen {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            guard layer >= 100 && layer <= 105 else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha >= 0.3,
                  let widNum = entry[kCGWindowNumber as String] as? NSNumber,
                  let bd = entry[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  r.width >= 40, r.height >= 24 else { continue }
            return (CGWindowID(widNum.uint32Value), r, layer)
        }
        return nil
    }

    /// Resolves which on-screen window of `pid` should receive keyboard events (`key`, `type`, `paste`):
    /// 1) Active on-screen `layer 100...105` popup menu (Qt `QMenu` / `QComboBox` / Cocoa `NSMenu`) if one is open;
    /// 2) The app's own AX-focused window (`kAXFocusedWindowAttribute`) if on-screen (e.g. an open Fairlight
    ///    `Plugin UI Panel` or `EQ`, preventing `cmd+a` / `BackSpace` from leaking into the main window's Media Pool);
    /// 3) Otherwise falls back to `(fallbackWID, fallbackBounds)`.
    func activeKeyboardWindowOfPid(
        _ pid: pid_t,
        fallbackWID: CGWindowID,
        fallbackBounds: CGRect
    ) -> (wid: CGWindowID, bounds: CGRect, layer: Int, isPopup: Bool) {
        guard pid > 0,
              let allOnScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return (fallbackWID, fallbackBounds, 0, false)
        }

        // 1. Open popup menu / dropdown (`layer 100...105`) takes keyboard priority
        var onScreenByWID: [CGWindowID: (bounds: CGRect, layer: Int)] = [:]
        for entry in allOnScreen {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha >= 0.3,
                  let widNum = entry[kCGWindowNumber as String] as? NSNumber,
                  let bd = entry[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  r.width >= 40, r.height >= 24 else { continue }
            let w = CGWindowID(widNum.uint32Value)
            if layer >= 100 && layer <= 105 {
                return (w, r, layer, true)
            }
            if layer >= 0 && layer <= 10 {
                onScreenByWID[w] = (r, layer)
            }
        }

        // 2. App's actual AX-focused window if it is on screen
        if AXIsProcessTrusted() {
            let appAX = AXUIElementCreateApplication(pid)
            var focRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focRef) == .success,
               let rawFoc = focRef,
               CFGetTypeID(rawFoc) == AXUIElementGetTypeID(),
               let focWID = SkyLightBridge.shared.windowID(for: rawFoc as! AXUIElement),
               let info = onScreenByWID[focWID] {
                return (focWID, info.bounds, info.layer, false)
            }
        }

        let fbLayer = onScreenByWID[fallbackWID]?.layer ?? 0
        return (fallbackWID, fallbackBounds, fbLayer, false)
    }

    /// Computes how much of `windowID` is currently visible (not occluded by other normal windows above it).
    /// Returns 0.0 if off-screen or completely covered, up to 1.0 if fully unobscured.
    func visibleFraction(windowID: CGWindowID, bounds: CGRect) -> Double {
        guard windowID != 0, bounds.width > 1, bounds.height > 1 else { return 0.0 }

        // Check if the window is on-screen (handle CFBoolean/NSNumber reliably)
        if let selfList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
           let first = selfList.first {
            let onScreen = (first[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
            if !onScreen { return 0.0 }
        }

        let occluders = occludingRects(above: windowID, within: bounds)
        if occluders.isEmpty { return 1.0 }

        var visible = 0
        for iy in 0..<10 {
            for ix in 0..<10 {
                let pt = CGPoint(
                    x: bounds.minX + (Double(ix) + 0.5) / 10.0 * bounds.width,
                    y: bounds.minY + (Double(iy) + 0.5) / 10.0 * bounds.height
                )
                if !occluders.contains(where: { $0.contains(pt) }) {
                    visible += 1
                }
            }
        }
        return Double(visible) / 100.0
    }

    /// Fast enumeration of normal user windows using Quartz CGWindowListCopyWindowInfo.
    /// Defaults to visible on-screen windows (`includeOffscreen: false`) sorted frontmost & largest first.
    func listWindows(appFilter: String? = nil, includeOffscreen: Bool = false) -> [WindowInfo] {
        let displayBounds = primaryDisplayBounds()
        let dw = max(displayBounds.width, 1.0)
        let dh = max(displayBounds.height, 1.0)

        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        var appLookup: [pid_t: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            appLookup[app.processIdentifier] = app
        }

        let options: CGWindowListOption = includeOffscreen
            ? [.excludeDesktopElements]
            : [.optionOnScreenOnly, .excludeDesktopElements]

        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let noiseOwners: Set<String> = [
            "CursorUIViewService", "WindowManager", "Dock", "SystemUIServer",
            "ControlCenter", "Control Center", "NotificationCenter", "Wallpaper",
            "Window Server", "universalAccessAuthWarn", "AutoFill", "TextInputMenuAgent",
            "loginwindow", "CharacterPalette", "Эмодзи и символы"
        ]

        let myPID = ProcessInfo.processInfo.processIdentifier
        let filterLower = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasFilter = (filterLower != nil && !filterLower!.isEmpty)
        var appMatchedResults: [WindowInfo] = []
        var titleOnlyResults: [WindowInfo] = []
        var axWindowsCache: [pid_t: [AXUIElement]] = [:]

        for entry in rawList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            // Allow normal windows (layer 0) + floating/modal app panels (layers 1..10, e.g. Fairlight NSPanel plugins)
            if layer < 0 || layer > 10 { continue }

            guard let widNum = entry[kCGWindowNumber as String] as? NSNumber,
                  let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            let wid = CGWindowID(widNum.uint32Value)
            let pid = pid_t(pidNum.int32Value)
            if pid == myPID { continue }

            // Skip tiny invisible helper windows
            if bounds.width < 80 || bounds.height < 80 { continue }

            let appObj = appLookup[pid] ?? NSRunningApplication(processIdentifier: pid)
            let ownerName = (entry[kCGWindowOwnerName as String] as? String)
                ?? appObj?.localizedName
                ?? "Unknown"
            let bundleID = appObj?.bundleIdentifier ?? ""
            let bundleBaseName = appObj?.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
            var title = (entry[kCGWindowName as String] as? String) ?? ""
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false

            if !includeOffscreen && !onScreen { continue }

            if !hasFilter {
                if noiseOwners.contains(ownerName) { continue }
                if let appObj = appObj, appObj.activationPolicy == .prohibited { continue }
                if layer > 0 {
                    // For unfiltered list, only expose substantial on-screen floating panels belonging to regular apps
                    if appObj?.activationPolicy != .regular || bounds.width < 120 || bounds.height < 100 {
                        continue
                    }
                }
            }

            var matchedAppName = true
            if let f = filterLower, !f.isEmpty {
                let appHit = ownerName.lowercased().contains(f)
                    || bundleID.lowercased().contains(f)
                    || bundleBaseName.lowercased().contains(f)
                let titleHit = title.lowercased().contains(f)
                if !appHit && !titleHit { continue }
                matchedAppName = appHit
            }

            // Enrich generic floating/plugin panel titles (e.g. DaVinci Resolve Fairlight "Plugin UI Panel") via shallow AX
            if onScreen && AXIsProcessTrusted() && (title == "Plugin UI Panel" || (layer > 0 && title.isEmpty)) {
                if let enriched = enrichPanelTitle(pid: pid, windowID: wid, rawTitle: title, cache: &axWindowsCache) {
                    title = enriched
                }
            }

            let x1 = Int(((bounds.minX - displayBounds.minX) / dw * 1000.0).rounded())
            let y1 = Int(((bounds.minY - displayBounds.minY) / dh * 1000.0).rounded())
            let x2 = Int(((bounds.maxX - displayBounds.minX) / dw * 1000.0).rounded())
            let y2 = Int(((bounds.maxY - displayBounds.minY) / dh * 1000.0).rounded())

            let info = WindowInfo(
                windowID: wid,
                pid: pid,
                appName: ownerName,
                bundleID: bundleID,
                title: title,
                bounds: bounds,
                boundsNorm: [x1, y1, x2, y2],
                isOnScreen: onScreen,
                isFrontmost: pid == frontPid,
                layer: layer
            )
            if matchedAppName {
                appMatchedResults.append(info)
            } else {
                titleOnlyResults.append(info)
            }
        }

        // If `appFilter` matched real application names/bundle IDs (e.g. "Resolve" -> "DaVinci Resolve"),
        // NEVER pollute or override with unrelated windows whose title happens to mention that word
        // (like an IDE/browser tab titled "DaVinci Resolve MCP Access")!
        let results = appMatchedResults.isEmpty ? titleOnlyResults : appMatchedResults

        return results.sorted { a, b in
            if a.isFrontmost != b.isFrontmost { return a.isFrontmost }
            if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
            if (a.layer == 0) != (b.layer == 0) { return a.layer == 0 }
            return (a.bounds.width * a.bounds.height) > (b.bounds.width * b.bounds.height)
        }
    }

    private func enrichPanelTitle(pid: pid_t, windowID: CGWindowID, rawTitle: String, cache: inout [pid_t: [AXUIElement]]) -> String? {
        let axWins: [AXUIElement]
        if let cached = cache[pid] {
            axWins = cached
        } else {
            let appAX = AXUIElementCreateApplication(pid)
            var val: CFTypeRef?
            let fetched = (AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &val) == .success)
                ? ((val as? [AXUIElement]) ?? [])
                : []
            cache[pid] = fetched
            axWins = fetched
        }
        guard let axWin = axWins.first(where: { SkyLightBridge.shared.windowID(for: $0) == windowID }) else {
            return nil
        }

        func isUsefulLabel(_ s: String) -> Bool {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 && trimmed.count <= 48 else { return false }
            if trimmed == "Plugin UI Panel" { return false }
            let hasLetter = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            return hasLetter
        }

        for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
            if let s = axString(axWin, attr), isUsefulLabel(s) {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return rawTitle.isEmpty ? clean : "\(rawTitle) — \(clean)"
            }
        }

        // Shallow BFS (max 28 nodes, depth 4) for first descriptive header text inside the panel
        var queue: [(AXUIElement, Int)] = [(axWin, 0)]
        var visited = 0
        while !queue.isEmpty && visited < 28 {
            let (el, depth) = queue.removeFirst()
            visited += 1
            if depth > 0 {
                let role = axString(el, kAXRoleAttribute) ?? ""
                if role == "AXStaticText" || role == "AXHeading" {
                    let txt = axString(el, kAXValueAttribute) ?? axString(el, kAXTitleAttribute) ?? ""
                    if isUsefulLabel(txt) {
                        let clean = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                        return rawTitle.isEmpty ? clean : "\(rawTitle) — \(clean)"
                    }
                }
            }
            if depth < 4 {
                var chRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &chRef) == .success,
                   let ch = chRef as? [AXUIElement] {
                    for c in ch.prefix(12) { queue.append((c, depth + 1)) }
                }
            }
        }
        return nil
    }

    private func windowStatsForPid(_ pid: pid_t) -> (layer0Count: Int, hasFloatingPanels: Bool) {
        guard let rawList = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return (0, false)
        }
        var layer0 = 0
        var hasPanels = false
        for entry in rawList {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, owner == pid else { continue }
            guard let bd = entry[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
                  r.width >= 80, r.height >= 80 else { continue }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            if layer == 0 {
                layer0 += 1
            } else if layer > 0 && layer <= 10 {
                hasPanels = true
            }
        }
        return (layer0, hasPanels)
    }

    func findWindow(windowID: CGWindowID?, app: String?) -> WindowInfo? {
        if let wid = windowID {
            return listWindows(includeOffscreen: true).first { $0.windowID == wid }
        }
        if let appQuery = app?.trimmingCharacters(in: .whitespacesAndNewlines), !appQuery.isEmpty {
            let q = appQuery.lowercased()
            let candidates = listWindows(appFilter: appQuery, includeOffscreen: true)
            let exact = candidates.filter {
                $0.appName.lowercased() == q || $0.bundleID.lowercased() == q
            }
            let appSub = candidates.filter {
                $0.appName.lowercased().contains(q) || $0.bundleID.lowercased().contains(q)
            }
            let pool = !exact.isEmpty ? exact : (!appSub.isEmpty ? appSub : candidates)
            return pool.sorted { a, b in
                if (a.layer == 0) != (b.layer == 0) { return a.layer == 0 }
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                return (a.bounds.width * a.bounds.height) > (b.bounds.width * b.bounds.height)
            }.first
        }
        return nil
    }

    /// Launches an app by name or bundle ID (optionally without stealing focus when background=true).
    func launchApp(nameOrBundle: String, background: Bool = true) -> (ok: Bool, message: String, pid: pid_t?) {
        let ws = NSWorkspace.shared

        // Already running?
        let q = nameOrBundle.lowercased()
        if let running = ws.runningApplications.first(where: {
            ($0.bundleIdentifier?.lowercased() == q)
                || ($0.localizedName?.lowercased() == q)
                || ($0.localizedName?.lowercased().contains(q) == true)
        }) {
            if !background {
                running.activate(options: [.activateAllWindows])
            }
            return (true, "Already running: \(running.localizedName ?? nameOrBundle)", running.processIdentifier)
        }

        var appURL: URL? = ws.urlForApplication(withBundleIdentifier: nameOrBundle)
        if appURL == nil {
            let candidates = [
                "/Applications/\(nameOrBundle).app",
                "/System/Applications/\(nameOrBundle).app",
                "/System/Applications/Utilities/\(nameOrBundle).app",
                "/Applications/Utilities/\(nameOrBundle).app"
            ]
            for p in candidates where FileManager.default.fileExists(atPath: p) {
                appURL = URL(fileURLWithPath: p)
                break
            }
        }

        guard let url = appURL else {
            return (false, "Application not found: \(nameOrBundle)", nil)
        }

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = !background
        cfg.addsToRecentItems = false

        let sem = DispatchSemaphore(value: 0)
        var launchedApp: NSRunningApplication?
        var launchErr: Error?
        ws.openApplication(at: url, configuration: cfg) { app, err in
            launchedApp = app
            launchErr = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8.0)

        if let err = launchErr {
            return (false, "Launch failed: \(err.localizedDescription)", nil)
        }
        return (true, "Launched \(launchedApp?.localizedName ?? nameOrBundle)", launchedApp?.processIdentifier)
    }

    func focusWindow(windowID: CGWindowID?, app: String?) -> (ok: Bool, message: String) {
        guard let win = findWindow(windowID: windowID, app: app) else {
            return (false, "Target window not found")
        }
        if let running = NSRunningApplication(processIdentifier: win.pid) {
            running.activate(options: [.activateAllWindows])
        }
        let stats = windowStatsForPid(win.pid)
        var preservedPanels = false
        if AXIsProcessTrusted() {
            let appAX = AXUIElementCreateApplication(win.pid)
            // App-level activation brings ALL app windows + floating NSPanels forward in exact Z-order!
            AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

            // Only call kAXRaiseAction on a specific window if it IS a floating panel (layer > 0),
            // OR the app has multiple normal windows and NO floating panels that raising the main window would bury!
            if win.layer > 0 || (stats.layer0Count > 1 && !stats.hasFloatingPanels) {
                if let axWin = findAXWindow(appAX: appAX, windowID: win.windowID) {
                    AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
                }
            } else if stats.hasFloatingPanels {
                preservedPanels = true
            }
        }
        let suffix = preservedPanels ? ", preserved floating panels" : ""
        return (true, "Focused \(win.appName) (wid=\(win.windowID)\(suffix))")
    }

    /// Moves or resizes a window via AXUIElement (works in background without stealing focus!).
    func moveResizeWindow(windowID: CGWindowID?, app: String?, normBounds: [Double]) -> (ok: Bool, message: String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission not granted")
        }
        guard normBounds.count == 4 else {
            return (false, "bounds must be [x1, y1, x2, y2] in 0..1000")
        }
        guard let win = findWindow(windowID: windowID, app: app) else {
            return (false, "Target window not found")
        }

        let screen = primaryDisplayBounds()
        let x = screen.minX + (normBounds[0] / 1000.0) * screen.width
        let y = screen.minY + (normBounds[1] / 1000.0) * screen.height
        let w = max(100.0, ((normBounds[2] - normBounds[0]) / 1000.0) * screen.width)
        let h = max(100.0, ((normBounds[3] - normBounds[1]) / 1000.0) * screen.height)

        let appAX = AXUIElementCreateApplication(win.pid)
        guard let axWin = findAXWindow(appAX: appAX, windowID: win.windowID) else {
            return (false, "Could not locate AXWindow for wid=\(win.windowID)")
        }

        var pos = CGPoint(x: x, y: y)
        var size = CGSize(width: w, height: h)
        if let posVal = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sizeVal)
        }
        return (true, "Moved/resized \(win.appName) (wid=\(win.windowID))")
    }

    func findAXWindow(appAX: AXUIElement, windowID: CGWindowID) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &val) == .success,
              let windows = val as? [AXUIElement] else {
            return nil
        }
        for w in windows {
            if let wid = SkyLightBridge.shared.windowID(for: w), wid == windowID {
                return w
            }
        }
        return windows.first
    }

    /// Ultra-compact interactive AX hints (only clickable/editable controls, capped to maxHints, ~1-2KB total).
    /// Only called when explicitly requested via `look(ax_hints: true)`.
    func collectCompactAXHints(pid: pid_t, windowID: CGWindowID, viewport: ViewportState, maxHints: Int = 60) -> [AXHint] {
        guard AXIsProcessTrusted() else { return [] }
        ensureAppAXEnabled(pid: pid)
        let appAX = AXUIElementCreateApplication(pid)
        guard let rootWin = findAXWindow(appAX: appAX, windowID: windowID) else { return [] }

        let interestingRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
            "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton",
            "AXTab", "AXLink", "AXSlider", "AXMenuItem", "AXDisclosureTriangle",
            "AXSegmentedControl", "AXIncrementor"
        ]

        var hints: [AXHint] = []
        var queue: [(AXUIElement, Int)] = [(rootWin, 0)]
        var visitedCount = 0
        let maxNodes = 800

        while !queue.isEmpty && hints.count < maxHints && visitedCount < maxNodes {
            let (elem, depth) = queue.removeFirst()
            visitedCount += 1

            let role = axString(elem, kAXRoleAttribute) ?? ""
            if interestingRoles.contains(role), let frame = axFrame(elem), frame.width >= 6, frame.height >= 6 {
                let cx = frame.midX
                let cy = frame.midY
                let centerNorm = viewport.toFrameNorm(globalPoint: CGPoint(x: cx, y: cy))
                if centerNorm.x >= 0 && centerNorm.x <= 1000 && centerNorm.y >= 0 && centerNorm.y <= 1000 {
                    let tl = viewport.toFrameNorm(globalPoint: CGPoint(x: frame.minX, y: frame.minY))
                    let br = viewport.toFrameNorm(globalPoint: CGPoint(x: frame.maxX, y: frame.maxY))
                    let title = axString(elem, kAXTitleAttribute)
                        ?? axString(elem, kAXDescriptionAttribute)
                        ?? axString(elem, kAXPlaceholderValueAttribute)
                        ?? axString(elem, kAXValueAttribute)
                        ?? ""
                    let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(50))
                    hints.append(AXHint(
                        role: role.replacingOccurrences(of: "AX", with: ""),
                        title: cleanTitle,
                        normX: Int(centerNorm.x.rounded()),
                        normY: Int(centerNorm.y.rounded()),
                        boundsNorm: [
                            max(0, Int(tl.x.rounded())),
                            max(0, Int(tl.y.rounded())),
                            min(1000, Int(br.x.rounded())),
                            min(1000, Int(br.y.rounded()))
                        ]
                    ))
                }
            }

            if depth < 10 {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(60) {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        return hints
    }

    /// Invokes a macOS application menu bar item by path (e.g. ["File", "Export", "glTF 2.0"]) in the background via AXMenuBar.
    /// Supports exact, ellipsis-stripped, and case-insensitive substring matching (English & localized menus).
    func invokeMenuBar(pid: pid_t, path: [String]) -> (ok: Bool, detail: String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission required for menu bar invocation")
        }
        let steps = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !steps.isEmpty else {
            return (false, "Empty menu path")
        }

        let appAX = AXUIElementCreateApplication(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let rawBar = menuBarRef,
              CFGetTypeID(rawBar) == AXUIElementGetTypeID() else {
            return (false, "App has no accessible AXMenuBar (pid=\(pid))")
        }

        func axChildren(_ el: AXUIElement) -> [AXUIElement] {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success,
                  let arr = ref as? [AXUIElement] else {
                return []
            }
            return arr
        }

        func normalizeTitle(_ s: String) -> String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "…", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }

        func findChild(in container: AXUIElement, matching query: String) -> (el: AXUIElement, title: String)? {
            let children = axChildren(container)
            let q = normalizeTitle(query)
            var titled: [(AXUIElement, String, String)] = []
            for ch in children {
                let raw = axString(ch, kAXTitleAttribute) ?? axString(ch, kAXDescriptionAttribute) ?? ""
                if raw.isEmpty { continue }
                titled.append((ch, raw, normalizeTitle(raw)))
            }
            if let exact = titled.first(where: { $0.2 == q }) {
                return (exact.0, exact.1)
            }
            if let prefix = titled.first(where: { $0.2.hasPrefix(q) }) {
                return (prefix.0, prefix.1)
            }
            if let sub = titled.first(where: { $0.2.contains(q) }) {
                return (sub.0, sub.1)
            }
            return nil
        }

        var container: AXUIElement = (rawBar as! AXUIElement)
        var matchedTitles: [String] = []

        for (idx, step) in steps.enumerated() {
            guard let hit = findChild(in: container, matching: step) else {
                let avail = axChildren(container)
                    .compactMap { axString($0, kAXTitleAttribute) }
                    .filter { !$0.isEmpty }
                    .prefix(12)
                    .joined(separator: ", ")
                return (false, "Menu item '\(step)' not found (available: \(avail))")
            }
            matchedTitles.append(hit.title)

            if idx == steps.count - 1 {
                // Check if enabled before pressing
                var enRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(hit.el, kAXEnabledAttribute as CFString, &enRef) == .success,
                   let enabled = (enRef as? NSNumber)?.boolValue, !enabled {
                    return (false, "Menu item '\(matchedTitles.joined(separator: " › "))' is disabled")
                }
                let err = AXUIElementPerformAction(hit.el, kAXPressAction as CFString)
                if err == .success {
                    return (true, matchedTitles.joined(separator: " › "))
                }
                return (false, "AXPress failed on '\(matchedTitles.joined(separator: " › "))' (err=\(err.rawValue))")
            }

            // Drill into submenu AXMenu child
            var subChildren = axChildren(hit.el)
            if subChildren.isEmpty {
                // Some apps populate dynamic submenus lazily on press
                _ = AXUIElementPerformAction(hit.el, kAXPressAction as CFString)
                usleep(40_000)
                subChildren = axChildren(hit.el)
            }
            if let subMenu = subChildren.first(where: { (axString($0, kAXRoleAttribute) ?? "") == "AXMenu" }) {
                container = subMenu
            } else if let firstSub = subChildren.first {
                container = firstSub
            } else {
                return (false, "No submenu under '\(hit.title)'")
            }
        }
        return (false, "Menu traversal ended unexpectedly")
    }

    func axString(_ elem: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success else { return nil }
        if let s = ref as? String, !s.isEmpty { return s }
        return nil
    }

    func axFrame(_ elem: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pv = posRef, let sv = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard CFGetTypeID(pv) == AXValueGetTypeID(),
              CFGetTypeID(sv) == AXValueGetTypeID(),
              AXValueGetValue(pv as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sv as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
