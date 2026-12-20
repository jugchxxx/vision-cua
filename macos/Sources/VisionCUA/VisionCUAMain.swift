import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

@main
struct VisionCUAMain {
    static func main() async {
        // Initialize AppKit in .accessory mode on the main thread (no Dock icon, full 120fps HUD overlays)
        OverlayHUD.bootstrapAppKitOnMainThread()

        let args = Array(CommandLine.arguments.dropFirst())
        let cmd = args.first ?? "mcp"

        switch cmd {
        case "mcp":
            let server = MCPServer()
            await server.run()

        case "doctor":
            runDoctor()

        case "windows":
            let filter = args.count > 1 ? args[1] : nil
            let list = WindowManager.shared.listWindows(appFilter: filter)
            let out: JSONValue = .object([
                "count": .int(list.count),
                "windows": .array(list.map { $0.toJSON() })
            ])
            print(out.toCompactJSONString())

        case "test-bg":
            let appName = args.count > 1 ? args[1] : "Calculator"
            await runBackgroundTest(appName: appName)

        case "demo-hud":
            let appName = args.count > 1 ? args[1] : nil
            await runHUDDemo(appName: appName)

        default:
            fputs("Usage: vision-cua [mcp | doctor | windows [filter] | test-bg [app] | demo-hud [app]]\n", stderr)
            exit(1)
        }
    }

    static func runDoctor() {
        let ax = AXIsProcessTrusted()
        let sr = CGPreflightScreenCaptureAccess()
        let sky = SkyLightBridge.shared
        let screen = WindowManager.shared.primaryDisplayBounds()
        let wins = WindowManager.shared.listWindows()

        let report: JSONValue = .object([
            "version": .string("0.3.0"),
            "permissions": .object([
                "accessibility": .bool(ax),
                "screen_recording": .bool(sr)
            ]),
            "skylight": .object([
                "SLEventPostToPid": .bool(sky.hasSkyLightPostToPid),
                "AXUIElementGetWindow": .bool(sky.hasAXGetWindow),
                "SLPSPostEventRecordTo": .bool(sky.hasSLPSPostEvent)
            ]),
            "primary_display": .array([.int(Int(screen.width)), .int(Int(screen.height))]),
            "window_count": .int(wins.count),
            "policy": PolicyGuard.shared.summaryJSON()
        ])
        print(report.toCompactJSONString())
    }

