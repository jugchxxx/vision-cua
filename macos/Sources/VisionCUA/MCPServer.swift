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
        // KillSwitch event taps stay lazily created and DISABLED until an active `act` / recording runs (0.00% idle CPU).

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
        KillSwitch.shared.disarmAll()
        await CaptureEngine.shared.stopAllStreams()
        OverlayHUD.shared.hideImmediately()
        CaptureEngine.shared.cleanupSessionFiles()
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
            ClientIdentity.configure(clientInfoName: params["clientInfo"]?["name"]?.stringValue)
            let clientProto = params["protocolVersion"]?.stringValue ?? "2024-11-05"
            let supportedProto = (clientProto == "2025-03-26" || clientProto == "2024-11-05") ? clientProto : "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(supportedProto),
                "capabilities": .object([
                    "tools": .object([:])
                ]),
                "serverInfo": .object([
                    "name": .string("vision-cua"),
                    "version": .string("0.4.0")
                ]),
                "instructions": .string(
                    "Fast multimodal macOS GUI control using normalized 0..1000 coordinates. " +
                    "Prefer targeting a specific window via `window_id` or `app` (`background: true` by default — never moves the user's cursor or steals focus; `include_panels: true` by default composites the app's main window + floating NSPanels/menus without overlapping Antigravity). " +
                    "Workflow: 1) `windows` to find target window_id (including floating panels), 2) `look` (with optional `zoom: [x1,y1,x2,y2]` for 1:1 Retina or `watch_seconds` for .mp4 video+audio clips), " +
                    "3) `act` to batch multiple steps (`click`, `type`, `paste`, `key`, `scroll`, `drag`, `menu`, `focus`) + automatic visual settle and post-action screenshot in a single call. " +
                    "Pass `frame_id` from a zoomed or `screen: true` `look` into `act` (with optional `window_id`/`app`) to map 0..1000 cleanly without manual coordinate conversion. " +
                    "For foreground apps with hidesOnDeactivate NSPanels (e.g. DaVinci Resolve Fairlight), `keep_focus: true` (default when background=false or op='focus') keeps the app and its panels active across calls. " +
                    "Use `look(ocr:true, bbox?:[x1,y1,x2,y2])` for native Vision OCR text + 0..1000 bboxes without needing an image (no file written when inline_image:false; ocr_correction defaults off for short/numeric bbox strips). " +
                    "Use `act` step op `wait_until` ({changed_pct_gt|stable_ms|popup_open, timeout_ms, poll_ms}) to poll raw frames in memory (baseline = frame before previous action / batch start; timeout fails the step and skips remaining steps), and `act(crop_changed:true)` to inline only the changed region (>=60px padding, >=256x256 floor). " +
                    "Image delivery: `look` and `act` always return `image_path` (and `video_path` for clips). If your harness delivers MCP ImageContent blocks natively to the model (e.g. OpenCode Code Mode or another MCP client with image support), pass `inline_image: true` to `look`/`act` to receive the screenshot as an image content block in the same tool result and skip the read_file round-trip; otherwise inspect `image_path` with read_file. `look` defaults inline_image to true for known image-capable hosts; `act` defaults false (explicit opt-in)."
                )
            ])
            if let id = id { sendResult(id: id, result: result) }

        case "notifications/initialized":
            break

        case "notifications/cancelled":
            KillSwitch.shared.abortExternally(reason: "cancelled")
            KillSwitch.shared.disarmAll()
            OverlayHUD.shared.hideImmediately()
            await CaptureEngine.shared.stopAllStreams()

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
                    "Capture a fast screenshot or micro-video (.mp4, optional audio) of a background window (by window_id or app, even when occluded) or full screen. All coordinates are normalized 0..1000. Supports 1:1 Retina zoom/bbox crops, optional 0..1000 grid overlay, compact interactive ax_hints, and native OCR (ocr:true, optional bbox) returning text + 0..1000 bboxes without needing an image."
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
                        "include_panels": .object([
                            "type": .string("boolean"),
                            "description": .string("When targeting a window/app, composite all visible windows of that app (main window + floating NSPanels, plugin windows, popovers, context menus) without overlapping apps like Antigravity. Default true.")
                        ]),
                        "zoom": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("number")]),
                            "description": .string("Optional [x1, y1, x2, y2] in 0..1000 to crop at native 1:1 Retina resolution. Pass returned frame_id to `act` to click inside this zoom in 0..1000.")
                        ]),
                        "bbox": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("number")]),
                            "description": .string("Optional [x1, y1, x2, y2] in 0..1000 to capture/OCR only a sub-region (like zoom, but also limits OCR; with ocr:true and inline_image:false no image file is written). OCR bboxes are always returned in full-window 0..1000 coordinates.")
                        ]),
                        "ocr": .object([
                            "type": .string("boolean"),
                            "description": .string("Run native OCR on the capture (whole window or bbox) and return `ocr: [{text, bbox_norm, center, confidence}]` in full-window 0..1000 coordinates (top-left origin). Default false.")
                        ]),
                        "ocr_languages": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Optional OCR language priority list (e.g. [\"ru-RU\", \"en-US\"]). Default [\"ru-RU\", \"en-US\"] filtered to installed recognizers.")
                        ]),
                        "ocr_correction": .object([
                            "type": .string("boolean"),
                            "description": .string("Vision usesLanguageCorrection. Default auto: disabled for short/numeric bbox regions (where correction mangles digits/abbreviations), enabled for full-window OCR. Set explicitly to override.")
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
                            "description": .string("Include the capture as a base64 MCP ImageContent block in addition to image_path, so hosts that deliver MCP images natively (e.g. OpenCode Code Mode) receive the screenshot in the same tool result without a read_file round-trip. Default: true for known image-capable hosts (or VISION_CUA_INLINE_IMAGES=1), false otherwise. With ocr:true and inline_image:false no image file is written.")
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
                    "Execute a batch of GUI actions in a single call (including wait_until steps that poll screen changes/stability/popups in memory), wait for visual settle via live frame diff, and return the post-action screenshot (or .mp4 clip if record=true) with changed_bbox. Supports crop_changed to inline only the changed region. Targets a background window by default (background=true) using AX + SkyLight PID events without moving the user's cursor or stealing focus. All x/y coordinates are normalized 0..1000."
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
                            "description": .string("Optional frame_id from a previous `look` (zoomed crop OR `screen: true`). Can be combined with `window_id`/`app` so 0..1000 coordinates map in the frame_id's space while events dispatch to the target window.")
                        ]),
                        "background": .object([
                            "type": .string("boolean"),
                            "description": .string("Default true when targeting a window/app (never moves real cursor or steals focus). Set false only if foreground HID input is strictly required.")
                        ]),
                        "focus_hint": .object([
                            "type": .string("boolean"),
                            "description": .string("Send SkyLight focus-without-raise hint before background NSEvent delivery (enables Blender/Metal/Electron background clicks & drags; restores prior key focus after batch unless keep_focus=true). Default true.")
                        ]),
                        "keep_focus": .object([
                            "type": .string("boolean"),
                            "description": .string("Keep the target app focused after the batch completes instead of restoring prior key focus (prevents hidesOnDeactivate NSPanels from disappearing between calls). Defaults to true when background=false or steps contain op='focus', otherwise false.")
                        ]),
                        "include_panels": .object([
                            "type": .string("boolean"),
                            "description": .string("Composite target app's main window + floating NSPanels/menus during settle & post-action capture without overlapping apps. Default true.")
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
                                            .string("wait"), .string("wait_until"), .string("focus")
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
                                    "replace": .object(["type": .string("boolean"), "description": .string("For type: replace existing field value (guarded by AX focus role so it won't blast cmd+a into non-editable Timeline/Media Pool)")]),
                                    "force_replace": .object(["type": .string("boolean"), "description": .string("For type: bypass AX non-editable guard when replace=true on custom widgets that don't expose text role.")]),
                                    "key": .object(["type": .string("string"), "description": .string("Key or hotkey combo e.g. 'Return', 'Escape', 'cmd+k', 'numpad0'")]),
                                    "path": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("For op='menu': macOS menu bar path e.g. ['File', 'Export', 'glTF 2.0'] invoked cleanly in background via AXMenuBar.")]),
                                    "modifiers": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Optional modifier keys for click, drag, scroll, or key: ['shift', 'cmd', 'alt', 'ctrl'].")]),
                                    "ms": .object(["type": .string("integer"), "description": .string("Sleep duration for wait step")]),
                                    "changed_pct_gt": .object(["type": .string("number"), "description": .string("wait_until: return as soon as changed_pct vs the frame before the previous action (or batch start) is >= this percent (e.g. 0.5). Tiny single-digit edits can be ~0.01-0.04% — use 0.01 there (or stable_ms). Already-changed tick 0 exits immediately.")]),
                                    "stable_ms": .object(["type": .string("integer"), "description": .string("wait_until: wait until the screen has been stable (consecutive diff < stable_pct) for this many ms.")]),
                                    "stable_pct": .object(["type": .string("number"), "description": .string("wait_until with stable_ms: per-tick diff threshold in percent. Default 0.1.")]),
                                    "popup_open": .object(["type": .string("boolean"), "description": .string("wait_until: wait until a transient popup/menu is open (true) or closed (false) for the target app.")]),
                                    "timeout_ms": .object(["type": .string("integer"), "description": .string("wait_until: max wait in ms (default 3000). On timeout the step fails and remaining steps are skipped.")]),
                                    "poll_ms": .object(["type": .string("integer"), "description": .string("wait_until: polling interval in ms (default 80). Polls raw frames in memory, no JPEG/disk writes.")])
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
                        "crop_changed": .object([
                            "type": .string("boolean"),
                            "description": .string("Crop the returned image around changed_bbox with >=60px padding and >=256x256 minimum (clamped to window) to save tokens. image_path stays full-frame; crop is described by changed_crop_norm/changed_crop_path and inlined when inline_image=true. Falls back to full frame if nothing/screen-wide changed. Default false.")
                        ]),
                        "verify_steps": .object([
                            "type": .string("boolean"),
                            "description": .string("Capture a lightweight frame after each mutating step and report 0-based noop_step_indices (steps that changed <0.12% pixels). Costs ~35ms per step; default false.")
                        ]),
                        "inline_image": .object([
                            "type": .string("boolean"),
                            "description": .string("Include the post-action screenshot (or changed-region crop when crop_changed=true) as a base64 MCP ImageContent block in addition to image_path/path, so hosts that deliver MCP images natively receive it in the same tool result without a read_file round-trip. Default false for act (explicit opt-in avoids burning context in JS loops); image_path only otherwise.")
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
            if let blocked = PolicyGuard.shared.check(appName: targetApp, isWrite: true) {
                return toolError(blocked)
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
            if let win = WindowManager.shared.findWindow(windowID: wid, app: app),
               let blocked = PolicyGuard.shared.check(appName: win.appName, bundleID: win.bundleID, isWrite: true) {
                return toolError(blocked)
            }
            let res = WindowManager.shared.focusWindow(windowID: wid, app: app)
            OverlayHUD.shared.keepSessionAlive(seconds: 120.0)
            return res.ok
                ? toolSuccess(meta: .object(["ok": .bool(true), "message": .string(res.message)]))
                : toolError(res.message)

        case "move_resize":
            guard let arr = args["bounds"]?.arrayValue else {
                return toolError("Missing 'bounds': [x1, y1, x2, y2] in 0..1000")
            }
            if let win = WindowManager.shared.findWindow(windowID: wid, app: app),
               let blocked = PolicyGuard.shared.check(appName: win.appName, bundleID: win.bundleID, isWrite: true) {
                return toolError(blocked)
            }
            let nums = arr.compactMap { $0.doubleValue }
            let res = WindowManager.shared.moveResizeWindow(windowID: wid, app: app, normBounds: nums)
            OverlayHUD.shared.keepSessionAlive(seconds: 120.0)
            return res.ok
                ? toolSuccess(meta: .object(["ok": .bool(true), "message": .string(res.message)]))
                : toolError(res.message)

        default:
            let includeHidden = args["include_hidden"]?.boolValue ?? false
            let list = WindowManager.shared.listWindows(appFilter: app, includeOffscreen: includeHidden)
            OverlayHUD.shared.keepSessionAlive(seconds: 120.0)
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

    private func resolveTarget(args: JSONValue, includePanels: Bool = true) -> (target: CaptureTarget, winInfo: WindowInfo?, baseViewport: ViewportState?, error: String?) {
        let explicitWID = args["window_id"]?.intValue.map { CGWindowID($0) }
        let explicitApp = args["app"]?.stringValue
        let hasExplicitWindow = (explicitWID != nil) || (explicitApp != nil && !(explicitApp!.isEmpty))
        let explicitPanels = args["include_panels"]?.boolValue

        // 1. If frame_id is passed, inherit its exact coordinate viewport (and target unless overridden by window_id/app)!
        if let fid = args["frame_id"]?.stringValue, !fid.isEmpty {
            if let vp = CaptureEngine.shared.viewport(for: fid) {
                var baseVP = vp
                if case .window(let vpWID, _, _) = vp.target,
                   let liveVPWin = WindowManager.shared.findWindow(windowID: vpWID, app: nil) {
                    baseVP = ViewportState(
                        frameID: vp.frameID,
                        target: vp.target,
                        targetBounds: liveVPWin.bounds,
                        cropNorm: vp.cropNorm,
                        imageWidth: vp.imageWidth,
                        imageHeight: vp.imageHeight,
                        appName: liveVPWin.appName,
                        windowTitle: liveVPWin.title,
                        createdAt: vp.createdAt
                    )
                }

                // Allow combining a screen:true (or main-window) frame_id with an explicit window_id/app!
                // Keeps baseVP for pixel-exact 0..1000 -> global point mapping while targeting the requested window.
                if hasExplicitWindow {
                    guard let win = WindowManager.shared.findWindow(windowID: explicitWID, app: explicitApp) else {
                        return (.display(CGMainDisplayID()), nil, nil, "Target window not found (window_id=\(explicitWID.map(String.init) ?? "nil"), app=\(explicitApp ?? "nil")). Call `windows` to inspect open windows.")
                    }
                    let tgt = CaptureTarget.window(windowID: win.windowID, pid: win.pid, includePanels: includePanels)
                    return (tgt, win, baseVP, nil)
                }

                switch vp.target {
                case .window(let wid, let pid, let vpPanels):
                    let liveWin = WindowManager.shared.findWindow(windowID: wid, app: nil)
                    let finalPanels = explicitPanels ?? vpPanels
                    let tgt = CaptureTarget.window(windowID: wid, pid: liveWin?.pid ?? pid, includePanels: finalPanels)
                    return (tgt, liveWin, baseVP, nil)
                case .display:
                    return (vp.target, nil, baseVP, nil)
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
        if hasExplicitWindow {
            guard let win = WindowManager.shared.findWindow(windowID: explicitWID, app: explicitApp) else {
                return (.display(CGMainDisplayID()), nil, nil, "Target window not found (window_id=\(explicitWID.map(String.init) ?? "nil"), app=\(explicitApp ?? "nil")). Call `windows` to inspect open windows.")
            }
            return (.window(windowID: win.windowID, pid: win.pid, includePanels: includePanels), win, nil, nil)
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
        if case .window(let wid, _, _) = target {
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
        let includePanels = args["include_panels"]?.boolValue ?? true
        let resolved = resolveTarget(args: args, includePanels: includePanels)
        if let err = resolved.error {
            return toolError(err)
        }
        if let w = resolved.winInfo,
           let blocked = PolicyGuard.shared.check(appName: w.appName, bundleID: w.bundleID, isWrite: false) {
            return toolError(blocked)
        }

        let target = resolved.target
        let zoomNums = args["zoom"]?.arrayValue?.compactMap { $0.doubleValue }
        let bboxNums = args["bbox"]?.arrayValue?.compactMap { $0.doubleValue }
        let captureZoomNums = zoomNums ?? bboxNums
        let drawGrid = args["grid"]?.boolValue ?? false
        let drawRuler = args["ruler"]?.boolValue ?? false
        let wantAXHints = args["ax_hints"]?.boolValue ?? false
        let wantOCR = args["ocr"]?.boolValue ?? false
        let ocrLanguageReq = args["ocr_languages"]?.arrayValue?.compactMap { $0.stringValue }
        let ocrCorrectionOverride = args["ocr_correction"]?.boolValue
        let maxDim = args["max_dim"]?.intValue ?? 1440
        let watchSec = args["watch_seconds"]?.doubleValue
        let wantAudio = args["audio"]?.boolValue ?? false
        let showOverlay = args["overlay"]?.boolValue ?? true
        let isDone = args["done"]?.boolValue ?? false
        let inlineImg = args["inline_image"]?.boolValue ?? ClientIdentity.prefersInlineImages
        let persistImage = !(wantOCR && !inlineImg && watchSec == nil)

        func parseNormRect(_ nums: [Double]?) -> CGRect? {
            guard let z = nums, z.count == 4 else { return nil }
            let x1 = min(max(z[0] / 1000.0, 0.0), 0.999)
            let y1 = min(max(z[1] / 1000.0, 0.0), 0.999)
            let x2 = min(max(z[2] / 1000.0, x1 + 0.001), 1.0)
            let y2 = min(max(z[3] / 1000.0, y1 + 0.001), 1.0)
            return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
        }

        do {
            var videoPath: String? = nil
            var videoFrames: Int? = nil

            if let dur = watchSec, dur > 0 {
                let clamped = min(max(dur, 0.4), 15.0)
                if showOverlay, let w = resolved.winInfo {
                    OverlayHUD.shared.showWindowGlow(quartzBounds: w.bounds, status: wantAudio ? "recording + audio ●" : "recording ●", appName: w.appName, controllingComputer: false, recording: true, targetWindowID: w.windowID)
                }
                KillSwitch.shared.arm()
                KillSwitch.shared.reset()
                defer { KillSwitch.shared.disarm() }
                let recHandle = try await CaptureEngine.shared.startRecording(target: target, audio: wantAudio)
                let deadline = CFAbsoluteTimeGetCurrent() + clamped
                while CFAbsoluteTimeGetCurrent() < deadline {
                    if KillSwitch.shared.isAborted() {
                        OverlayHUD.shared.pulseAborted()
                        break
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if let finished = await CaptureEngine.shared.stopRecording(
                    handle: recHandle,
                    target: target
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
                let holdSec: Double = isDone ? 0.75 : (hud.wid != nil ? 120.0 : 8.0)
                OverlayHUD.shared.scheduleFadeOut(after: holdSec)
            }
            let captureMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())

            let rendered = try CaptureEngine.shared.renderFrame(
                rawImage: raw.image,
                target: target,
                bounds: raw.bounds,
                appName: raw.appName,
                title: raw.title,
                zoomNorm: captureZoomNums,
                maxDim: maxDim,
                drawGrid: drawGrid,
                drawRuler: drawRuler,
                captureMs: captureMs,
                persist: persistImage
            )

            var metaObj: [String: JSONValue] = [
                "frame_id": .string(rendered.viewport.frameID),
                "target": .string(target.cacheKey),
                "app": .string(rendered.viewport.appName ?? "Screen"),
                "image_size": .array([.int(rendered.viewport.imageWidth), .int(rendered.viewport.imageHeight)]),
                "capture_ms": .int(captureMs)
            ]
            if !rendered.filePath.isEmpty {
                metaObj["image_path"] = .string(rendered.filePath)
            }
            if wantOCR {
                do {
                    let bboxRect = parseNormRect(bboxNums)
                    let zoomRect = parseNormRect(zoomNums)
                    let ocrRegion = bboxRect ?? zoomRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
                    let pxRect = CGRect(
                        x: (ocrRegion.minX * Double(raw.image.width)).rounded(.down),
                        y: (ocrRegion.minY * Double(raw.image.height)).rounded(.down),
                        width: max(8, (ocrRegion.width * Double(raw.image.width)).rounded()),
                        height: max(8, (ocrRegion.height * Double(raw.image.height)).rounded())
                    )
                    let ocrCrop = raw.image.cropping(to: pxRect) ?? raw.image
                    // Auto: disable language correction on short/numeric bbox strips where it mangles digits/units.
                    let autoCorrection = !(bboxRect != nil && (ocrRegion.height < 0.18 || ocrRegion.width < 0.55))
                    let useCorrection = ocrCorrectionOverride ?? autoCorrection
                    let ocrRes = try VisionOCR.recognize(
                        image: ocrCrop,
                        regionNorm: ocrRegion,
                        languages: ocrLanguageReq,
                        languageCorrection: useCorrection
                    )
                    metaObj["ocr"] = .array(ocrRes.lines.map { $0.toJSON() })
                    metaObj["ocr_ms"] = .int(ocrRes.ocrMs)
                    metaObj["ocr_languages"] = .array(ocrRes.languages.map { .string($0) })
                    metaObj["ocr_correction"] = .bool(useCorrection)
                } catch {
                    metaObj["ocr_error"] = .string(error.localizedDescription)
                }
            }

            if let title = rendered.viewport.windowTitle, !title.isEmpty {
                metaObj["title"] = .string(title)
            }
            if case .window(let wid, let pid, let incPanels) = target {
                metaObj["window_id"] = .int(Int(wid))
                metaObj["pid"] = .int(Int(pid))
                metaObj["include_panels"] = .bool(incPanels)
            }
            if captureZoomNums != nil {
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
            if wantAXHints, case .window(let wid, let pid, _) = target {
                let hints = WindowManager.shared.collectCompactAXHints(pid: pid, windowID: wid, viewport: rendered.viewport)
                metaObj["ax_hints"] = .array(hints.map { $0.toJSON() })
            }

            if isDone {
                await CaptureEngine.shared.stopAllStreams()
            }

            return toolSuccess(
                meta: .object(metaObj),
                imageBase64: (inlineImg && !rendered.base64.isEmpty) ? rendered.base64 : nil,
                imageMime: (inlineImg && !rendered.base64.isEmpty) ? rendered.mimeType : nil
            )
        } catch {
            if showOverlay { OverlayHUD.shared.scheduleFadeOut(after: 1.0) }
            return toolError("Capture failed: \(error.localizedDescription). Check macOS Screen Recording permission for Antigravity.")
        }
    }

    // MARK: - act

    private func handleAct(args: JSONValue) async -> JSONValue {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let steps = args["steps"]?.arrayValue, !steps.isEmpty else {
            return toolError("Missing or empty 'steps' array")
        }

        let includePanels = args["include_panels"]?.boolValue ?? true
        let resolved = resolveTarget(args: args, includePanels: includePanels)
        if let err = resolved.error {
            return toolError(err)
        }
        if let w = resolved.winInfo,
           let blocked = PolicyGuard.shared.check(appName: w.appName, bundleID: w.bundleID, isWrite: true) {
            return toolError(blocked)
        }

        let target = resolved.target
        let isWindowTarget: Bool
        let targetPID: pid_t?
        let targetWID: CGWindowID?
        switch target {
        case .window(let wid, let pid, _):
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
        let hasFocusStep = steps.contains { $0["op"]?.stringValue?.lowercased() == "focus" }
        let explicitKeepFocus = (args["keep_focus"]?.boolValue == true)
        let keepFocus = args["keep_focus"]?.boolValue ?? (!background || hasFocusStep)
        let wantSettle = args["settle"]?.boolValue ?? true
        let settleTimeoutMs = args["settle_timeout_ms"]?.intValue ?? 1500
        let showMarker = args["show_marker"]?.boolValue ?? true
        let keepZoom = args["keep_zoom"]?.boolValue ?? false
        let wantRecord = args["record"]?.boolValue ?? false
        let wantAudio = args["audio"]?.boolValue ?? false
        let restoreCursor = args["restore_cursor"]?.boolValue ?? true
        let showOverlay = args["overlay"]?.boolValue ?? true
        let isDone = args["done"]?.boolValue ?? false
        let cropChanged = args["crop_changed"]?.boolValue ?? false
        let verifySteps = args["verify_steps"]?.boolValue ?? false
        // act deliberately defaults inline_image to false (explicit opt-in) so JS loops don't flood context.
        let inlineImg = args["inline_image"]?.boolValue ?? false
        let hasMutatingSteps = steps.contains {
            let o = $0["op"]?.stringValue?.lowercased() ?? ""
            return ["click", "drag", "scroll", "type", "paste", "key", "menu"].contains(o)
        }

        KillSwitch.shared.arm()
        KillSwitch.shared.reset()
        defer {
            KillSwitch.shared.armForegroundMouseAbort(false)
            KillSwitch.shared.disarm()
        }

        var activeRec: ActiveRecordingHandle? = nil
        do {
            // 1. Capture pre-action baseline fingerprint (fast ~15ms)
            let before = try await CaptureEngine.shared.grabRawImage(target: target, forceFresh: false)
            // wait_until baseline = frame BEFORE the previous action (or batch start), so an already-opened
            // fast popup/menu cannot slip past a wait_until entering after the click.
            var waitBaselineFP = before.fp
            let targetWindowBounds = resolved.winInfo?.bounds ?? before.bounds
            let targetAppName = resolved.winInfo?.appName ?? before.appName

            // Build active coordinate mapper (preserves screen or zoom frame_id coordinate space!)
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

            // If foreground mode (`background: false`) or explicit `keep_focus: true` targets a specific window,
            // ensure the app is activated cleanly (preserving floating NSPanels!) BEFORE posting events.
            if (!background || explicitKeepFocus), let wid = targetWID, let pid = targetPID {
                let firstIsFocus = steps.first?["op"]?.stringValue?.lowercased() == "focus"
                if !firstIsFocus {
                    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
                    let vis = WindowManager.shared.visibleFraction(windowID: wid, bounds: targetWindowBounds)
                    if frontPid != pid || (!background && vis < 0.92) {
                        _ = WindowManager.shared.focusWindow(windowID: wid, app: targetAppName)
                        try? await Task.sleep(nanoseconds: 110_000_000)
                    }
                }
            }

            let hudTarget = resolveHUDTarget(target: target, fallbackBounds: targetWindowBounds, fallbackApp: targetAppName, fullControl: !background)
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
            if wantRecord {
                activeRec = try? await CaptureEngine.shared.startRecording(target: target, audio: wantAudio)
            }

            // Save hardware cursor if foreground, and save prior frontmost process for background focus restore
            let savedCursor = (!background && restoreCursor) ? InputEngine.shared.currentCursorLocation() : nil
            let prevFront = (background && !keepFocus) ? InputEngine.shared.captureFrontmostProcess() : nil
            var usedBackgroundKeyHint = false
            var didExplicitFocus = false

            var outcomes: [StepOutcome] = []
            var markersGlobal: [(pt: CGPoint, label: String)] = []
            var lastPoint: CGPoint? = nil
            var lastRoutedTarget: (wid: CGWindowID, bounds: CGRect, layer: Int)? = nil
            var lastKeyedBackgroundWID: CGWindowID? = nil
            var aborted = false
            var stopBatch = false
            var noopStepIndices: [Int] = []
            var stepCheckFP = before.fp
            let winCenter = CGPoint(x: targetWindowBounds.midX, y: targetWindowBounds.midY)
            let totalSteps = steps.count

            // Same-PID child panel / popup menu auto-routing helpers (active when include_panels=true)
            func resolvePointerTarget(at pt: CGPoint) -> (wid: CGWindowID?, bounds: CGRect, layer: Int, focusHint: Bool, routed: Bool) {
                guard includePanels, let pid = targetPID, let wid = targetWID else {
                    return (targetWID, targetWindowBounds, 0, focusHint, false)
                }
                let hit = WindowManager.shared.topmostWindowOfPid(pid, containing: pt, fallbackWID: wid, fallbackBounds: targetWindowBounds)
                lastRoutedTarget = hit
                return (hit.wid, hit.bounds, hit.layer, focusHint && hit.layer < 100, hit.wid != wid)
            }

            func resolveKeyboardTarget() -> (wid: CGWindowID?, bounds: CGRect, layer: Int, focusHint: Bool, routed: Bool) {
                guard includePanels, let pid = targetPID, let wid = targetWID else {
                    return (targetWID, targetWindowBounds, 0, focusHint, false)
                }
                let active = WindowManager.shared.activeKeyboardWindowOfPid(pid, fallbackWID: wid, fallbackBounds: targetWindowBounds)
                if active.isPopup {
                    return (active.wid, active.bounds, active.layer, false, active.wid != wid)
                }
                if let prev = lastRoutedTarget {
                    return (prev.wid, prev.bounds, prev.layer, focusHint && prev.layer < 100, prev.wid != wid)
                }
                return (active.wid, active.bounds, active.layer, focusHint && active.layer < 100, active.wid != wid)
            }

            func annotateRouted(_ out: StepOutcome, wid: CGWindowID?, routed: Bool) -> StepOutcome {
                guard routed, let w = wid else { return out }
                let tag = "routed->wid=\(w)"
                let merged = (out.detail?.isEmpty == false) ? "\(out.detail!) (\(tag))" : tag
                return StepOutcome(op: out.op, ok: out.ok, backend: out.backend, detail: merged)
            }

            // Arm physical mouse-move takeover interrupt ONLY in foreground mode (`background: false`)
            // so the user stays 100% free to use their mouse during background batches!
            if !background {
                KillSwitch.shared.armForegroundMouseAbort(true)
            }

            // 2. Execute step batch
            for (idx, step) in steps.enumerated() {
                if KillSwitch.shared.isAborted() {
                    aborted = true
                    if showOverlay { OverlayHUD.shared.pulseAborted(reason: KillSwitch.shared.abortReason() ?? "double_esc") }
                    break
                }
                // In foreground mode, guard against misclicking into a denied/read-only frontmost app
                if !background, let front = NSWorkspace.shared.frontmostApplication,
                   let fName = front.localizedName,
                   let blocked = PolicyGuard.shared.check(appName: fName, bundleID: front.bundleIdentifier ?? "", isWrite: true) {
                    outcomes.append(StepOutcome(op: step["op"]?.stringValue ?? "step", ok: false, backend: "policy_guard", detail: blocked))
                    break
                }
                guard let op = step["op"]?.stringValue?.lowercased() else {
                    outcomes.append(StepOutcome(op: "unknown", ok: false, backend: "error", detail: "Missing 'op'"))
                    continue
                }
                let stepTag = totalSteps > 1 ? "\(idx + 1)/\(totalSteps) · " : ""
                let outcomeStartIndex = outcomes.count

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
                    let rawMethod = step["method"]?.stringValue ?? "auto"
                    let ptrTarget = resolvePointerTarget(at: pt)
                    let effMethod = (ptrTarget.layer >= 100 && rawMethod == "auto") ? "event" : rawMethod
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.updateStepStatus("\(stepTag)clicking\(wantRecord ? " ●" : "")")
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
                        windowID: ptrTarget.wid,
                        windowBounds: ptrTarget.bounds,
                        method: effMethod,
                        focusHint: ptrTarget.focusHint
                    )
                    if out.backend == "nsevent_pid" && ptrTarget.focusHint {
                        usedBackgroundKeyHint = true
                        lastKeyedBackgroundWID = ptrTarget.wid
                    } else {
                        lastKeyedBackgroundWID = nil
                    }
                    outcomes.append(annotateRouted(out, wid: ptrTarget.wid, routed: ptrTarget.routed))

                case "move":
                    guard let nx = step["x"]?.doubleValue, let ny = step["y"]?.doubleValue else {
                        outcomes.append(StepOutcome(op: "move", ok: false, backend: "error", detail: "Missing x/y"))
                        continue
                    }
                    let pt = activeVP.toGlobalPoint(normX: nx, normY: ny)
                    lastPoint = pt
                    let ptrTarget = resolvePointerTarget(at: pt)
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.glideCursor(to: pt, duration: 0.14)
                    }
                    let out = InputEngine.shared.move(at: pt, background: background, pid: targetPID, windowID: ptrTarget.wid, windowBounds: ptrTarget.bounds)
                    outcomes.append(annotateRouted(out, wid: ptrTarget.wid, routed: ptrTarget.routed))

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
                    let ptrTarget = resolvePointerTarget(at: fPt)
                    let trackHUD = showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen
                    if trackHUD {
                        let dragLabel = btn == "middle" ? "orbiting" : "dragging"
                        OverlayHUD.shared.updateStepStatus("\(stepTag)\(dragLabel)")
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
                        windowID: ptrTarget.wid,
                        windowBounds: ptrTarget.bounds,
                        focusHint: ptrTarget.focusHint,
                        onStepPoint: trackHUD ? { pt in OverlayHUD.shared.moveCursorInstant(to: pt) } : nil
                    )
                    if out.backend == "nsevent_pid" && ptrTarget.focusHint {
                        usedBackgroundKeyHint = true
                        lastKeyedBackgroundWID = ptrTarget.wid
                    }
                    outcomes.append(annotateRouted(out, wid: ptrTarget.wid, routed: ptrTarget.routed))

                case "scroll":
                    let nx = step["x"]?.doubleValue ?? 500.0
                    let ny = step["y"]?.doubleValue ?? 500.0
                    let pt = activeVP.toGlobalPoint(normX: nx, normY: ny)
                    let dx = step["dx"]?.intValue ?? 0
                    let dy = step["dy"]?.intValue ?? -5
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    let ptrTarget = resolvePointerTarget(at: pt)
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.updateStepStatus("\(stepTag)scrolling")
                        OverlayHUD.shared.glideCursor(to: pt, duration: 0.10)
                        let arrow = dy < 0 ? "↓" : (dy > 0 ? "↑" : (dx < 0 ? "←" : "→"))
                        let modPrefix = mods.isEmpty ? "" : (mods.joined(separator: "+") + "+")
                        OverlayHUD.shared.showActionToast(at: pt, text: "\(arrow) \(modPrefix)scroll", style: "key")
                    }
                    if !mods.isEmpty && ptrTarget.focusHint { usedBackgroundKeyHint = true }
                    let out = InputEngine.shared.scroll(at: pt, dx: dx, dy: dy, modifiers: mods, background: background, pid: targetPID, windowID: ptrTarget.wid, windowBounds: ptrTarget.bounds)
                    outcomes.append(annotateRouted(out, wid: ptrTarget.wid, routed: ptrTarget.routed))

                case "type":
                    guard let text = step["text"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "type", ok: false, backend: "error", detail: "Missing text"))
                        continue
                    }
                    let replace = step["replace"]?.boolValue ?? false
                    let forceReplace = step["force_replace"]?.boolValue ?? false
                    let method = step["method"]?.stringValue ?? "auto"
                    let kbTarget = resolveKeyboardTarget()
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.updateStepStatus("\(stepTag)typing")
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "⌨ \(text)", style: "type")
                    }
                    let out = InputEngine.shared.typeText(
                        text,
                        replace: replace,
                        background: background,
                        pid: targetPID,
                        windowID: kbTarget.wid,
                        windowBounds: kbTarget.bounds,
                        lastPoint: lastPoint,
                        method: method,
                        focusHint: kbTarget.focusHint,
                        forceReplace: forceReplace
                    )
                    if out.backend != "ax_selected_text" && out.backend != "ax_value" && out.backend != "ax_guard" && kbTarget.focusHint {
                        usedBackgroundKeyHint = true
                        lastKeyedBackgroundWID = kbTarget.wid
                    }
                    outcomes.append(annotateRouted(out, wid: kbTarget.wid, routed: kbTarget.routed))

                case "paste":
                    guard let text = step["text"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "paste", ok: false, backend: "error", detail: "Missing text"))
                        continue
                    }
                    let kbTarget = resolveKeyboardTarget()
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.updateStepStatus("\(stepTag)pasting")
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "📋 \(text)", style: "type")
                    }
                    if kbTarget.focusHint {
                        usedBackgroundKeyHint = true
                        lastKeyedBackgroundWID = kbTarget.wid
                    }
                    let out = InputEngine.shared.pasteText(text, background: background, pid: targetPID, windowID: kbTarget.wid, windowBounds: kbTarget.bounds, lastPoint: lastPoint, focusHint: kbTarget.focusHint)
                    outcomes.append(annotateRouted(out, wid: kbTarget.wid, routed: kbTarget.routed))

                case "key":
                    guard let keySpec = step["key"]?.stringValue else {
                        outcomes.append(StepOutcome(op: "key", ok: false, backend: "error", detail: "Missing key"))
                        continue
                    }
                    let mods = step["modifiers"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                    let kbTarget = resolveKeyboardTarget()
                    let isAlreadyKey = (kbTarget.wid != nil && kbTarget.wid == lastKeyedBackgroundWID && kbTarget.focusHint)
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        let label = mods.isEmpty ? keySpec : (mods.joined(separator: "+") + "+" + keySpec)
                        OverlayHUD.shared.updateStepStatus("\(stepTag)key \(label)")
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "⌘ \(label)", style: "key")
                    }
                    if kbTarget.focusHint {
                        usedBackgroundKeyHint = true
                        lastKeyedBackgroundWID = kbTarget.wid
                    }
                    let out = InputEngine.shared.pressKey(spec: keySpec, modifiers: mods, background: background, pid: targetPID, windowID: kbTarget.wid, windowBounds: kbTarget.bounds, lastPoint: lastPoint, focusHint: kbTarget.focusHint, alreadyKey: isAlreadyKey)
                    outcomes.append(annotateRouted(out, wid: kbTarget.wid, routed: kbTarget.routed))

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
                    lastKeyedBackgroundWID = nil
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        let label = path.joined(separator: " › ")
                        OverlayHUD.shared.updateStepStatus("\(stepTag)menu")
                        OverlayHUD.shared.showActionToast(at: lastPoint ?? winCenter, text: "☰ \(label)", style: "key")
                    }
                    let res = WindowManager.shared.invokeMenuBar(pid: pid, path: path)
                    outcomes.append(StepOutcome(op: "menu", ok: res.ok, backend: "ax_menu", detail: res.detail))

                case "wait":
                    let ms = min(max(step["ms"]?.intValue ?? 250, 10), 10_000)
                    if ms >= 150 { lastKeyedBackgroundWID = nil }
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    outcomes.append(StepOutcome(op: "wait", ok: true, backend: "sleep", detail: "\(ms)ms"))

                case "wait_until":
                    let timeoutMs = min(max(step["timeout_ms"]?.intValue ?? 3000, 50), 30_000)
                    let pollMs = min(max(step["poll_ms"]?.intValue ?? 80, 30), 500)
                    let changedThreshold = step["changed_pct_gt"]?.doubleValue
                    let stableMs = step["stable_ms"]?.intValue
                    let stablePct = step["stable_pct"]?.doubleValue ?? 0.1
                    let popupWanted = step["popup_open"]?.boolValue
                    if changedThreshold == nil && stableMs == nil && popupWanted == nil {
                        outcomes.append(StepOutcome(op: "wait_until", ok: false, backend: "error", detail: "wait_until requires changed_pct_gt, stable_ms, or popup_open"))
                        stopBatch = true
                        break
                    }
                    if showOverlay && OverlayHUD.shared.isTargetVisibleOnScreen {
                        OverlayHUD.shared.updateStepStatus("\(stepTag)waiting…")
                    }
                    let wStart = CFAbsoluteTimeGetCurrent()
                    let wDeadline = wStart + Double(timeoutMs) / 1000.0
                    var matched = false
                    var timedOut = false
                    var captureFailed = false
                    var lastPct = 0.0
                    var lastFrameFP: FrameFingerprint? = nil
                    var stablePrevFP: FrameFingerprint? = nil
                    var stableSince: CFAbsoluteTime? = nil

                    while true {
                        if KillSwitch.shared.isAborted() { break }
                        let snap: (image: CGImage, fp: FrameFingerprint, bounds: CGRect, appName: String?, title: String?)
                        do {
                            snap = try await CaptureEngine.shared.grabRawImage(target: target, forceFresh: true)
                        } catch {
                            captureFailed = true
                            break
                        }
                        let fp = snap.fp
                        lastFrameFP = fp
                        let now = CFAbsoluteTimeGetCurrent()
                        var condOK = true

                        // Baseline is the frame BEFORE the previous action (or batch start), so an already-opened
                        // fast popup/menu matches immediately at tick 0 instead of hanging until timeout.
                        if let thr = changedThreshold {
                            let d = waitBaselineFP.diff(against: fp)
                            lastPct = d.pct
                            if d.pct < thr { condOK = false }
                        }
                        if let pWant = popupWanted {
                            let pop = targetPID.flatMap { WindowManager.shared.activePopupWindowOfPid($0) }
                            if (pop != nil) != pWant { condOK = false }
                        }
                        if let stMs = stableMs {
                            if let p = stablePrevFP {
                                let d = p.diff(against: fp).pct
                                if d <= stablePct {
                                    if stableSince == nil { stableSince = now }
                                } else {
                                    stableSince = now
                                }
                            } else {
                                stableSince = now
                            }
                            stablePrevFP = fp
                            if let s = stableSince, (now - s) * 1000.0 < Double(stMs) { condOK = false }
                        }

                        if condOK { matched = true; break }
                        if CFAbsoluteTimeGetCurrent() >= wDeadline { timedOut = true; break }
                        try? await Task.sleep(nanoseconds: UInt64(pollMs) * 1_000_000)
                    }
                    let waited = Int(((CFAbsoluteTimeGetCurrent() - wStart) * 1000.0).rounded())
                    if matched {
                        // Refresh baseline to this wait's final frame so the NEXT wait_until measures the next action.
                        if let fp = lastFrameFP { waitBaselineFP = fp }
                        var details: [String] = ["waited=\(waited)ms"]
                        if changedThreshold != nil { details.append("changed_pct=\(String(format: "%.2f", lastPct))") }
                        if stableMs != nil { details.append("stable_ms=\(stableMs!)") }
                        if let pw = popupWanted { details.append("popup_open=\(pw)") }
                        outcomes.append(StepOutcome(op: "wait_until", ok: true, backend: "wait_until", detail: details.joined(separator: " ")))
                    } else {
                        stopBatch = true
                        let reason = captureFailed ? "capture_failed" : (timedOut ? "timeout" : "aborted")
                        outcomes.append(StepOutcome(op: "wait_until", ok: false, backend: "wait_until", detail: "\(reason) after \(waited)ms (last changed_pct=\(String(format: "%.2f", lastPct)))"))
                    }

                case "focus":
                    didExplicitFocus = true
                    lastKeyedBackgroundWID = nil
                    let res = WindowManager.shared.focusWindow(windowID: targetWID, app: targetAppName)
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    outcomes.append(StepOutcome(op: "focus", ok: res.ok, backend: "workspace", detail: res.message))

                default:
                    outcomes.append(StepOutcome(op: op, ok: false, backend: "error", detail: "Unsupported op"))
                }

                if stopBatch { break }

                // Adaptive inter-step breathing room:
                // - Consecutive rapid keys (Right/BackSpace sequences): 14ms (5x faster 100-step EQ edits!)
                // - After a click: 45ms so newly opened Qt QMenu/QComboBox popups register in CGWindowList before next hit-test
                // - Default: 32ms
                if idx + 1 < steps.count && op != "wait" {
                    let nextOp = steps[idx + 1]["op"]?.stringValue?.lowercased() ?? ""
                    let pauseNs: UInt64
                    if op == "key" && nextOp == "key" {
                        pauseNs = 14_000_000
                    } else if op == "click" {
                        pauseNs = 45_000_000
                    } else {
                        pauseNs = 32_000_000
                    }
                    try? await Task.sleep(nanoseconds: pauseNs)
                }

                // Optional per-step no-op verification (explicit flag; costs one raw capture per mutating step).
                if verifySteps, op != "wait", op != "wait_until", op != "move", op != "focus",
                   outcomeStartIndex < outcomes.count,
                   outcomes[outcomeStartIndex].ok,
                   !["wait", "wait_until", "move", "focus"].contains(op) {
                    try? await Task.sleep(nanoseconds: 55_000_000)
                    if let snap = try? await CaptureEngine.shared.grabRawImage(target: target, forceFresh: true) {
                        let d = stepCheckFP.diff(against: snap.fp)
                        if d.pct < 0.12 {
                            noopStepIndices.append(idx)
                        }
                        stepCheckFP = snap.fp
                    }
                }
            }

            KillSwitch.shared.armForegroundMouseAbort(false)
            let abortReason = KillSwitch.shared.abortReason()
            let wasAborted = aborted || KillSwitch.shared.isAborted()

            // If user took over the physical mouse (`mouse_move`), do NOT yank the cursor back!
            if let cursor = savedCursor, abortReason != "mouse_move" {
                InputEngine.shared.restoreCursor(to: cursor)
            }

            if showOverlay && !wasAborted {
                OverlayHUD.shared.updateStepStatus(isDone ? "done ✓" : "thinking…", recording: false)
                OverlayHUD.shared.ensureCursorVisible(in: hudTarget.bounds)
                let holdSec: Double = isDone ? 0.75 : (hudTarget.wid != nil ? 120.0 : 8.0)
                OverlayHUD.shared.scheduleFadeOut(after: holdSec)
            }

            // 3. Smart visual settle & post-action frame capture BEFORE restoring focus!
            // Capturing BEFORE `makeKeyWithoutRaise(prevFront)` ensures Qt QComboBox / QMenu popups
            // stay open in the post-action screenshot instead of collapsing when key focus returns to Antigravity!
            let postImage: CGImage
            let postBounds: CGRect
            let postApp: String?
            let postTitle: String?
            let metrics: DiffMetrics

            if wantSettle && !wasAborted {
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
                    changed: diff.pct > 0.005,
                    changedPct: (diff.pct * 100.0).rounded() / 100.0,
                    changedBBox: diff.bboxNorm,
                    settled: true,
                    elapsedMs: Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
                )
            }

            // Detect if a transient popup menu / dropdown (`layer 100..105`, e.g. QMenu / QComboBox) is currently open.
            // If so, keep key focus on the target app so the popup stays alive for the agent's next `act` call!
            let openPopup = targetPID.flatMap { WindowManager.shared.activePopupWindowOfPid($0) }

            // Restore user's previous key focus cleanly ONLY when:
            // - background SkyLight key hint was used, AND
            // - neither `keep_focus` nor an explicit `op: "focus"` step ran, AND
            // - NO transient popup menu (`QMenu`/`QComboBox`) is currently open!
            if usedBackgroundKeyHint && !keepFocus && !didExplicitFocus && openPopup == nil,
               let prev = prevFront, let tPid = targetPID, prev.pid != tPid, prev.windowID != 0 {
                usleep(45_000)
                _ = SkyLightBridge.shared.makeKeyWithoutRaise(pid: prev.pid, windowID: prev.windowID)
            }

            var videoPath: String? = nil
            var videoFrames: Int? = nil
            if let rec = activeRec {
                activeRec = nil
                if let finished = await CaptureEngine.shared.stopRecording(
                    handle: rec,
                    target: target
                ) {
                    videoPath = finished.url.path
                    videoFrames = finished.frameCount
                }
            }

            // Preserve zoomed crop if keep_zoom=true, frame_id had a sub-region crop, and coordinate spaces match
            let sameFrameSpace = abs(activeVP.targetBounds.minX - postBounds.minX) < 2.0
                && abs(activeVP.targetBounds.minY - postBounds.minY) < 2.0
                && abs(activeVP.targetBounds.width - postBounds.width) < 2.0
                && abs(activeVP.targetBounds.height - postBounds.height) < 2.0
            let hadZoom = sameFrameSpace && (activeVP.cropNorm.minX > 0.001 || activeVP.cropNorm.minY > 0.001
                || activeVP.cropNorm.maxX < 0.999 || activeVP.cropNorm.maxY < 0.999)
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

            if isDone {
                await CaptureEngine.shared.stopAllStreams()
            }

            var metaObj: [String: JSONValue] = [
                "frame_id": .string(rendered.viewport.frameID),
                "background": .bool(background),
                "changed": .bool(metrics.changed),
                "changed_pct": .double(metrics.changedPct),
                "settled": .bool(metrics.settled),
                "elapsed_ms": .int(totalMs),
                "aborted": .bool(wasAborted),
                "image_path": .string(rendered.filePath),
                "steps": .array(outcomes.map { $0.toJSON() })
            ]
            if let reason = abortReason, wasAborted {
                metaObj["abort_reason"] = .string(reason)
            }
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
            if let pop = openPopup {
                metaObj["popup_open"] = .bool(true)
                metaObj["popup_window_id"] = .int(Int(pop.wid))
            }
            if let vp = videoPath {
                metaObj["video_path"] = .string(vp)
                metaObj["video_frames"] = .int(videoFrames ?? 0)
            }
            if verifySteps && !noopStepIndices.isEmpty {
                metaObj["noop_step_indices"] = .array(noopStepIndices.map { .int($0) })
            }
            // Never auto-grab foreground focus; only hint that a background no-op batch may need an explicit retry.
            if !metrics.changed && !wasAborted && background && hasMutatingSteps {
                metaObj["suggestion"] = .string("retry_foreground")
            }

            var inlineB64: String? = inlineImg ? rendered.base64 : nil
            var inlineMime: String? = inlineImg ? rendered.mimeType : nil
            if inlineImg { metaObj["image_kind"] = .string("full") }

            // Optional changed-region crop: >=60px padding, >=256x256 floor, clamped to the frame.
            if cropChanged, !wasAborted, let bbox = metrics.changedBBox, bbox.count == 4 {
                let fullScale = min(1.0, 1440.0 / Double(max(postImage.width, postImage.height, 1)))
                let fullOutW = max(16.0, Double(postImage.width) * fullScale)
                let fullOutH = max(16.0, Double(postImage.height) * fullScale)
                var x1 = Double(bbox[0]) / 1000.0 * fullOutW
                var y1 = Double(bbox[1]) / 1000.0 * fullOutH
                var x2 = Double(bbox[2]) / 1000.0 * fullOutW
                var y2 = Double(bbox[3]) / 1000.0 * fullOutH
                let pad = 60.0
                let minSize = 256.0
                x1 -= pad; y1 -= pad; x2 += pad; y2 += pad
                if x2 - x1 < minSize {
                    let mid = (x1 + x2) / 2.0
                    x1 = mid - minSize / 2.0; x2 = mid + minSize / 2.0
                }
                if y2 - y1 < minSize {
                    let mid = (y1 + y2) / 2.0
                    y1 = mid - minSize / 2.0; y2 = mid + minSize / 2.0
                }
                if x1 < 0 { x2 += -x1; x1 = 0 }
                if y1 < 0 { y2 += -y1; y1 = 0 }
                if x2 > fullOutW { x1 -= (x2 - fullOutW); x2 = fullOutW }
                if y2 > fullOutH { y1 -= (y2 - fullOutH); y2 = fullOutH }
                x1 = max(0, x1); y1 = max(0, y1)
                x2 = min(fullOutW, x2); y2 = min(fullOutH, y2)
                let areaFrac = ((x2 - x1) * (y2 - y1)) / max(1.0, fullOutW * fullOutH)
                if (x2 - x1) >= 64, (y2 - y1) >= 64, areaFrac < 0.92 {
                    let cropNorm4: [Double] = [
                        x1 / fullOutW * 1000.0,
                        y1 / fullOutH * 1000.0,
                        x2 / fullOutW * 1000.0,
                        y2 / fullOutH * 1000.0
                    ]
                    if let cropped = try? CaptureEngine.shared.renderFrame(
                        rawImage: postImage,
                        target: target,
                        bounds: postBounds,
                        appName: postApp,
                        title: postTitle,
                        zoomNorm: cropNorm4,
                        maxDim: 1440,
                        drawGrid: false,
                        drawRuler: false,
                        markers: [],
                        captureMs: totalMs
                    ) {
                        metaObj["changed_crop_norm"] = .array(cropNorm4.map { .int(Int($0.rounded())) })
                        metaObj["changed_crop_path"] = .string(cropped.filePath)
                        metaObj["changed_crop_size"] = .array([.int(cropped.viewport.imageWidth), .int(cropped.viewport.imageHeight)])
                        if inlineImg {
                            inlineB64 = cropped.base64
                            inlineMime = cropped.mimeType
                            metaObj["image_kind"] = .string("changed_crop")
                        }
                    }
                }
            }

            return toolSuccess(
                meta: .object(metaObj),
                imageBase64: inlineB64,
                imageMime: inlineMime
            )
        } catch {
            if let rec = activeRec {
                activeRec = nil
                _ = await CaptureEngine.shared.stopRecording(handle: rec, target: target)
            }
            if showOverlay { OverlayHUD.shared.scheduleFadeOut(after: 1.0) }
            return toolError("Action failed: \(error.localizedDescription)")
        }
    }
}
