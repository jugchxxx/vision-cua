using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace VisionCUA
{
    internal sealed class MCPServer
    {
        private readonly object _writeLock = new object();
        private readonly Stream _stdout = Console.OpenStandardOutput();

        public async Task RunAsync()
        {
            using var reader = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8);
            while (true)
            {
                string? line = await reader.ReadLineAsync();
                if (line == null) break;
                line = line.Trim();
                if (line.Length == 0) continue;

                try
                {
                    var req = JsonNode.Parse(line)?.AsObject();
                    if (req != null) await HandleMessageAsync(req);
                }
                catch { }
            }
        }

        private void Send(JsonObject obj)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(obj.ToJsonString() + "\n");
            lock (_writeLock)
            {
                _stdout.Write(bytes, 0, bytes.Length);
                _stdout.Flush();
            }
        }

        private void SendResult(JsonNode id, JsonNode result) =>
            Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id.DeepClone(), ["result"] = result });

        private void SendError(JsonNode id, int code, string message) =>
            Send(new JsonObject
            {
                ["jsonrpc"] = "2.0",
                ["id"] = id.DeepClone(),
                ["error"] = new JsonObject { ["code"] = code, ["message"] = message }
            });

        private async Task HandleMessageAsync(JsonObject req)
        {
            string? method = req["method"]?.GetValue<string>();
            if (string.IsNullOrEmpty(method)) return;
            JsonNode? id = req["id"];
            JsonObject argsObj = req["params"] as JsonObject ?? new JsonObject();

            switch (method)
            {
                case "initialize":
                {
                    string clientProto = argsObj["protocolVersion"]?.GetValue<string>() ?? "2024-11-05";
                    string proto = (clientProto == "2025-03-26" || clientProto == "2024-11-05") ? clientProto : "2024-11-05";
                    var result = new JsonObject
                    {
                        ["protocolVersion"] = proto,
                        ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                        ["serverInfo"] = new JsonObject { ["name"] = "vision-cua", ["version"] = "0.2.6" },
                        ["instructions"] =
                            "Fast multimodal Windows GUI control using normalized 0..1000 coordinates. " +
                            "Prefer targeting a specific background window via `window_id` or `app` (`background: true` by default — never moves the user's cursor or steals focus). " +
                            "Workflow: 1) `windows` to find target window_id, 2) `look` (with optional `ruler: true`, `zoom: [x1,y1,x2,y2]`, or `watch_seconds`), " +
                            "3) `act` to batch multiple steps (`click`, `move`, `drag`, `scroll`, `type`, `paste`, `key`, `menu`, `wait`, `focus`) + visual settle in a single call. " +
                            "Pass `done: true` on the final call to fade out the continuous Google HUD."
                    };
                    if (id != null) SendResult(id, result);
                    break;
                }

                case "notifications/initialized":
                case "notifications/cancelled":
                    break;

                case "ping":
                    if (id != null) SendResult(id, new JsonObject());
                    break;

                case "tools/list":
                    if (id != null) SendResult(id, new JsonObject { ["tools"] = BuildToolDefinitions() });
                    break;

                case "tools/call":
                    if (id == null) return;
                    string? toolName = argsObj["name"]?.GetValue<string>();
                    if (string.IsNullOrEmpty(toolName)) { SendError(id, -32602, "Missing tool name"); return; }
                    var toolArgs = argsObj["arguments"] as JsonObject ?? new JsonObject();
                    var res = await DispatchToolAsync(toolName, toolArgs);
                    SendResult(id, res);
                    break;

                default:
                    if (id != null) SendError(id, -32601, $"Method not found: {method}");
                    break;
            }
        }

        private static JsonArray BuildToolDefinitions()
        {
            return new JsonArray
            {
                // 1. windows
                new JsonObject
                {
                    ["name"] = "windows",
                    ["description"] = "List open Windows apps and windows (returns window_id, pid, app, title, bounds_norm in 0..1000, frontmost) or launch/focus/move_resize a window.",
                    ["inputSchema"] = new JsonObject
                    {
                        ["type"] = "object",
                        ["properties"] = new JsonObject
                        {
                            ["action"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("list", "launch", "focus", "move_resize"), ["description"] = "Default 'list'." },
                            ["app"] = new JsonObject { ["type"] = "string", ["description"] = "App process name, executable path, or window title substring." },
                            ["window_id"] = new JsonObject { ["type"] = "integer", ["description"] = "Exact HWND window_id for focus or move_resize." },
                            ["background"] = new JsonObject { ["type"] = "boolean", ["description"] = "For 'launch': default true." },
                            ["bounds"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" }, ["description"] = "For 'move_resize': [x1, y1, x2, y2] in 0..1000 screen coordinates." },
                            ["include_hidden"] = new JsonObject { ["type"] = "boolean", ["description"] = "For 'list': include hidden/minimized/cloaked windows. Default false." }
                        }
                    }
                },

                // 2. look
                new JsonObject
                {
                    ["name"] = "look",
                    ["description"] = "Capture a fast screenshot or H.264 .mp4 micro-video of a background window (even when occluded) or full primary screen. Coordinates are normalized 0..1000.",
                    ["inputSchema"] = new JsonObject
                    {
                        ["type"] = "object",
                        ["properties"] = new JsonObject
                        {
                            ["window_id"] = new JsonObject { ["type"] = "integer", ["description"] = "Target window_id (HWND)." },
                            ["app"] = new JsonObject { ["type"] = "string", ["description"] = "Target process name or window title substring." },
                            ["screen"] = new JsonObject { ["type"] = "boolean", ["description"] = "Set true to capture full primary display." },
                            ["zoom"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" }, ["description"] = "Optional [x1, y1, x2, y2] in 0..1000 for 1:1 native-res crop." },
                            ["grid"] = new JsonObject { ["type"] = "boolean", ["description"] = "Overlay full 100..900 coordinate grid. Default false." },
                            ["ruler"] = new JsonObject { ["type"] = "boolean", ["description"] = "Overlay subtle edge-only 0..1000 tick marks (never covers center UI). Default false." },
                            ["ax_hints"] = new JsonObject { ["type"] = "boolean", ["description"] = "Include compact UI Automation interactive controls with 0..1000 centers. Default false." },
                            ["watch_seconds"] = new JsonObject { ["type"] = "number", ["description"] = "Record an H.264 .mp4 micro-video clip (0.5..15s)." },
                            ["audio"] = new JsonObject { ["type"] = "boolean", ["description"] = "Reserved for audio capture compatibility." },
                            ["max_dim"] = new JsonObject { ["type"] = "integer", ["description"] = "Max long-edge pixels (default 1440)." },
                            ["inline_image"] = new JsonObject { ["type"] = "boolean", ["description"] = "Include base64 MCP ImageContent. Default false." },
                            ["overlay"] = new JsonObject { ["type"] = "boolean", ["description"] = "Show inner-window Google light HUD (invisible to captures). Default true." },
                            ["done"] = new JsonObject { ["type"] = "boolean", ["description"] = "Set true on final call to fade out HUD immediately. Default false." }
                        }
                    }
                },

                // 3. act
                new JsonObject
                {
                    ["name"] = "act",
                    ["description"] = "Execute a batch of GUI actions in one call, wait for live visual settle, and return the post-action screenshot (or .mp4 clip if record=true). Targets a background window by default (background=true) via UIA + Win32 PostMessage without moving the user's cursor.",
                    ["inputSchema"] = new JsonObject
                    {
                        ["type"] = "object",
                        ["required"] = new JsonArray("steps"),
                        ["properties"] = new JsonObject
                        {
                            ["window_id"] = new JsonObject { ["type"] = "integer" },
                            ["app"] = new JsonObject { ["type"] = "string" },
                            ["frame_id"] = new JsonObject { ["type"] = "string" },
                            ["screen"] = new JsonObject { ["type"] = "boolean" },
                            ["background"] = new JsonObject { ["type"] = "boolean", ["description"] = "Default true when targeting a window/app." },
                            ["focus_hint"] = new JsonObject { ["type"] = "boolean" },
                            ["steps"] = new JsonObject
                            {
                                ["type"] = "array",
                                ["items"] = new JsonObject
                                {
                                    ["type"] = "object",
                                    ["required"] = new JsonArray("op"),
                                    ["properties"] = new JsonObject
                                    {
                                        ["op"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("click", "move", "drag", "scroll", "type", "paste", "key", "menu", "wait", "focus") },
                                        ["x"] = new JsonObject { ["type"] = "number" },
                                        ["y"] = new JsonObject { ["type"] = "number" },
                                        ["button"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("left", "right", "middle") },
                                        ["count"] = new JsonObject { ["type"] = "integer" },
                                        ["method"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("auto", "ax", "event") },
                                        ["from"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" } },
                                        ["to"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" } },
                                        ["duration_ms"] = new JsonObject { ["type"] = "integer" },
                                        ["dx"] = new JsonObject { ["type"] = "integer" },
                                        ["dy"] = new JsonObject { ["type"] = "integer" },
                                        ["text"] = new JsonObject { ["type"] = "string" },
                                        ["replace"] = new JsonObject { ["type"] = "boolean" },
                                        ["key"] = new JsonObject { ["type"] = "string" },
                                        ["path"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" } },
                                        ["modifiers"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" } },
                                        ["ms"] = new JsonObject { ["type"] = "integer" }
                                    }
                                }
                            },
                            ["settle"] = new JsonObject { ["type"] = "boolean" },
                            ["settle_timeout_ms"] = new JsonObject { ["type"] = "integer" },
                            ["show_marker"] = new JsonObject { ["type"] = "boolean" },
                            ["keep_zoom"] = new JsonObject { ["type"] = "boolean" },
                            ["record"] = new JsonObject { ["type"] = "boolean" },
                            ["audio"] = new JsonObject { ["type"] = "boolean" },
                            ["restore_cursor"] = new JsonObject { ["type"] = "boolean" },
                            ["inline_image"] = new JsonObject { ["type"] = "boolean" },
                            ["overlay"] = new JsonObject { ["type"] = "boolean" },
                            ["done"] = new JsonObject { ["type"] = "boolean" }
                        }
                    }
                }
            };
        }

        private static JsonObject ToolError(string message) => new JsonObject
        {
            ["isError"] = true,
            ["content"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = message })
        };

        private static JsonObject ToolSuccess(JsonObject meta, string? imageBase64 = null, string? imageMime = null)
        {
            var content = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = meta.ToJsonString() });
            if (imageBase64 != null && imageMime != null)
            {
                content.Add(new JsonObject { ["type"] = "image", ["data"] = imageBase64, ["mimeType"] = imageMime });
            }
            return new JsonObject { ["content"] = content };
        }

        private async Task<JsonObject> DispatchToolAsync(string name, JsonObject args) => name switch
        {
            "windows" => HandleWindows(args),
            "look" => await HandleLookAsync(args),
            "act" => await HandleActAsync(args),
            _ => ToolError($"Unknown tool: {name}")
        };

        private static bool GetBool(JsonObject obj, string key, bool fallback) =>
            obj[key]?.GetValue<bool>() ?? fallback;

        private static int GetInt(JsonObject obj, string key, int fallback) =>
            obj[key] != null ? (int)Math.Round(obj[key]!.GetValue<double>()) : fallback;

        private static long? GetLongOpt(JsonObject obj, string key) =>
            obj[key] != null ? (long)Math.Round(obj[key]!.GetValue<double>()) : null;

        private static double? GetDoubleOpt(JsonObject obj, string key) =>
            obj[key]?.GetValue<double>();

        private static string? GetStringOpt(JsonObject obj, string key) =>
            obj[key]?.GetValue<string>();

        private static double[]? GetDoubleArray(JsonObject obj, string key)
        {
            if (obj[key] is not JsonArray arr) return null;
            return arr.Where(n => n != null).Select(n => n!.GetValue<double>()).ToArray();
        }

        private static string[] GetStringArray(JsonObject obj, string key)
        {
            if (obj[key] is not JsonArray arr) return Array.Empty<string>();
            return arr.Where(n => n != null).Select(n => n!.GetValue<string>()).ToArray();
        }

        private JsonObject HandleWindows(JsonObject args)
        {
            string action = GetStringOpt(args, "action") ?? "list";
            string? app = GetStringOpt(args, "app");
            long? wid = GetLongOpt(args, "window_id");

            switch (action)
            {
                case "launch":
                {
                    if (string.IsNullOrWhiteSpace(app)) return ToolError("Missing 'app' parameter for launch");
                    bool bg = GetBool(args, "background", true);
                    var (ok, msg, pid) = WindowManager.Shared.LaunchApp(app, bg);
                    if (!ok) return ToolError(msg);

                    var wins = new List<WindowInfo>();
                    for (int i = 0; i < 15; i++)
                    {
                        Thread.Sleep(80);
                        if (pid.HasValue)
                            wins = WindowManager.Shared.ListWindows(null, includeOffscreen: true).Where(w => w.Pid == pid.Value).ToList();
                        if (wins.Count == 0)
                            wins = WindowManager.Shared.ListWindows(app, includeOffscreen: false);
                        if (wins.Count > 0) break;
                    }
                    var arr = new JsonArray();
                    foreach (var w in wins) arr.Add(w.ToJson());
                    return ToolSuccess(new JsonObject
                    {
                        ["ok"] = true,
                        ["message"] = msg,
                        ["pid"] = pid.HasValue ? JsonValue.Create(pid.Value) : null,
                        ["background"] = bg,
                        ["windows"] = arr
                    });
                }

                case "focus":
                {
                    var (ok, msg) = WindowManager.Shared.FocusWindow(wid, app);
                    return ok ? ToolSuccess(new JsonObject { ["ok"] = true, ["message"] = msg }) : ToolError(msg);
                }

                case "move_resize":
                {
                    var bounds = GetDoubleArray(args, "bounds");
                    if (bounds == null) return ToolError("Missing 'bounds': [x1, y1, x2, y2] in 0..1000");
                    var (ok, msg) = WindowManager.Shared.MoveResizeWindow(wid, app, bounds);
                    return ok ? ToolSuccess(new JsonObject { ["ok"] = true, ["message"] = msg }) : ToolError(msg);
                }

                default:
                {
                    bool includeHidden = GetBool(args, "include_hidden", false);
                    var list = WindowManager.Shared.ListWindows(app, includeOffscreen: includeHidden);
                    var screen = WindowManager.Shared.PrimaryDisplayBounds();
                    var arr = new JsonArray();
                    foreach (var w in list) arr.Add(w.ToJson());
                    return ToolSuccess(new JsonObject
                    {
                        ["platform"] = "windows",
                        ["screen_logical_px"] = new JsonArray(screen.Width, screen.Height),
                        ["count"] = list.Count,
                        ["windows"] = arr
                    });
                }
            }
        }

        private (CaptureTarget target, WindowInfo? winInfo, ViewportState? baseVp, string? error) ResolveTarget(JsonObject args)
        {
            string? fid = GetStringOpt(args, "frame_id");
            if (!string.IsNullOrEmpty(fid))
            {
                var vp = CaptureEngine.Shared.GetViewport(fid);
                if (vp == null) return (CaptureTarget.ForPrimaryDisplay(), null, null, $"Unknown or expired frame_id: {fid}");
                if (!vp.Target.IsDisplay)
                {
                    var live = WindowManager.Shared.FindWindow(vp.Target.Hwnd.ToInt64(), null);
                    var refreshed = new ViewportState
                    {
                        FrameID = vp.FrameID,
                        Target = vp.Target,
                        TargetBounds = live?.Bounds ?? vp.TargetBounds,
                        CropNorm = vp.CropNorm,
                        ImageWidth = vp.ImageWidth,
                        ImageHeight = vp.ImageHeight,
                        AppName = live?.AppName ?? vp.AppName,
                        WindowTitle = live?.Title ?? vp.WindowTitle
                    };
                    return (vp.Target, live, refreshed, null);
                }
                return (vp.Target, null, vp, null);
            }

            if (GetBool(args, "screen", false))
                return (CaptureTarget.ForPrimaryDisplay(), null, null, null);

            long? wid = GetLongOpt(args, "window_id");
            string? app = GetStringOpt(args, "app");
            if (wid.HasValue || !string.IsNullOrWhiteSpace(app))
            {
                var win = WindowManager.Shared.FindWindow(wid, app);
                if (win == null)
                    return (CaptureTarget.ForPrimaryDisplay(), null, null, $"Target window not found (window_id={wid}, app={app}). Call `windows` to inspect open windows.");
                return (CaptureTarget.ForWindow(new IntPtr(win.WindowID), win.Pid), win, null, null);
            }

            return (CaptureTarget.ForPrimaryDisplay(), null, null, null);
        }

        private static (Rectangle bounds, IntPtr hwnd, string? appName, bool controllingComputer) ResolveHudTarget(
            CaptureTarget target, Rectangle fallbackBounds, string? fallbackApp, bool fullControl)
        {
            if (!target.IsDisplay)
                return (fallbackBounds, target.Hwnd, fallbackApp, false);
            return (fallbackBounds, IntPtr.Zero, null, true);
        }

        private async Task<JsonObject> HandleLookAsync(JsonObject args)
        {
            var sw = Stopwatch.StartNew();
            var (target, winInfo, _, err) = ResolveTarget(args);
            if (err != null) return ToolError(err);

            var zoomNums = GetDoubleArray(args, "zoom");
            bool drawGrid = GetBool(args, "grid", false);
            bool drawRuler = GetBool(args, "ruler", false);
            bool wantAX = GetBool(args, "ax_hints", false);
            int maxDim = GetInt(args, "max_dim", 1440);
            double? watchSec = GetDoubleOpt(args, "watch_seconds");
            bool showOverlay = GetBool(args, "overlay", true);
            bool isDone = GetBool(args, "done", false);

            try
            {
                string? videoPath = null;
                int? videoFrames = null;

                if (watchSec.HasValue && watchSec.Value > 0)
                {
                    double clamped = Math.Clamp(watchSec.Value, 0.4, 15.0);
                    if (showOverlay && winInfo != null)
                    {
                        OverlayHUD.Shared.ShowWindowGlow(winInfo.Bounds, "recording ●", winInfo.AppName, false, true, new IntPtr(winInfo.WindowID));
                    }
                    KillSwitch.Shared.EnsureStarted();
                    KillSwitch.Shared.Reset();
                    using var rec = new MicroVideoRecorder(target, CaptureEngine.Shared.NextClipPath());
                    rec.Start();
                    long deadline = Environment.TickCount64 + (long)(clamped * 1000);
                    while (Environment.TickCount64 < deadline)
                    {
                        if (KillSwitch.Shared.IsAborted()) { OverlayHUD.Shared.PulseAborted(); break; }
                        await Task.Delay(50);
                    }
                    var fin = await rec.StopAndEncodeAsync();
                    if (fin.HasValue) { videoPath = fin.Value.path; videoFrames = fin.Value.frames; }
                }

                var raw = CaptureEngine.Shared.GrabRawImage(target);
                using (raw.image)
                {
                    if (showOverlay)
                    {
                        var hud = ResolveHudTarget(target, raw.bounds, raw.appName, false);
                        OverlayHUD.Shared.ShowWindowGlow(hud.bounds, isDone ? "done ✓" : (zoomNums != null ? "zoomed · thinking…" : "thinking…"), hud.appName, hud.controllingComputer, false, hud.hwnd);
                        OverlayHUD.Shared.EnsureCursorVisible(hud.bounds);
                        OverlayHUD.Shared.ScheduleFadeOut(isDone ? 0.75 : 24.0);
                    }

                    int captureMs = (int)sw.ElapsedMilliseconds;
                    var rendered = CaptureEngine.Shared.RenderFrame(
                        raw.image, target, raw.bounds, raw.appName, raw.title,
                        zoomNorm: zoomNums, maxDim: maxDim, drawGrid: drawGrid, drawRuler: drawRuler, captureMs: captureMs);

                    var meta = new JsonObject
                    {
                        ["frame_id"] = rendered.Viewport.FrameID,
                        ["target"] = target.CacheKey,
                        ["app"] = rendered.Viewport.AppName ?? "Screen",
                        ["image_size"] = new JsonArray(rendered.Viewport.ImageWidth, rendered.Viewport.ImageHeight),
                        ["image_path"] = rendered.FilePath,
                        ["capture_ms"] = captureMs
                    };
                    if (!string.IsNullOrEmpty(rendered.Viewport.WindowTitle)) meta["title"] = rendered.Viewport.WindowTitle;
                    if (!target.IsDisplay) { meta["window_id"] = target.Hwnd.ToInt64(); meta["pid"] = target.Pid; }
                    if (zoomNums != null)
                    {
                        var c = rendered.Viewport.CropNorm;
                        meta["crop_norm"] = new JsonArray(
                            (int)Math.Round(c.Left * 1000), (int)Math.Round(c.Top * 1000),
                            (int)Math.Round(c.Right * 1000), (int)Math.Round(c.Bottom * 1000));
                    }
                    if (videoPath != null) { meta["video_path"] = videoPath; meta["video_frames"] = videoFrames ?? 0; }
                    if (wantAX && !target.IsDisplay)
                    {
                        var hints = WindowManager.Shared.CollectCompactAXHints(target.Hwnd, rendered.Viewport);
                        var hArr = new JsonArray();
                        foreach (var h in hints) hArr.Add(h.ToJson());
                        meta["ax_hints"] = hArr;
                    }

                    bool inlineImg = GetBool(args, "inline_image", false);
                    return ToolSuccess(meta, inlineImg ? rendered.Base64 : null, inlineImg ? rendered.MimeType : null);
                }
            }
            catch (Exception ex)
            {
                return ToolError($"Capture failed: {ex.Message}");
            }
        }

        private async Task<JsonObject> HandleActAsync(JsonObject args)
        {
            var sw = Stopwatch.StartNew();
            if (args["steps"] is not JsonArray stepsArr || stepsArr.Count == 0)
                return ToolError("Missing or empty 'steps' array");

            var (target, _, baseVp, err) = ResolveTarget(args);
            if (err != null) return ToolError(err);

            bool isWin = !target.IsDisplay;
            bool background = GetBool(args, "background", isWin);
            bool wantSettle = GetBool(args, "settle", true);
            int settleTimeoutMs = GetInt(args, "settle_timeout_ms", 1200);
            bool showMarker = GetBool(args, "show_marker", true);
            bool keepZoom = GetBool(args, "keep_zoom", false);
            bool wantRecord = GetBool(args, "record", false);
            bool restoreCursor = GetBool(args, "restore_cursor", true);
            bool showOverlay = GetBool(args, "overlay", true);
            bool isDone = GetBool(args, "done", false);

            KillSwitch.Shared.EnsureStarted();
            KillSwitch.Shared.Reset();

            try
            {
                var before = CaptureEngine.Shared.GrabRawImage(target);
                FrameFingerprint beforeFP = before.fp;
                var activeVP = baseVp ?? new ViewportState
                {
                    FrameID = "live",
                    Target = target,
                    TargetBounds = before.bounds,
                    CropNorm = new RectangleF(0, 0, 1, 1),
                    ImageWidth = before.image.Width,
                    ImageHeight = before.image.Height,
                    AppName = before.appName,
                    WindowTitle = before.title
                };
                before.image.Dispose();

                IntPtr targetHwnd = isWin ? target.Hwnd : IntPtr.Zero;
                int targetPid = isWin ? target.Pid : 0;

                // If foreground mode targets a specific window, auto-focus it when obscured so HID clicks never hit another window!
                if (!background && isWin && targetHwnd != IntPtr.Zero)
                {
                    bool firstIsFocus = stepsArr[0] is JsonObject s0 && (GetStringOpt(s0, "op") ?? "").Equals("focus", StringComparison.OrdinalIgnoreCase);
                    if (!firstIsFocus)
                    {
                        IntPtr fg = NativeMethods.GetForegroundWindow();
                        double vis = WindowManager.Shared.VisibleFraction(targetHwnd, activeVP.TargetBounds);
                        if (fg != targetHwnd || vis < 0.92)
                        {
                            WindowManager.Shared.FocusWindow(targetHwnd.ToInt64(), activeVP.AppName);
                            await Task.Delay(110);
                        }
                    }
                }

                var hud = ResolveHudTarget(target, activeVP.TargetBounds, activeVP.AppName, !background);
                if (showOverlay)
                {
                    OverlayHUD.Shared.ShowWindowGlow(hud.bounds, wantRecord ? "recording ●" : (background ? "working…" : "acting…"), hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                }

                MicroVideoRecorder? recorder = null;
                if (wantRecord)
                {
                    recorder = new MicroVideoRecorder(target, CaptureEngine.Shared.NextClipPath());
                    recorder.Start();
                }

                Point? savedCursor = (!background && restoreCursor) ? InputEngine.Shared.CurrentCursorLocation() : null;
                var outcomes = new List<StepOutcome>();
                var markersGlobal = new List<(Point pt, string label)>();
                Point? lastPoint = null;
                bool aborted = false;
                var winCenter = new Point(activeVP.TargetBounds.X + activeVP.TargetBounds.Width / 2, activeVP.TargetBounds.Y + activeVP.TargetBounds.Height / 2);
                int totalSteps = stepsArr.Count;

                for (int idx = 0; idx < totalSteps; idx++)
                {
                    if (KillSwitch.Shared.IsAborted())
                    {
                        aborted = true;
                        if (showOverlay) OverlayHUD.Shared.PulseAborted();
                        break;
                    }
                    if (stepsArr[idx] is not JsonObject step) continue;
                    string op = (GetStringOpt(step, "op") ?? "").ToLowerInvariant();
                    string stepTag = totalSteps > 1 ? $"{idx + 1}/{totalSteps} · " : "";

                    switch (op)
                    {
                        case "click":
                        {
                            double? nx = GetDoubleOpt(step, "x"), ny = GetDoubleOpt(step, "y");
                            if (!nx.HasValue || !ny.HasValue) { outcomes.Add(new StepOutcome { Op = "click", Ok = false, Backend = "error", Detail = "Missing x/y" }); continue; }
                            var pt = activeVP.ToGlobalPoint(nx.Value, ny.Value);
                            lastPoint = pt;
                            markersGlobal.Add((pt, $"{idx + 1}"));
                            string btn = GetStringOpt(step, "button") ?? "left";
                            int cnt = GetInt(step, "count", 1);
                            var mods = GetStringArray(step, "modifiers");
                            string method = GetStringOpt(step, "method") ?? "auto";
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}clicking{(wantRecord ? " ●" : "")}", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.GlideCursor(pt, 80);
                                await Task.Delay(45);
                                OverlayHUD.Shared.PulseClick(pt, btn, cnt);
                            }
                            outcomes.Add(InputEngine.Shared.Click(pt, btn, cnt, mods, background, targetHwnd, targetPid, method));
                            break;
                        }

                        case "move":
                        {
                            double? nx = GetDoubleOpt(step, "x"), ny = GetDoubleOpt(step, "y");
                            if (!nx.HasValue || !ny.HasValue) { outcomes.Add(new StepOutcome { Op = "move", Ok = false, Backend = "error", Detail = "Missing x/y" }); continue; }
                            var pt = activeVP.ToGlobalPoint(nx.Value, ny.Value);
                            lastPoint = pt;
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen) OverlayHUD.Shared.GlideCursor(pt, 100);
                            outcomes.Add(InputEngine.Shared.Move(pt, background, targetHwnd));
                            break;
                        }

                        case "drag":
                        {
                            var fromArr = GetDoubleArray(step, "from");
                            var toArr = GetDoubleArray(step, "to");
                            if (fromArr == null || fromArr.Length != 2 || toArr == null || toArr.Length != 2)
                            {
                                outcomes.Add(new StepOutcome { Op = "drag", Ok = false, Backend = "error", Detail = "Missing from/to [x,y]" });
                                continue;
                            }
                            var fPt = activeVP.ToGlobalPoint(fromArr[0], fromArr[1]);
                            var tPt = activeVP.ToGlobalPoint(toArr[0], toArr[1]);
                            lastPoint = tPt;
                            markersGlobal.Add((fPt, "D1"));
                            markersGlobal.Add((tPt, "D2"));
                            string btn = GetStringOpt(step, "button") ?? "left";
                            var mods = GetStringArray(step, "modifiers");
                            int dur = GetInt(step, "duration_ms", 360);
                            bool trackHud = showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen;
                            if (trackHud)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}{(btn == "middle" ? "orbiting" : "dragging")}", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.PulseClick(fPt, btn, 1);
                            }
                            outcomes.Add(InputEngine.Shared.Drag(fPt, tPt, btn, mods, dur, background, targetHwnd,
                                trackHud ? pt => OverlayHUD.Shared.MoveCursorInstant(pt) : null));
                            break;
                        }

                        case "scroll":
                        {
                            double nx = GetDoubleOpt(step, "x") ?? 500.0;
                            double ny = GetDoubleOpt(step, "y") ?? 500.0;
                            var pt = activeVP.ToGlobalPoint(nx, ny);
                            int dx = GetInt(step, "dx", 0);
                            int dy = GetInt(step, "dy", -5);
                            var mods = GetStringArray(step, "modifiers");
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}scrolling", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.GlideCursor(pt, 80);
                                string arrow = dy < 0 ? "↓" : (dy > 0 ? "↑" : (dx < 0 ? "←" : "→"));
                                string pref = mods.Length > 0 ? string.Join("+", mods) + "+" : "";
                                OverlayHUD.Shared.ShowActionToast(pt, $"{arrow} {pref}scroll", "key");
                            }
                            outcomes.Add(InputEngine.Shared.Scroll(pt, dx, dy, mods, background, targetHwnd));
                            break;
                        }

                        case "type":
                        {
                            string? text = GetStringOpt(step, "text");
                            if (text == null) { outcomes.Add(new StepOutcome { Op = "type", Ok = false, Backend = "error", Detail = "Missing text" }); continue; }
                            bool replace = GetBool(step, "replace", false);
                            string method = GetStringOpt(step, "method") ?? "auto";
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}typing", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"⌨ {text}", "type");
                            }
                            outcomes.Add(InputEngine.Shared.TypeText(text, replace, background, targetHwnd, targetPid, lastPoint, method));
                            break;
                        }

                        case "paste":
                        {
                            string? text = GetStringOpt(step, "text");
                            if (text == null) { outcomes.Add(new StepOutcome { Op = "paste", Ok = false, Backend = "error", Detail = "Missing text" }); continue; }
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}pasting", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"📋 {text}", "type");
                            }
                            outcomes.Add(InputEngine.Shared.PasteText(text, background, targetHwnd));
                            break;
                        }

                        case "key":
                        {
                            string? keySpec = GetStringOpt(step, "key");
                            if (string.IsNullOrEmpty(keySpec)) { outcomes.Add(new StepOutcome { Op = "key", Ok = false, Backend = "error", Detail = "Missing key" }); continue; }
                            var mods = GetStringArray(step, "modifiers");
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                string lbl = mods.Length == 0 ? keySpec : string.Join("+", mods) + "+" + keySpec;
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}key {lbl}", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"⌘ {lbl}", "key");
                            }
                            outcomes.Add(InputEngine.Shared.PressKey(keySpec, mods, background, targetHwnd));
                            break;
                        }

                        case "menu":
                        {
                            var path = GetStringArray(step, "path");
                            if (path.Length == 0 || targetHwnd == IntPtr.Zero)
                            {
                                outcomes.Add(new StepOutcome { Op = "menu", Ok = false, Backend = "error", Detail = "op='menu' requires target window and non-empty 'path'" });
                                continue;
                            }
                            if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                            {
                                OverlayHUD.Shared.ShowWindowGlow(hud.bounds, $"{stepTag}menu", hud.appName, hud.controllingComputer, wantRecord, hud.hwnd);
                                OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"☰ {string.Join(" › ", path)}", "key");
                            }
                            var (mOk, mDet) = WindowManager.Shared.InvokeMenuBar(targetHwnd, path);
                            outcomes.Add(new StepOutcome { Op = "menu", Ok = mOk, Backend = "uia_menu", Detail = mDet });
                            break;
                        }

                        case "wait":
                        {
                            int ms = Math.Clamp(GetInt(step, "ms", 250), 10, 10_000);
                            await Task.Delay(ms);
                            outcomes.Add(new StepOutcome { Op = "wait", Ok = true, Backend = "sleep", Detail = $"{ms}ms" });
                            break;
                        }

                        case "focus":
                        {
                            var (fOk, fMsg) = WindowManager.Shared.FocusWindow(isWin ? target.Hwnd.ToInt64() : null, activeVP.AppName);
                            outcomes.Add(new StepOutcome { Op = "focus", Ok = fOk, Backend = "win32", Detail = fMsg });
                            break;
                        }

                        default:
                            outcomes.Add(new StepOutcome { Op = op, Ok = false, Backend = "error", Detail = "Unsupported op" });
                            break;
                    }

                    if (idx + 1 < totalSteps && op != "wait") await Task.Delay(30);
                }

                if (savedCursor.HasValue) InputEngine.Shared.RestoreCursor(savedCursor.Value);

                if (showOverlay && !aborted)
                {
                    OverlayHUD.Shared.ShowWindowGlow(hud.bounds, isDone ? "done ✓" : "thinking…", hud.appName, hud.controllingComputer, false, hud.hwnd);
                    OverlayHUD.Shared.EnsureCursorVisible(hud.bounds);
                    OverlayHUD.Shared.ScheduleFadeOut(isDone ? 0.75 : 24.0);
                }

                Bitmap postImg;
                Rectangle postBounds;
                string? postApp, postTitle;
                DiffMetrics metrics;

                if (wantSettle && !aborted)
                {
                    var settled = await CaptureEngine.Shared.WaitForSettleAsync(target, beforeFP, settleTimeoutMs, 105, () => KillSwitch.Shared.IsAborted());
                    postImg = settled.image;
                    postBounds = settled.bounds;
                    postApp = settled.appName;
                    postTitle = settled.title;
                    metrics = settled.metrics;
                }
                else
                {
                    var snap = CaptureEngine.Shared.GrabRawImage(target);
                    var diff = beforeFP.DiffAgainst(snap.fp);
                    postImg = snap.image;
                    postBounds = snap.bounds;
                    postApp = snap.appName;
                    postTitle = snap.title;
                    metrics = new DiffMetrics
                    {
                        Changed = diff.pct > 0.12,
                        ChangedPct = Math.Round(diff.pct, 2),
                        ChangedBBox = diff.bboxNorm,
                        Settled = true,
                        ElapsedMs = (int)sw.ElapsedMilliseconds
                    };
                }

                string? videoPath = null;
                int? videoFrames = null;
                if (recorder != null)
                {
                    var fin = await recorder.StopAndEncodeAsync();
                    recorder.Dispose();
                    if (fin.HasValue) { videoPath = fin.Value.path; videoFrames = fin.Value.frames; }
                }

                using (postImg)
                {
                    bool hadZoom = activeVP.CropNorm.Left > 0.001f || activeVP.CropNorm.Top > 0.001f
                        || activeVP.CropNorm.Right < 0.999f || activeVP.CropNorm.Bottom < 0.999f;
                    var postCrop = (keepZoom && hadZoom) ? activeVP.CropNorm : new RectangleF(0, 0, 1, 1);
                    double[]? postZoomNums = (keepZoom && hadZoom)
                        ? new double[] { postCrop.Left * 1000.0, postCrop.Top * 1000.0, postCrop.Right * 1000.0, postCrop.Bottom * 1000.0 }
                        : null;

                    var markerVP = new ViewportState { Target = target, TargetBounds = postBounds, CropNorm = postCrop };
                    var markerCoords = showMarker
                        ? markersGlobal.Select(m => { var n = markerVP.ToFrameNorm(m.pt); return ((double)n.X, (double)n.Y, m.label); }).ToList()
                        : null;

                    int totalMs = (int)sw.ElapsedMilliseconds;
                    var rendered = CaptureEngine.Shared.RenderFrame(
                        postImg, target, postBounds, postApp, postTitle,
                        zoomNorm: postZoomNums, markers: markerCoords, captureMs: totalMs);

                    var stepsJson = new JsonArray();
                    foreach (var o in outcomes) stepsJson.Add(o.ToJson());

                    var meta = new JsonObject
                    {
                        ["frame_id"] = rendered.Viewport.FrameID,
                        ["background"] = background,
                        ["changed"] = metrics.Changed,
                        ["changed_pct"] = metrics.ChangedPct,
                        ["settled"] = metrics.Settled,
                        ["elapsed_ms"] = totalMs,
                        ["aborted"] = aborted || KillSwitch.Shared.IsAborted(),
                        ["image_path"] = rendered.FilePath,
                        ["steps"] = stepsJson
                    };
                    if (metrics.ChangedBBox != null)
                        meta["changed_bbox"] = new JsonArray(metrics.ChangedBBox[0], metrics.ChangedBBox[1], metrics.ChangedBBox[2], metrics.ChangedBBox[3]);
                    if (isWin) meta["window_id"] = target.Hwnd.ToInt64();
                    if (postZoomNums != null)
                    {
                        var c = rendered.Viewport.CropNorm;
                        meta["crop_norm"] = new JsonArray(
                            (int)Math.Round(c.Left * 1000), (int)Math.Round(c.Top * 1000),
                            (int)Math.Round(c.Right * 1000), (int)Math.Round(c.Bottom * 1000));
                    }
                    if (videoPath != null) { meta["video_path"] = videoPath; meta["video_frames"] = videoFrames ?? 0; }

                    bool inlineImg = GetBool(args, "inline_image", false);
                    return ToolSuccess(meta, inlineImg ? rendered.Base64 : null, inlineImg ? rendered.MimeType : null);
                }
            }
            catch (Exception ex)
            {
                return ToolError($"Action failed: {ex.Message}");
            }
        }
    }
}