    static func runBackgroundTest(appName: String) async {
        print("=== VisionCUA Background Verification (\(appName)) ===")
        print("Accessibility:", AXIsProcessTrusted(), "| ScreenRecording:", CGPreflightScreenCaptureAccess())
        guard AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() else {
            print("BLOCKED: Grant Accessibility & Screen Recording permissions to Antigravity first.")
            exit(2)
        }

        let frontBefore = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
        let cursorBefore = InputEngine.shared.currentCursorLocation() ?? .zero
        print("Before -> frontmost='\(frontBefore)', cursor=(\(Int(cursorBefore.x)), \(Int(cursorBefore.y)))")

        // Ensure target app is open in background
        let launch = WindowManager.shared.launchApp(nameOrBundle: appName, background: true)
        print("Launch(background=true):", launch.ok, launch.message)
        try? await Task.sleep(nanoseconds: 700_000_000)

        guard let win = WindowManager.shared.findWindow(windowID: nil, app: appName) else {
            print("ERROR: Could not find window for \(appName)")
            exit(1)
        }
        print("Target window: wid=\(win.windowID) pid=\(win.pid) title='\(win.title)' bounds=\(win.bounds)")

        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            let cap1 = try await CaptureEngine.shared.grabRawImage(target: .window(windowID: win.windowID, pid: win.pid), forceFresh: true)
            let dt1 = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
            print("Cold capture: \(cap1.image.width)x\(cap1.image.height) in \(dt1)ms")

            let t1 = CFAbsoluteTimeGetCurrent()
            let cap2 = try await CaptureEngine.shared.grabRawImage(target: .window(windowID: win.windowID, pid: win.pid), forceFresh: false)
            let dt2 = Int(((CFAbsoluteTimeGetCurrent() - t1) * 1000.0).rounded())
            print("Hot RAM capture: \(cap2.image.width)x\(cap2.image.height) in \(dt2)ms")

            // Test compact AX hints
            let vp = ViewportState(
                frameID: "test",
                target: .window(windowID: win.windowID, pid: win.pid),
                targetBounds: cap1.bounds,
                cropNorm: CGRect(x: 0, y: 0, width: 1, height: 1),
                imageWidth: cap1.image.width,
                imageHeight: cap1.image.height,
                appName: cap1.appName,
                windowTitle: cap1.title,
                createdAt: CFAbsoluteTimeGetCurrent()
            )
            let hints = WindowManager.shared.collectCompactAXHints(pid: win.pid, windowID: win.windowID, viewport: vp, maxHints: 15)
            print("AX hints found: \(hints.count)")
            for h in hints.prefix(6) {
                print("  [\(h.role)] '\(h.title)' @(\(h.normX), \(h.normY))")
            }

            // If Calculator, click a digit button in background!
            if let targetBtn = hints.first(where: { $0.role == "Button" && !$0.title.isEmpty && !["Close", "Minimize", "Full Screen"].contains($0.title) }) {
                let pt = vp.toGlobalPoint(normX: Double(targetBtn.normX), normY: Double(targetBtn.normY))
                let clickRes = InputEngine.shared.click(
                    at: pt,
                    button: "left",
                    count: 1,
                    background: true,
                    pid: win.pid,
                    windowID: win.windowID,
                    windowBounds: cap1.bounds,
                    method: "auto"
                )
                print("Background AX click '\(targetBtn.title)': ok=\(clickRes.ok) backend=\(clickRes.backend) detail=\(clickRes.detail ?? "")")
                let settled = try await CaptureEngine.shared.waitForSettle(
                    target: .window(windowID: win.windowID, pid: win.pid),
                    beforeFP: cap1.fp,
                    timeoutMs: 1200,
                    abortCheck: { false }
                )
                print("Settle after AX click: changed=\(settled.metrics.changed) pct=\(settled.metrics.changedPct)% bbox=\(settled.metrics.changedBBox ?? []) in \(settled.metrics.elapsedMs)ms")

                // Also test Tier 2 (SkyLight event) click!
                let beforeEvtFP = FrameFingerprint.from(image: settled.image)
                let evtRes = InputEngine.shared.click(
                    at: pt,
                    button: "left",
                    count: 1,
                    background: true,
                    pid: win.pid,
                    windowID: win.windowID,
                    windowBounds: cap1.bounds,
                    method: "event"
                )
                print("Background SkyLight event click '\(targetBtn.title)': ok=\(evtRes.ok) backend=\(evtRes.backend)")
                let settled2 = try await CaptureEngine.shared.waitForSettle(
                    target: .window(windowID: win.windowID, pid: win.pid),
                    beforeFP: beforeEvtFP,
                    timeoutMs: 1200,
                    abortCheck: { false }
                )
                print("Settle after SkyLight event click: changed=\(settled2.metrics.changed) pct=\(settled2.metrics.changedPct)% bbox=\(settled2.metrics.changedBBox ?? []) in \(settled2.metrics.elapsedMs)ms")
            }

            // Test 1.0s H.264 micro-video recording
            let rec = try await CaptureEngine.shared.startRecording(target: .window(windowID: win.windowID, pid: win.pid), audio: false)
            try? await Task.sleep(nanoseconds: 800_000_000)
            if let vid = await CaptureEngine.shared.stopRecording(handle: rec, target: .window(windowID: win.windowID, pid: win.pid)) {
                let sz = (try? FileManager.default.attributesOfItem(atPath: vid.url.path)[.size] as? Int) ?? 0
                print("Micro-video recorded: \(vid.url.path) (\(vid.frameCount) frames, \(sz / 1024) KB)")
            }

            let frontAfter = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
            let cursorAfter = InputEngine.shared.currentCursorLocation() ?? .zero
            print("After  -> frontmost='\(frontAfter)', cursor=(\(Int(cursorAfter.x)), \(Int(cursorAfter.y)))")
            print("Zero cursor move:", Int(cursorBefore.x) == Int(cursorAfter.x) && Int(cursorBefore.y) == Int(cursorAfter.y))
            print("Zero focus steal:", frontBefore == frontAfter)
        } catch {
            print("Test failed:", error)
            exit(1)
        }
    }

    /// Visual showcase of the inner-window Google volumetric light, gliding ✦ AGY virtual cursor,
    /// click ripples, drag trail, typing toast, and recording halo (zero real clicks, zero focus steal).
    static func runHUDDemo(appName: String?) async {
        let targetBounds: CGRect
        let targetWindowID: CGWindowID?
        let label: String
        if let name = appName, let win = WindowManager.shared.findWindow(windowID: nil, app: name) {
            targetBounds = win.bounds
            targetWindowID = win.windowID
            label = win.appName
        } else if let front = WindowManager.shared.listWindows().first(where: { $0.isFrontmost }) {
            targetBounds = front.bounds
            targetWindowID = front.windowID
            label = front.appName
        } else {
            let s = WindowManager.shared.primaryDisplayBounds()
            targetBounds = CGRect(x: s.midX - 420, y: s.midY - 260, width: 840, height: 520)
            targetWindowID = nil
            label = "Screen"
        }

        let isFullControl = (targetWindowID == nil)
        print("Running Inner Google Light HUD Demo on '\(label)' wid=\(targetWindowID ?? 0) bounds=\(targetBounds)")
        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "thinking…", appName: label, controllingComputer: isFullControl, recording: false, targetWindowID: targetWindowID)
        OverlayHUD.shared.ensureCursorVisible(in: targetBounds)
        try? await Task.sleep(nanoseconds: 650_000_000)

        let p1 = CGPoint(x: targetBounds.minX + targetBounds.width * 0.25, y: targetBounds.minY + targetBounds.height * 0.35)
        let p2 = CGPoint(x: targetBounds.minX + targetBounds.width * 0.72, y: targetBounds.minY + targetBounds.height * 0.42)
        let p3 = CGPoint(x: targetBounds.minX + targetBounds.width * 0.50, y: targetBounds.minY + targetBounds.height * 0.68)

        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "1/4 · clicking", appName: label, controllingComputer: isFullControl, recording: false, targetWindowID: targetWindowID)
        OverlayHUD.shared.glideCursor(to: p1, duration: 0.28)
        try? await Task.sleep(nanoseconds: 340_000_000)
        OverlayHUD.shared.pulseClick(at: p1, button: "left", count: 1)
        try? await Task.sleep(nanoseconds: 700_000_000)

        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "2/4 · scrolling", appName: label, controllingComputer: isFullControl, recording: false, targetWindowID: targetWindowID)
        OverlayHUD.shared.glideCursor(to: p2, duration: 0.34)
        try? await Task.sleep(nanoseconds: 380_000_000)
        OverlayHUD.shared.pulseClick(at: p2, button: "middle", count: 1)
        try? await Task.sleep(nanoseconds: 700_000_000)

        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "3/4 · typing", appName: label, controllingComputer: true, recording: false, targetWindowID: targetWindowID)
        OverlayHUD.shared.glideCursor(to: p3, duration: 0.26)
        try? await Task.sleep(nanoseconds: 320_000_000)
        OverlayHUD.shared.showActionToast(at: p3, text: "⌨ VisionCUA v2.5", style: "type")
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "4/4 · recording ●", appName: label, controllingComputer: isFullControl, recording: true, targetWindowID: targetWindowID)
        OverlayHUD.shared.showActionToast(at: p3, text: "⌘ cmd+k", style: "key")
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        OverlayHUD.shared.showWindowGlow(quartzBounds: targetBounds, status: "done ✓", appName: label, controllingComputer: isFullControl, recording: false, targetWindowID: targetWindowID)
        OverlayHUD.shared.scheduleFadeOut(after: 0.7)
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        print("HUD Demo complete!")
    }
}
