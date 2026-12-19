import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

final class MCPServer {
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    func run() async {
        // Start global double-Esc kill switch if Accessibility is already granted
        KillSwitch.shared.ensureStarted()

        // Read stdin on a dedicated background thread so AppKit MainRunLoop stays 120fps smooth
        let lineStream = AsyncStream<Data> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let stdinHandle = FileHandle.standardInput
                var buffer = Data()
                while true {
                    let chunk = stdinHandle.availableData
                    if chunk.isEmpty {
                        continuation.finish()
                        break
                    }
                    buffer.append(chunk)
                    while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer.subdata(in: 0..<newlineIdx)
                        buffer.removeSubrange(0...newlineIdx)
                        let trimmed = lineData.filter { $0 != 0x0D }
                        if !trimmed.isEmpty {
                            continuation.yield(trimmed)
                        }
                    }
                }
            }
        }

        for await lineData in lineStream {
            await handleMessage(data: lineData)
        }
        OverlayHUD.shared.hideImmediately()
    }

    private func send(_ value: JSONValue) {
        guard let data = try? encoder.encode(value),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        if let outData = line.data(using: .utf8) {
            FileHandle.standardOutput.write(outData)
        }
        fflush(stdout)
    }

    private func sendResult(id: JSONValue, result: JSONValue) {
        send(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ]))
    }

    private func sendError(id: JSONValue, code: Int, message: String) {
        send(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object([
                "code": .int(code),
                "message": .string(message)
            ])
        ]))
    }

    private func handleMessage(data: Data) async {
        guard let req = try? decoder.decode(JSONValue.self, from: data),
              let method = req["method"]?.stringValue else {
            return
        }

        let id = req["id"]
        let params = req["params"] ?? .object([:])

        switch method {
        case "initialize":
            let clientProto = params["protocolVersion"]?.stringValue ?? "2024-11-05"
            let supportedProto = (clientProto == "2025-03-26" || clientProto == "2024-11-05") ? clientProto : "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(supportedProto),
                "capabilities": .object([
                    "tools": .object([:])
                ]),
                "serverInfo": .object([
                    "name": .string("vision-cua"),
                    "version": .string("0.2.6")
                ]),
                "instructions": .string(
                    "Fast multimodal macOS GUI control using normalized 0..1000 coordinates. " +
                    "Prefer targeting a specific background window via `window_id` or `app` (`background: true` by default — never moves the user's cursor or steals focus). " +
                    "Workflow: 1) `windows` to find target window_id, 2) `look` (with optional `zoom: [x1,y1,x2,y2]` for 1:1 Retina or `watch_seconds` for .mp4 video+audio clips), " +
                    "3) `act` to batch multiple steps (`click`, `type`, `paste`, `key`, `scroll`, `drag`) + automatic visual settle and post-action screenshot in a single call. " +
                    "Pass `frame_id` from a zoomed `look` into `act` to click in 0..1000 relative to that zoom."
                )
            ])
            if let id = id { sendResult(id: id, result: result) }

        case "notifications/initialized", "notifications/cancelled":
            break

        case "ping":
            if let id = id { sendResult(id: id, result: .object([:])) }

        case "tools/list":
            if let id = id {
                sendResult(id: id, result: .object(["tools": .array(toolDefinitions())]))
            }

        case "tools/call":
            guard let id = id else { return }
            guard let toolName = params["name"]?.stringValue else {
                sendError(id: id, code: -32602, message: "Missing tool name")
                return
            }
            let args = params["arguments"] ?? .object([:])
            let res = await dispatchTool(name: toolName, args: args)
            sendResult(id: id, result: res)

        default:
            if let id = id {
                sendError(id: id, code: -32601, message: "Method not found: \(method)")
            }
        }
    }

    // MARK: - Tool Schemas (3 crisp tools)

    private func toolDefinitions() -> [JSONValue] {
        return [
            // 1. windows
            .object([
                "name": .string("windows"),
                "description": .string(
                    "List open macOS apps and windows (returns window_id, pid, app, title, bounds_norm in 0..1000, frontmost) or launch/focus/move_resize a window. Launching defaults to background=true so user focus is not stolen."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "action": .object([
                            "type": .string("string"),
                            "enum": .array([.string("list"), .string("launch"), .string("focus"), .string("move_resize")]),
                            "description": .string("Default 'list'. 'launch' opens app in background unless background=false; 'move_resize' resizes via AX in background.")
                        ]),
                        "app": .object([
                            "type": .string("string"),
                            "description": .string("App name, bundle ID, or substring filter.")
                        ]),
                        "window_id": .object([
                            "type": .string("integer"),
                            "description": .string("Exact CGWindowID for focus or move_resize.")
                        ]),
                        "background": .object([
                            "type": .string("boolean"),
                            "description": .string("For 'launch': default true (open without stealing focus).")
                        ]),
                        "bounds": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("number")]),
                            "description": .string("For 'move_resize': [x1, y1, x2, y2] in 0..1000 screen coordinates.")
                        ]),
                        "include_hidden": .object([
                            "type": .string("boolean"),
                            "description": .string("For 'list': include offscreen/hidden helper windows. Default false (returns visible windows sorted frontmost & largest first).")
                        ])
                    ])
                ])
            ]),

            // 2. look
            .object([
                "name": .string("look"),
                "description": .string(
                    "Capture a fast screenshot or micro-video (.mp4, optional audio) of a background window (by window_id or app, even when occluded) or full screen. All coordinates are normalized 0..1000. Supports 1:1 Retina zoom crops, optional 0..1000 grid overlay, and compact interactive ax_hints."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "window_id": .object([
                            "type": .string("integer"),
                            "description": .string("Target CGWindowID (captures in background without raising window).")
                        ]),
                        "app": .object([
                            "type": .string("string"),
                            "description": .string("Target app name or bundle ID (selects main window in background).")
                        ]),
                        "screen": .object([
                            "type": .string("boolean"),
                            "description": .string("Set true to capture the full primary display.")
                        ]),
                        "zoom": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("number")]),
                            "description": .string("Optional [x1, y1, x2, y2] in 0..1000 to crop at native 1:1 Retina resolution. Pass returned frame_id to `act` to click inside this zoom in 0..1000.")
                        ]),
                        "grid": .object([
                            "type": .string("boolean"),
                            "description": .string("Overlay full 100..900 coordinate grid lines. Default false.")
                        ]),
                        "ruler": .object([
                            "type": .string("boolean"),
                            "description": .string("Overlay minimal 0..1000 tick marks along top & left edges only (never covers center UI; great for first-shot accuracy on wide windows). Default false.")
                        ]),
                        "ax_hints": .object([
                            "type": .string("boolean"),
                            "description": .string("Include compact list of clickable/editable AX controls with 0..1000 centers. Default false.")
                        ]),
                        "watch_seconds": .object([
                            "type": .string("number"),
                            "description": .string("Record a hardware H.264 micro-video clip (0.5..15s) to inspect animations, hover menus, toasts, or playback via read_file.")
                        ]),
                        "audio": .object([
                            "type": .string("boolean"),
                            "description": .string("When watch_seconds is set, also capture system/app audio into the .mp4 clip. Default false.")
                        ]),
                        "max_dim": .object([
                            "type": .string("integer"),
                            "description": .string("Max long-edge pixels for full frame (default 1440).")
                        ]),
                        "inline_image": .object([
                            "type": .string("boolean"),
                            "description": .string("Include base64 MCP ImageContent in addition to image_path. Default false (saves stdio latency; inspect image_path via read_file).")
                        ]),
                        "overlay": .object([
                            "type": .string("boolean"),
                            "description": .string("Show Google-neon window glow HUD overlay (invisible to ScreenCaptureKit). Default true.")
                        ]),
                        "done": .object([
                            "type": .string("boolean"),
                            "description": .string("Set true on the final call of a task to smoothly fade out the HUD right away instead of keeping it lit in 'thinking…' mode. Default false.")
                        ])
                    ])
                ])
            ]),

            // 3. act
            .object([
                "name": .string("act"),
                "description": .string(
                    "Execute a batch of GUI actions in a single call, wait for visual settle via live frame diff, and return the post-action screenshot (or .mp4 clip if record=true) with changed_bbox. Targets a background window by default (background=true) using AX + SkyLight PID events without moving the user's cursor or stealing focus. All x/y coordinates are normalized 0..1000."
                ),
                "inputSchema": .object([
                    "type": .string("object"),
                    "required": .array([.string("steps")]),
                    "properties": .object([
                        "window_id": .object([
                            "type": .string("integer"),
                            "description": .string("Target CGWindowID.")
                        ]),
                        "app": .object([
                            "type": .string("string"),
                            "description": .string("Target app name or bundle ID.")
                        ]),
                        "frame_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional frame_id from a previous `look` (required if clicking in 0..1000 relative to a zoomed crop; also carries target window automatically).")
                        ]),
                        "background": .object([
                            "type": .string("boolean"),
                            "description": .string("Default true when targeting a window/app (never moves real cursor or steals focus). Set false only if foreground HID input is strictly required.")
                        ]),
                        "focus_hint": .object([
                            "type": .string("boolean"),
                            "description": .string("Send SkyLight focus-without-raise hint before background NSEvent delivery (enables Blender/Metal/Electron background clicks & drags; restores prior key focus after batch). Default true.")
                        ]),
                        "steps": .object([
                            "type": .string("array"),
                            "description": .string("Ordered list of actions to execute in one batch."),
                            "items": .object([
                                "type": .string("object"),
                                "required": .array([.string("op")]),
                                "properties": .object([
                                    "op": .object([
                                        "type": .string("string"),
                                        "enum": .array([
                                            .string("click"), .string("move"), .string("drag"), .string("scroll"),
                                            .string("type"), .string("paste"), .string("key"), .string("menu"),
                                            .string("wait"), .string("focus")
                                        ])
                                    ]),
                                    "x": .object(["type": .string("number"), "description": .string("Normalized 0..1000 X")]),
                                    "y": .object(["type": .string("number"), "description": .string("Normalized 0..1000 Y")]),
                                    "button": .object(["type": .string("string"), "enum": .array([.string("left"), .string("right"), .string("middle")]), "description": .string("Mouse button for click or drag (e.g. 'middle' for Blender 3D orbit!). Default 'left'.")]),
                                    "count": .object(["type": .string("integer"), "description": .string("1=single, 2=double, 3=triple")]),
                                    "method": .object(["type": .string("string"), "enum": .array([.string("auto"), .string("ax"), .string("event")]), "description": .string("Background dispatch strategy (default auto: AX first, then verified NSEvent/SkyLight PID).")]),
                                    "from": .object(["type": .string("array"), "items": .object(["type": .string("number")]), "description": .string("[x, y] in 0..1000 for drag start")]),
                                    "to": .object(["type": .string("array"), "items": .object(["type": .string("number")]), "description": .string("[x, y] in 0..1000 for drag end")]),
                                    "duration_ms": .object(["type": .string("integer"), "description": .string("Drag duration in ms (default 360)")]),
                                    "dx": .object(["type": .string("integer"), "description": .string("Horizontal scroll lines")]),
                                    "dy": .object(["type": .string("integer"), "description": .string("Vertical scroll lines (negative=down, positive=up)")]),
                                    "text": .object(["type": .string("string"), "description": .string("Text for type/paste (full Unicode/Cyrillic safe)")]),
                                    "replace": .object(["type": .string("boolean"), "description": .string("For type: replace existing field value")]),
                                    "key": .object(["type": .string("string"), "description": .string("Key or hotkey combo e.g. 'Return', 'Escape', 'cmd+k', 'numpad0'")]),
                                    "path": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("For op='menu': macOS menu bar path e.g. ['File', 'Export', 'glTF 2.0'] invoked cleanly in background via AXMenuBar.")]),
                                    "modifiers": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Optional modifier keys for click, drag, scroll, or key: ['shift', 'cmd', 'alt', 'ctrl'].")]),
                                    "ms": .object(["type": .string("integer"), "description": .string("Sleep duration for wait step")])
                                ])
                            ])
                        ]),
                        "settle": .object([
                            "type": .string("boolean"),
                            "description": .string("Wait for live screen diff to react and stabilize before capturing result. Default true.")
                        ]),
                        "settle_timeout_ms": .object([
                            "type": .string("integer"),
                            "description": .string("Max ms to wait for settle (default 1500).")
                        ]),
                        "show_marker": .object([
                            "type": .string("boolean"),
                            "description": .string("Draw crosshair marker(s) on returned screenshot where pointer actions landed. Default true.")
                        ]),
                        "keep_zoom": .object([
                            "type": .string("boolean"),
                            "description": .string("When frame_id came from a zoomed `look`, keep that exact 1:1 Retina zoom crop on the post-action screenshot & returned frame_id. Default false.")
                        ]),
                        "record": .object([
                            "type": .string("boolean"),
                            "description": .string("Record an H.264 .mp4 micro-video of the entire batch execution + settle. Default false.")
                        ]),
                        "audio": .object([
                            "type": .string("boolean"),
                            "description": .string("When record=true, also capture audio. Default false.")
                        ]),
                        "restore_cursor": .object([
                            "type": .string("boolean"),
                            "description": .string("In foreground mode, restore user's physical cursor after batch. Default true.")
                        ]),
                        "inline_image": .object([
                            "type": .string("boolean"),
                            "description": .string("Include base64 MCP ImageContent in addition to image_path. Default false (inspect image_path via read_file).")
                        ]),
                        "overlay": .object([
                            "type": .string("boolean"),
                            "description": .string("Show Google-neon window glow, gliding ✦ AGY virtual cursor, click ripples, and key/type toasts (invisible to ScreenCaptureKit). Default true.")
                        ]),
                        "done": .object([
                            "type": .string("boolean"),
                            "description": .string("Set true on the final action of a task to show 'done ✓' and fade out the HUD immediately (otherwise HUD stays continuously active in 'thinking…' mode for 25s with zero flicker). Default false.")
                        ])
                    ])
                ])
            ])
        ]
    }

    // MARK: - Tool Dispatch

    private func toolError(_ message: String) -> JSONValue {
        return .object([
            "isError": .bool(true),
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(message)
                ])
            ])
        ])
    }

    private func toolSuccess(meta: JSONValue, imageBase64: String? = nil, imageMime: String? = nil) -> JSONValue {
        var content: [JSONValue] = [
            .object([
                "type": .string("text"),
                "text": .string(meta.toCompactJSONString())
            ])
        ]
        if let b64 = imageBase64, let mime = imageMime {
            content.append(.object([
                "type": .string("image"),
                "data": .string(b64),
                "mimeType": .string(mime)
            ]))
        }
        return .object([
            "content": .array(content)
        ])
    }

    private func dispatchTool(name: String, args: JSONValue) async -> JSONValue {
        switch name {
        case "windows":
            return handleWindows(args: args)
        case "look":
            return await handleLook(args: args)
        case "act":
            return await handleAct(args: args)
        default:
            return toolError("Unknown tool: \(name)")
        }
    }

    // MARK: - windows

    private func handleWindows(args: JSONValue) -> JSONValue {
        let action = args["action"]?.stringValue ?? "list"
        let app = args["app"]?.stringValue
        let wid = args["window_id"]?.intValue.map { CGWindowID($0) }

        switch action {
        case "launch":
            guard let targetApp = app, !targetApp.isEmpty else {
                return toolError("Missing 'app' parameter for launch")
            }
            let bg = args["background"]?.boolValue ?? true
            let res = WindowManager.shared.launchApp(nameOrBundle: targetApp, background: bg)
            if !res.ok { return toolError(res.message) }
            // Wait up to 1.2s for the launched app's first window to map so window_id is ready immediately
            var wins: [WindowInfo] = []
            for _ in 0..<15 {
                usleep(80_000)
                if let pid = res.pid {
                    wins = WindowManager.shared.listWindows(includeOffscreen: true).filter { $0.pid == pid }
                }
                if wins.isEmpty {
                    wins = WindowManager.shared.listWindows(appFilter: targetApp)
                }
                if !wins.isEmpty { break }
            }
            return toolSuccess(meta: .object([
                "ok": .bool(true),
                "message": .string(res.message),
                "pid": res.pid.map { .int(Int($0)) } ?? .null,
                "background": .bool(bg),
                "windows": .array(wins.map { $0.toJSON() })
            ]))

        case "focus":
            let res = WindowManager.shared.focusWindow(windowID: wid, app: app)
            return res.ok
                ? toolSuccess(meta: .object(["ok": .bool(true), "message": .string(res.message)]))
                : toolError(res.message)

        case "move_resize":
            guard let arr = args["bounds"]?.arrayValue else {
                return toolError("Missing 'bounds': [x1, y1, x2, y2] in 0..1000")
            }
            let nums = arr.compactMap { $0.doubleValue }
            let res = WindowManager.shared.moveResizeWindow(windowID: wid, app: app, normBounds: nums)
            return res.ok
                ? toolSuccess(meta: .object(["ok": .bool(true), "message": .string(res.message)]))
                : toolError(res.message)

        default:
            let includeHidden = args["include_hidden"]?.boolValue ?? false
            let list = WindowManager.shared.listWindows(appFilter: app, includeOffscreen: includeHidden)
            let screen = WindowManager.shared.primaryDisplayBounds()
            return toolSuccess(meta: .object([
                "permissions": .object([
                    "accessibility": .bool(AXIsProcessTrusted()),
                    "screen_recording": .bool(CGPreflightScreenCaptureAccess())
                ]),
                "screen_logical_px": .array([.int(Int(screen.width)), .int(Int(screen.height))]),
                "count": .int(list.count),
                "windows": .array(list.map { $0.toJSON() })
            ]))
        }
    }

    // MARK: - Target Resolution Helper

    private func resolveTarget(args: JSONValue) -> (target: CaptureTarget, winInfo: WindowInfo?, baseViewport: ViewportState?, error: String?) {
        // 1. If frame_id is passed, inherit its exact target & zoom viewport!
        if let fid = args["frame_id"]?.stringValue, !fid.isEmpty {
            if let vp = CaptureEngine.shared.viewport(for: fid) {
                switch vp.target {
                case .window(let wid, _):
                    let liveWin = WindowManager.shared.findWindow(windowID: wid, app: nil)
                    // Refresh targetBounds if window moved since last look, preserving cropNorm
                    let updatedVP = ViewportState(
                        frameID: vp.frameID,
                        target: vp.target,
                        targetBounds: liveWin?.bounds ?? vp.targetBounds,
                        cropNorm: vp.cropNorm,
                        imageWidth: vp.imageWidth,
                        imageHeight: vp.imageHeight,
                        appName: liveWin?.appName ?? vp.appName,
                        windowTitle: liveWin?.title ?? vp.windowTitle,
                        createdAt: vp.createdAt
                    )
                    return (vp.target, liveWin, updatedVP, nil)
                case .display:
                    return (vp.target, nil, vp, nil)
                }
            } else {
                return (.display(CGMainDisplayID()), nil, nil, "Unknown or expired frame_id: \(fid)")
            }
        }

        // 2. Explicit screen capture
        if args["screen"]?.boolValue == true {
            return (.display(CGMainDisplayID()), nil, nil, nil)
        }

        // 3. Window by ID or app name
        let wid = args["window_id"]?.intValue.map { CGWindowID($0) }
        let app = args["app"]?.stringValue
        if wid != nil || (app != nil && !(app!.isEmpty)) {
            guard let win = WindowManager.shared.findWindow(windowID: wid, app: app) else {
                return (.display(CGMainDisplayID()), nil, nil, "Target window not found (window_id=\(wid.map(String.init) ?? "nil"), app=\(app ?? "nil")). Call `windows` to inspect open windows.")
            }
            return (.window(windowID: win.windowID, pid: win.pid), win, nil, nil)
        }

        // 4. Default to primary display if neither window_id nor app given
        return (.display(CGMainDisplayID()), nil, nil, nil)
    }

    /// Resolves exact HUD bounds, windowID, appName, and full-control state:
    /// - Specific window target -> ALWAYS hardware-anchored strictly to that window (`wid`) at `.normal` level
    ///   ("AGY is using <App>"), so switching to any other app NEVER shows the glow on unrelated windows!
    /// - Explicit full-screen (`screen: true`, no target window) -> "AGY is controlling computer" inset to
    ///   `NSScreen.main.visibleFrame` (never covering Menu Bar or Dock, never hijacking a random app window).
    private func resolveHUDTarget(
        target: CaptureTarget,
        fallbackBounds: CGRect,
        fallbackApp: String?,
        fullControl: Bool
    ) -> (bounds: CGRect, wid: CGWindowID?, appName: String?, controllingComputer: Bool) {
        if case .window(let wid, _) = target {
            return (fallbackBounds, wid, fallbackApp, false)
        }
        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        if let vf = NSScreen.main?.visibleFrame, vf.width > 100, vf.height > 100 {
            let qRect = CGRect(x: vf.minX, y: primaryH - vf.maxY, width: vf.width, height: vf.height)
            return (qRect, nil, nil, true)
        }
        return (fallbackBounds, nil, nil, true)
    }

    // MARK: - look

    private func handleLook(args: JSONValue) async -> JSONValue {
        let t0 = CFAbsoluteTimeGetCurrent()
        let resolved = resolveTarget(args: args)
        if let err = resolved.error {
            return toolError(err)
        }

        let target = resolved.target
        let zoomNums = args["zoom"]?.arrayValue?.compactMap { $0.doubleValue }
        let drawGrid = args["grid"]?.boolValue ?? false
        let drawRuler = args["ruler"]?.boolValue ?? false
        let wantAXHints = args["ax_hints"]?.boolValue ?? false
        let maxDim = args["max_dim"]?.intValue ?? 1440
        let watchSec = args["watch_seconds"]?.doubleValue
        let wantAudio = args["audio"]?.boolValue ?? false
        let showOverlay = args["overlay"]?.boolValue ?? true
        let isDone = args["done"]?.boolValue ?? false

        do {
            var videoPath: String? = nil
            var videoFrames: Int? = nil

            if let dur = watchSec, dur > 0 {
                let clamped = min(max(dur, 0.4), 15.0)
                if showOverlay, let w = resolved.winInfo {
                    OverlayHUD.shared.showWindowGlow(quartzBounds: w.bounds, status: wantAudio ? "recording + audio ●" : "recording ●", appName: w.appName, controllingComputer: false, recording: true, targetWindowID: w.windowID)
                }
                KillSwitch.shared.reset()
                let recInfo = try await CaptureEngine.shared.startRecording(target: target, audio: wantAudio)
                let deadline = CFAbsoluteTimeGetCurrent() + clamped
                while CFAbsoluteTimeGetCurrent() < deadline {
                    if KillSwitch.shared.isAborted() {
                        OverlayHUD.shared.pulseAborted()
                        break
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if let finished = await CaptureEngine.shared.stopRecording(
                    recorder: recInfo.recorder,
                    target: target,
                    audio: wantAudio,
                    startWall: recInfo.startWall
                ) {
                    videoPath = finished.url.path
                    videoFrames = finished.frameCount
                }
            }

            let raw = try await CaptureEngine.shared.grabRawImage(target: target, forceFresh: watchSec == nil)
            if showOverlay {
                let hud = resolveHUDTarget(target: target, fallbackBounds: raw.bounds, fallbackApp: raw.appName, fullControl: false)
                OverlayHUD.shared.showWindowGlow(
                    quartzBounds: hud.bounds,
                    status: isDone ? "done ✓" : (zoomNums != nil ? "zoomed · thinking…" : "thinking…"),
                    appName: hud.appName,
                    controllingComputer: hud.controllingComputer,
                    recording: false,
                    targetWindowID: hud.wid
                )
                OverlayHUD.shared.ensureCursorVisible(in: hud.bounds)
                let holdSec: Double = isDone ? 0.75 : (hud.wid != nil ? 24.0 : 4.0)
                OverlayHUD.shared.scheduleFadeOut(after: holdSec)
            }
            let captureMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())

            let rendered = try CaptureEngine.shared.renderFrame(
                rawImage: raw.image,
                target: target,
                bounds: raw.bounds,
                appName: raw.appName,
                title: raw.title,
                zoomNorm: zoomNums,
                maxDim: maxDim,
                drawGrid: drawGrid,
                drawRuler: drawRuler,
                captureMs: captureMs
            )

            var metaObj: [String: JSONValue] = [
                "frame_id": .string(rendered.viewport.frameID),
                "target": .string(target.cacheKey),
                "app": .string(rendered.viewport.appName ?? "Screen"),
                "image_size": .array([.int(rendered.viewport.imageWidth), .int(rendered.viewport.imageHeight)]),
                "image_path": .string(rendered.filePath),
                "capture_ms": .int(captureMs)
            ]

            if let title = rendered.viewport.windowTitle, !title.isEmpty {
                metaObj["title"] = .string(title)
            }
            if case .window(let wid, let pid) = target {
                metaObj["window_id"] = .int(Int(wid))
                metaObj["pid"] = .int(Int(pid))
            }
            if zoomNums != nil {
                let c = rendered.viewport.cropNorm
                metaObj["crop_norm"] = .array([
                    .int(Int((c.minX * 1000).rounded())),
                    .int(Int((c.minY * 1000).rounded())),
                    .int(Int((c.maxX * 1000).rounded())),
                    .int(Int((c.maxY * 1000).rounded()))
                ])
            }
            if let vp = videoPath {
                metaObj["video_path"] = .string(vp)
                metaObj["video_frames"] = .int(videoFrames ?? 0)
                metaObj["audio_recorded"] = .bool(wantAudio)
            }
            if wantAXHints, case .window(let wid, let pid) = target {
                let hints = WindowManager.shared.collectCompactAXHints(pid: pid, windowID: wid, viewport: rendered.viewport)
                metaObj["ax_hints"] = .array(hints.map { $0.toJSON() })
            }

            let inlineImg = args["inline_image"]?.boolValue ?? false
            return toolSuccess(
                meta: .object(metaObj),
                imageBase64: inlineImg ? rendered.base64 : nil,
                imageMime: inlineImg ? rendered.mimeType : nil
            )
        } catch {
            return toolError("Capture failed: \(error.localizedDescription). Check macOS Screen Recording permission for Antigravity.")
        }
    }

    // MARK: - act

    private func handleAct(args: JSONValue) async -> JSONValue {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let steps = args["steps"]?.arrayValue, !steps.isEmpty else {
            return toolError("Missing or empty 'steps' array")
        }

        let resolved = resolveTarget(args: args)
        if let err = resolved.error {
            return toolError(err)
        }

        let target = resolved.target
        let isWindowTarget: Bool
        let targetPID: pid_t?
        let targetWID: CGWindowID?
        switch target {
        case .window(let wid, let pid):
            isWindowTarget = true
            targetWID = wid
            targetPID = pid
        case .display:
            isWindowTarget = false
            targetWID = nil
            targetPID = nil
        }

        // Background mode is DEFAULT when targeting a specific window!
        let background = args["background"]?.boolValue ?? isWindowTarget
        let focusHint = args["focus_hint"]?.boolValue ?? true
        let wantSettle = args["settle"]?.boolValue ?? true
        let settleTimeoutMs = args["settle_timeout_ms"]?.intValue ?? 1500
        let showMarker = args["show_marker"]?.boolValue ?? true
        let keepZoom = args["keep_zoom"]?.boolValue ?? false
        let wantRecord = args["record"]?.boolValue ?? false
        let wantAudio = args["audio"]?.boolValue ?? false
        let restoreCursor = args["restore_cursor"]?.boolValue ?? true
        let showOverlay = args["overlay"]?.boolValue ?? true
        let isDone = args["done"]?.boolValue ?? false

        KillSwitch.shared.ensureStarted()
        KillSwitch.shared.reset()

        do {
            // 1. Capture pre-action baseline fingerprint (fast ~15ms)
            let before = try await CaptureEngine.shared.grabRawImage(target: target, forceFresh: false)

            // Build active coordinate mapper (preserves zoom crop if frame_id was passed!)
            let activeVP = resolved.baseViewport ?? ViewportState(
                frameID: "live",
                target: target,
                targetBounds: before.bounds,
                cropNorm: CGRect(x: 0, y: 0, width: 1, height: 1),
                imageWidth: before.image.width,
                imageHeight: before.image.height,
                appName: before.appName,
                windowTitle: before.title,
                createdAt: CFAbsoluteTimeGetCurrent()
            )

            // If foreground mode (`background: false`) targets a specific window, guarantee that window is raised
            // and unobscured BEFORE posting global HID events so clicks NEVER land on whatever app is above it!
            if !background, let wid = targetWID, let pid = targetPID {
                let firstIsFocus = steps.first?["op"]?.stringValue?.lowercased() == "focus"
                if !firstIsFocus {
                    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                    let vis = WindowManager.shared.visibleFraction(windowID: wid, bounds: activeVP.targetBounds)
                    if frontPid != pid || vis < 0.92 {
                        _ = WindowManager.shared.focusWindow(windowID: wid, app: activeVP.appName)
                        try? await Task.sleep(nanoseconds: 110_000_000)
                    }
                }
            }

            let hudTarget = resolveHUDTarget(target: target, fallbackBounds: activeVP.targetBounds, fallbackApp: activeVP.appName, fullControl: !background)
            if showOverlay {
                OverlayHUD.shared.showWindowGlow(
                    quartzBounds: hudTarget.bounds,
                    status: wantRecord ? "recording ●" : (background ? "working…" : "acting…"),
                    appName: hudTarget.appName,
                    controllingComputer: hudTarget.controllingComputer,
                    recording: wantRecord,
                    targetWindowID: hudTarget.wid
                )
            }

            // Optional micro-video recording during batch + settle
            var activeRec: (recorder: MicroVideoRecorder, sessionKey: String, startWall: CFAbsoluteTime)? = nil
            if wantRecord {
                activeRec = try? await CaptureEngine.shared.startRecording(target: target, audio: wantAudio)
            }

            // Save hardware cursor if foreground, and save prior frontmost process for background focus restore
            let savedCursor = (!background && restoreCursor) ? InputEngine.shared.currentCursorLocation() : nil
            let prevFront = background ? InputEngine.shared.captureFrontmostProcess() : nil
            var usedBackgroundKeyHint = false

            var outcomes: [StepOutcome] = []
            var markersGlobal: [(pt: CGPoint, label: String)] = []
            var lastPoint: CGPoint? = nil
            var aborted = false
            let winCenter = CGPoint(x: activeVP.targetBounds.midX, y: activeVP.targetBounds.midY)
            let totalSteps = steps.count

            // 2. Execute step batch
            for (idx, step) in steps.enumerated() {
                if KillSwitch.shared.isAborted() {
                    aborted = true
                    if showOverlay { OverlayHUD.shared.pulseAborted() }
                    break
                }
                guard let op = step["op"]?.stringValue?.lowercased() else {
                    outcomes.append(StepOutcome(op: "unknown", ok: false, backend: "error", detail: "Missing 'op'"))
                    continue
                }
                let stepTag = totalSteps > 1 ? "\(idx + 1)/\(totalSteps) · " : ""

                switch op {
                case "click":
                    guard let nx = step["x"]?.doubleValue, let ny = step["y"]?.doubleValue else {
                        outcomes.append(StepOutcome(op: "click", ok: false, backend: "error", detail: "Missing x/y"))
                        continue
                    }
                    let pt = activeVP.toGlobalPoint(normX: nx, normY: ny)
                    lastPoint = pt
                    markersGlobal.append((pt, "\(idx + 1)"))
                    let btn = step["button"]?.stringValue ?? "left"
                    let cnt = step["count"]?.intValue ?? 1
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    let method = step["method"]?.stringValue ?? "auto"
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)clicking\(wantRecord ? " ●" : "")", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.glideCursor(to: pt, duration: 0.08)
                        try? await Task.sleep(nanoseconds: 45_000_000)
                        OverlayHUD.shared.pulseClick(at: pt, button: btn, count: cnt)
                    }
                    let out = InputEngine.shared.click(
                        at: pt,
                        button: btn,
                        count: cnt,
                        modifiers: mods,
                        background: background,
                        pid: targetPID,
                        windowID: targetWID,
                        windowBounds: activeVP.targetBounds,
                        method: method,
                        focusHint: focusHint
                    )
                    if out.backend == "nsevent_pid" { usedBackgroundKeyHint = true }
                    outcomes.append(out)

                case "move":
                    guard let nx = step["x"]?.doubleValue, let ny = step["y"]?.doubleValue else {
                        outcomes.append(StepOutcome(op: "move", ok: false, backend: "error", detail: "Missing x/y"))
                        continue
                    }
                    let pt = activeVP.toGlobalPoint(normX: nx, normY: ny)
                    lastPoint = pt
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.glideCursor(to: pt, duration: 0.14)
                    }
                    outcomes.append(InputEngine.shared.move(at: pt, background: background, pid: targetPID, windowID: targetWID, windowBounds: activeVP.targetBounds))

                case "drag":
                    guard let fromArr = step["from"]?.arrayValue, fromArr.count == 2,
                          let toArr = step["to"]?.arrayValue, toArr.count == 2,
                          let fx = fromArr[0].doubleValue, let fy = fromArr[1].doubleValue,
                          let tx = toArr[0].doubleValue, let ty = toArr[1].doubleValue else {
                        outcomes.append(StepOutcome(op: "drag", ok: false, backend: "error", detail: "Missing from/to [x,y]"))
                        continue
                    }
                    let fPt = activeVP.toGlobalPoint(normX: fx, normY: fy)
                    let tPt = activeVP.toGlobalPoint(normX: tx, normY: ty)
                    lastPoint = tPt
                    markersGlobal.append((fPt, "D1"))
                    markersGlobal.append((tPt, "D2"))
                    let btn = step["button"]?.stringValue ?? "left"
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    let dur = step["duration_ms"]?.intValue ?? 360
                    let trackHUD = showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen
                    if trackHUD {
                        let dragLabel = btn == "middle" ? "orbiting" : "dragging"
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)\(dragLabel)", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.pulseClick(at: fPt, button: btn, count: 1)
                    }
                    let out = InputEngine.shared.drag(
                        from: fPt,
                        to: tPt,
                        button: btn,
                        modifiers: mods,
                        durationMs: dur,
                        background: background,
                        pid: targetPID,
                        windowID: targetWID,
                        windowBounds: activeVP.targetBounds,
                        focusHint: focusHint,
                        onStepPoint: trackHUD ? { pt in OverlayHUD.shared.moveCursorInstant(to: pt) } : nil
                    )
                    if out.backend == "nsevent_pid" { usedBackgroundKeyHint = true }
                    outcomes.append(out)

                case "scroll":
                    let nx = step["x"]?.doubleValue ?? 500.0
                    let ny = step["y"]?.doubleValue ?? 500.0
                    let pt = activeVP.toGlobalPoint(normX: nx, normY: ny)
                    let dx = step["dx"]?.intValue ?? 0
                    let dy = step["dy"]?.intValue ?? -5
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)scrolling", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.glideCursor(to: pt, duration: 0.10)
                        let arrow = dy < 0 ? "↓" : (dy > 0 ? "↑" : (dx < 0 ? "←" : "→"))
                        let modPrefix = mods.isEmpty ? "" : (mods.joined(separator: "+") + "+")
                        OverlayHUD.shared.showActionToast(at: pt, text: "\(arrow) \(modPrefix)scroll", style: "key")
                    }
                    if !mods.isEmpty { usedBackgroundKeyHint = true }
                    outcomes.append(InputEngine.shared.scroll(at: pt, dx: dx, dy: dy, modifiers: mods, background: background, pid: targetPID, windowID: targetWID, windowBounds: activeVP.targetBounds))

                case "type":
                    guard let text = step["text"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "type", ok: false, backend: "error", detail: "Missing text"))
                        continue
                    }
                    let replace = step["replace"]?.boolValue ?? false
                    let method = step["method"]?.stringValue ?? "auto"
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)typing", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "⌨ \(text)", style: "type")
                    }
                    let out = InputEngine.shared.typeText(
                        text,
                        replace: replace,
                        background: background,
                        pid: targetPID,
                        windowID: targetWID,
                        windowBounds: activeVP.targetBounds,
                        lastPoint: lastPoint,
                        method: method
                    )
                    if out.backend != "ax_selected_text" && out.backend != "ax_value" { usedBackgroundKeyHint = true }
                    outcomes.append(out)

                case "paste":
                    guard let text = step["text"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "paste", ok: false, backend: "error", detail: "Missing text"))
                        continue
                    }
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)pasting", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "📋 \(text)", style: "type")
                    }
                    usedBackgroundKeyHint = true
                    outcomes.append(InputEngine.shared.pasteText(text, background: background, pid: targetPID, windowID: targetWID, windowBounds: activeVP.targetBounds, lastPoint: lastPoint))

                case "key":
                    guard let keySpec = step["key"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "key", ok: false, backend: "error", detail: "Missing key"))
                        continue
                    }
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        let label = mods.isEmpty ? keySpec : (mods.joined(separator: "+") + "+" + keySpec)
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)key \(label)", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "⌘ \(label)", style: "key")
                    }
                    usedBackgroundKeyHint = true
                    outcomes.append(InputEngine.shared.pressKey(spec: keySpec, modifiers: mods, background: background, pid: targetPID, windowID: targetWID, windowBounds: activeVP.targetBounds, lastPoint: lastPoint))

                case "menu":
                    guard let pathArr = step["path"]?.arrayValue else {
                        outcomes.append(StepOutcome(op: "menu", ok: false, backend: "error", detail: "Missing 'path' array e.g. ['File', 'Save']"))
                        continue
                    }
                    let path = pathArr.compactMap { $0.stringValue }
                    guard let pid = targetPID else {
                        outcomes.append(StepOutcome(op: "menu", ok: false, backend: "error", detail: "op='menu' requires a target window_id or app"))
                        continue
                    }
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        let label = path.joined(separator: " › ")
                        OverlayHUD.shared.showWindowGlow(quartzBounds: hudTarget.bounds, status: "\(stepTag)menu", appName: hudTarget.appName, controllingComputer: hudTarget.controllingComputer, recording: wantRecord, targetWindowID: hudTarget.wid)
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "☰ \(label)", style: "key")
                    }
                    let res = WindowManager.shared.invokeMenuBar(pid: pid, path: path)
                    outcomes.append(StepOutcome(op: "menu", ok: res.ok, backend: "ax_menu", detail: res.detail))

                case "wait":
                    let ms = min(max(step["ms"]?.intValue ?? 250, 10), 10_000)
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    outcomes.append(StepOutcome(op: "wait", ok: true, backend: "sleep", detail: "\(ms)ms"))

                case "focus":
                    let res = WindowManager.shared.focusWindow(windowID: targetWID, app: activeVP.appName)
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    outcomes.append(StepOutcome(op: "focus", ok: res.ok, backend: "workspace", detail: res.message))

                default:
                    outcomes.append(StepOutcome(op: op, ok: false, backend: "error", detail: "Unsupported op"))
                }

                // Short inter-step breathing room inside a multi-step batch
                if idx + 1 < steps.count && op != "wait" {
                    try? await Task.sleep(nanoseconds: 35_000_000)
                }
            }

            // Restore user's previous key focus cleanly if we sent a background SkyLight key-window hint
            // (85ms grace window lets async Electron/Chromium renderers finish processing mouseUp/keys first!)
            if usedBackgroundKeyHint, let prev = prevFront, let tPid = targetPID, prev.pid != tPid, prev.windowID != 0 {
                usleep(85_000)
                _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: prev.pid, windowID: prev.windowID)
            }

            if let cursor = savedCursor {
                InputEngine.shared.restoreCursor(to: cursor)
            }

            if showOverlay && !aborted {
                OverlayHUD.shared.showWindowGlow(
                    quartzBounds: hudTarget.bounds,
                    status: isDone ? "done ✓" : "thinking…",
                    appName: hudTarget.appName,
                    controllingComputer: hudTarget.controllingComputer,
                    recording: false,
                    targetWindowID: hudTarget.wid
                )
                OverlayHUD.shared.ensureCursorVisible(in: hudTarget.bounds)
                let holdSec: Double = isDone ? 0.75 : (hudTarget.wid != nil ? 24.0 : 4.0)
                OverlayHUD.shared.scheduleFadeOut(after: holdSec)
            }

            // 3. Smart visual settle & post-action frame capture
            let postImage: CGImage
            let postBounds: CGRect
            let postApp: String?
            let postTitle: String?
            let metrics: DiffMetrics

            if wantSettle && !aborted {
                let settled = try await CaptureEngine.shared.waitForSettle(
                    target: target,
                    beforeFP: before.fp,
                    timeoutMs: settleTimeoutMs,
                    abortCheck: { KillSwitch.shared.isAborted() }
                )
                postImage = settled.image
                postBounds = settled.bounds
                postApp = settled.appName
                postTitle = settled.title
                metrics = settled.metrics
            } else {
                let snap = try await CaptureEngine.shared.grabRawImage(target: target, forceFresh: true)
                let diff = before.fp.diff(against: snap.fp)
                postImage = snap.image
                postBounds = snap.bounds
                postApp = snap.appName
                postTitle = snap.title
                metrics = DiffMetrics(
                    changed: diff.pct > 0.12,
                    changedPct: (diff.pct * 100.0).rounded() / 100.0,
                    changedBBox: diff.bboxNorm,
                    settled: true,
                    elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
                )
            }

            var videoPath: String? = nil
            var videoFrames: Int? = nil
            if let rec = activeRec {
                if let finished = await CaptureEngine.shared.stopRecording(
                    recorder: rec.recorder,
                    target: target,
                    audio: wantAudio,
                    startWall: rec.startWall
                ) {
                    videoPath = finished.url.path
                    videoFrames = finished.frameCount
                }
            }

            // Preserve zoomed crop if keep_zoom=true and frame_id had a sub-region crop
            let hadZoom = activeVP.cropNorm.minX > 0.001 || activeVP.cropNorm.minY > 0.001
                || activeVP.cropNorm.maxX < 0.999 || activeVP.cropNorm.maxY < 0.999
            let postCropNorm = (keepZoom && hadZoom) ? activeVP.cropNorm : CGRect(x: 0, y: 0, width: 1, height: 1)
            let postZoomNums: [Double]? = (keepZoom && hadZoom)
                ? [postCropNorm.minX * 1000.0, postCropNorm.minY * 1000.0, postCropNorm.maxX * 1000.0, postCropNorm.maxY * 1000.0]
                : nil

            let markerVP = ViewportState(
                frameID: "tmp",
                target: target,
                targetBounds: postBounds,
                cropNorm: postCropNorm,
                imageWidth: postImage.width,
                imageHeight: postImage.height,
                appName: postApp,
                windowTitle: postTitle,
                createdAt: CFAbsoluteTimeGetCurrent()
            )
            let markerCoords: [(xNorm: Double, yNorm: Double, label: String)] = showMarker
                ? markersGlobal.map { item in
                    let n = markerVP.toFrameNorm(globalPoint: item.pt)
                    return (n.x, n.y, item.label)
                }
                : []

            let totalMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
            let rendered = try CaptureEngine.shared.renderFrame(
                rawImage: postImage,
                target: target,
                bounds: postBounds,
                appName: postApp,
                title: postTitle,
                zoomNorm: postZoomNums,
                markers: markerCoords,
                captureMs: totalMs
            )

            var metaObj: [String: JSONValue] = [
                "frame_id": .string(rendered.viewport.frameID),
                "background": .bool(background),
                "changed": .bool(metrics.changed),
                "changed_pct": .double(metrics.changedPct),
                "settled": .bool(metrics.settled),
                "elapsed_ms": .int(totalMs),
                "aborted": .bool(aborted || KillSwitch.shared.isAborted()),
                "image_path": .string(rendered.filePath),
                "steps": .array(outcomes.map { $0.toJSON() })
            ]
            if postZoomNums != nil {
                let c = rendered.viewport.cropNorm
                metaObj["crop_norm"] = .array([
                    .int(Int((c.minX * 1000).rounded())),
                    .int(Int((c.minY * 1000).rounded())),
                    .int(Int((c.maxX * 1000).rounded())),
                    .int(Int((c.maxY * 1000).rounded()))
                ])
            }
            if let bbox = metrics.changedBBox {
                metaObj["changed_bbox"] = .array(bbox.map { .int($0) })
            }
            if let wid = targetWID {
                metaObj["window_id"] = .int(Int(wid))
            }
            if let vp = videoPath {
                metaObj["video_path"] = .string(vp)
                metaObj["video_frames"] = .int(videoFrames ?? 0)
            }

            let inlineImg = args["inline_image"]?.boolValue ?? false
            return toolSuccess(
                meta: .object(metaObj),
                imageBase64: inlineImg ? rendered.base64 : nil,
                imageMime: inlineImg ? rendered.mimeType : nil
            )
        } catch {
            return toolError("Action failed: \(error.localizedDescription)")
        }
    }
}
