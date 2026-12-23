using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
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
            try
            {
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
            finally
            {
                CaptureEngine.Shared.CleanupSessionFiles();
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
                    ClientIdentity.Configure(argsObj["clientInfo"]?["name"]?.GetValue<string>());
                    string clientProto = argsObj["protocolVersion"]?.GetValue<string>() ?? "2024-11-05";
                    string proto = (clientProto == "2025-03-26" || clientProto == "2024-11-05") ? clientProto : "2024-11-05";
                    var result = new JsonObject
                    {
                        ["protocolVersion"] = proto,
                        ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                        ["serverInfo"] = new JsonObject { ["name"] = "vision-cua", ["version"] = "0.4.0" },
                        ["instructions"] =
                            "Fast multimodal Windows GUI control using normalized 0..1000 coordinates. " +
                            "Prefer targeting a specific background window via `window_id` or `app` (`background: true` and `include_panels: true` by default — never moves the user's cursor or steals focus, composites floating panels/popups, and auto-routes clicks to same-PID panels). " +
                            "Workflow: 1) `windows` to find target window_id, 2) `look` (with optional `ruler: true`, `zoom: [x1,y1,x2,y2]`, or `watch_seconds`), " +
                            "3) `act` to batch multiple steps (`click`, `move`, `drag`, `scroll`, `type`, `paste`, `key`, `menu`, `wait`, `wait_until`, `focus`) + visual settle in a single call; `wait_until` polls raw frames in memory for changed_pct_gt/stable_ms/popup_open and aborts remaining steps on timeout. " +
                            "Use `look(ocr:true, bbox?:[x1,y1,x2,y2])` for native Windows OCR text + 0..1000 bboxes without an image, and `act(crop_changed:true)` to inline only the changed region (>=60px padding, >=256x256 floor). " +
                            "Image delivery: `look` and `act` always return `image_path` (and `video_path` for clips). If your harness delivers MCP ImageContent blocks natively to the model, pass `inline_image: true` to `look`/`act` to receive the screenshot as an image content block in the same tool result and skip the read_file round-trip; otherwise inspect `image_path` with read_file. `look` defaults inline_image for known image-capable hosts; `act` defaults false (explicit opt-in). " +
                            "Pass `done: true` on the final call to fade out the continuous Google HUD immediately."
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
                    ["description"] = "Capture a fast screenshot or H.264 .mp4 micro-video of a background window (even when occluded) or full primary screen. Coordinates are normalized 0..1000. Supports zoom/bbox crops, compact UIA ax_hints, and native Windows OCR (ocr:true, optional bbox) returning text + 0..1000 bboxes without needing an image.",
                    ["inputSchema"] = new JsonObject
                    {
                        ["type"] = "object",
                        ["properties"] = new JsonObject
                        {
                            ["window_id"] = new JsonObject { ["type"] = "integer", ["description"] = "Target window_id (HWND)." },
                            ["app"] = new JsonObject { ["type"] = "string", ["description"] = "Target process name or window title substring." },
                            ["screen"] = new JsonObject { ["type"] = "boolean", ["description"] = "Set true to capture full primary display." },
                            ["include_panels"] = new JsonObject { ["type"] = "boolean", ["description"] = "Composite floating panels, dialogs, and popups of the same app over the target window (without foreign overlapping apps). Default true." },
                            ["zoom"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" }, ["description"] = "Optional [x1, y1, x2, y2] in 0..1000 for 1:1 native-res crop." },
                            ["bbox"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "number" }, ["description"] = "Optional [x1, y1, x2, y2] in 0..1000 to capture/OCR only a sub-region. With ocr:true and inline_image:false no image file is written. OCR bboxes are returned in full-window 0..1000 coordinates." },
                            ["ocr"] = new JsonObject { ["type"] = "boolean", ["description"] = "Run native Windows OCR (Windows.Media.Ocr) on the capture (whole window or bbox) and return `ocr: [{text, bbox_norm, center}]` in full-window 0..1000 coordinates. Default false." },
                            ["ocr_languages"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" }, ["description"] = "Optional OCR language priority list (e.g. [\"ru-RU\", \"en-US\"]). Filtered to installed Windows OCR recognizers." },
                            ["ocr_correction"] = new JsonObject { ["type"] = "boolean", ["description"] = "Accepted for cross-platform parity; Windows.Media.Ocr has no language-correction toggle (no-op on Windows)." },
                            ["grid"] = new JsonObject { ["type"] = "boolean", ["description"] = "Overlay full 100..900 coordinate grid. Default false." },
                            ["ruler"] = new JsonObject { ["type"] = "boolean", ["description"] = "Overlay subtle edge-only 0..1000 tick marks (never covers center UI). Default false." },
                            ["ax_hints"] = new JsonObject { ["type"] = "boolean", ["description"] = "Include compact UI Automation interactive controls with 0..1000 centers. Default false." },
                            ["watch_seconds"] = new JsonObject { ["type"] = "number", ["description"] = "Record an H.264 .mp4 micro-video clip (0.5..15s)." },
                            ["audio"] = new JsonObject { ["type"] = "boolean", ["description"] = "Reserved for audio capture compatibility." },
                            ["max_dim"] = new JsonObject { ["type"] = "integer", ["description"] = "Max long-edge pixels (default 1440)." },
                            ["inline_image"] = new JsonObject { ["type"] = "boolean", ["description"] = "Include the capture as a base64 MCP ImageContent block in addition to image_path (same tool result, no read_file round-trip for hosts that render MCP images natively). Default: true for known image-capable hosts (or VISION_CUA_INLINE_IMAGES=1), false otherwise. With ocr:true and inline_image:false no image file is written." },
                            ["overlay"] = new JsonObject { ["type"] = "boolean", ["description"] = "Show inner-window Google light HUD (invisible to captures). Default true." },
                            ["done"] = new JsonObject { ["type"] = "boolean", ["description"] = "Set true on final call to fade out HUD immediately. Default false." }
                        }
                    }
                },

                // 3. act
                new JsonObject
                {
                    ["name"] = "act",
                    ["description"] = "Execute a batch of GUI actions in one call (including in-memory wait_until steps for screen change/stability/popups), wait for live visual settle, and return the post-action screenshot (or .mp4 clip if record=true). Supports crop_changed to inline only the changed region. Targets a background window by default (background=true) via UIA + Win32 PostMessage without moving the user's cursor.",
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
                            ["include_panels"] = new JsonObject { ["type"] = "boolean", ["description"] = "Auto-route clicks/keys to same-PID floating panels/popups and composite them into post-action capture. Default true." },
                            ["focus_hint"] = new JsonObject { ["type"] = "boolean", ["description"] = "Temporarily activate target window during batch for Qt/native widgets that require activation, restoring focus only after capture." },
                            ["keep_focus"] = new JsonObject { ["type"] = "boolean", ["description"] = "Keep target app focused after act completes (default true when background=false, false when background=true)." },
                            ["steps"] = new JsonObject
                            {
                                ["type"] = "array",
                                ["items"] = new JsonObject
                                {
                                    ["type"] = "object",
                                    ["required"] = new JsonArray("op"),
                                    ["properties"] = new JsonObject
                                    {
                                        ["op"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("click", "move", "drag", "scroll", "type", "paste", "key", "menu", "wait", "wait_until", "focus") },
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
                                        ["force_replace"] = new JsonObject { ["type"] = "boolean", ["description"] = "Bypass UIA non-editable focus guard on replace:true for custom canvas text fields." },
                                        ["key"] = new JsonObject { ["type"] = "string" },
                                        ["path"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" } },
                                        ["modifiers"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" } },
                                        ["ms"] = new JsonObject { ["type"] = "integer" },
                                        ["changed_pct_gt"] = new JsonObject { ["type"] = "number", ["description"] = "wait_until: return as soon as changed_pct vs frame before previous action (or batch start) >= this percent. Tiny single-digit edits can be ~0.01-0.04% — use 0.01 there (or stable_ms). Already-changed tick 0 exits immediately." },
                                        ["stable_ms"] = new JsonObject { ["type"] = "integer", ["description"] = "wait_until: wait until consecutive frame diff stays below stable_pct for this many ms." },
                                        ["stable_pct"] = new JsonObject { ["type"] = "number", ["description"] = "wait_until with stable_ms: per-tick diff threshold percent. Default 0.1." },
                                        ["popup_open"] = new JsonObject { ["type"] = "boolean", ["description"] = "wait_until: wait until a transient popup/menu of the target app is open (true) or closed (false)." },
                                        ["timeout_ms"] = new JsonObject { ["type"] = "integer", ["description"] = "wait_until: max wait ms (default 3000). On timeout the step fails and remaining steps are skipped." },
                                        ["poll_ms"] = new JsonObject { ["type"] = "integer", ["description"] = "wait_until: polling interval ms (default 80); polls raw frames in memory." }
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
                            ["crop_changed"] = new JsonObject { ["type"] = "boolean", ["description"] = "Crop the returned image around changed_bbox with >=60px padding and >=256x256 minimum (clamped to frame). image_path stays full-frame; crop described by changed_crop_norm/changed_crop_path and inlined when inline_image=true. Default false." },
                            ["verify_steps"] = new JsonObject { ["type"] = "boolean", ["description"] = "Capture a lightweight frame after each mutating step and report 0-based noop_step_indices. Costs ~35-55ms per step; default false." },
                            ["inline_image"] = new JsonObject { ["type"] = "boolean", ["description"] = "Include the post-action screenshot (or changed-region crop when crop_changed=true) as a base64 MCP ImageContent block in addition to image_path, so hosts that deliver MCP images natively receive it in the same tool result without a read_file round-trip. Default false for act (explicit opt-in avoids burning context in JS loops)." },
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

        private static RectangleF? ParseNormRect(double[]? nums)
        {
            if (nums == null || nums.Length != 4) return null;
            float x1 = (float)Math.Clamp(nums[0] / 1000.0, 0.0, 0.999);
            float y1 = (float)Math.Clamp(nums[1] / 1000.0, 0.0, 0.999);
            float x2 = (float)Math.Clamp(nums[2] / 1000.0, x1 + 0.001, 1.0);
            float y2 = (float)Math.Clamp(nums[3] / 1000.0, y1 + 0.001, 1.0);
            return new RectangleF(x1, y1, x2 - x1, y2 - y1);
        }

        private JsonObject HandleWindows(JsonObject args)
        {
            OverlayHUD.Shared.KeepSessionAlive(120.0);
            string action = GetStringOpt(args, "action") ?? "list";
            string? app = GetStringOpt(args, "app");
            long? wid = GetLongOpt(args, "window_id");

            switch (action)
            {
                case "launch":
                {
                    if (string.IsNullOrWhiteSpace(app)) return ToolError("Missing 'app' parameter for launch");
                    string? blocked = PolicyGuard.Shared.Check(app, app, isWrite: true);
                    if (blocked != null) return ToolError(blocked);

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
                    var targetWin = WindowManager.Shared.FindWindow(wid, app);
                    if (targetWin != null)
                    {
                        string? blocked = PolicyGuard.Shared.Check(targetWin.AppName, targetWin.ProcessPath, isWrite: true);
                        if (blocked != null) return ToolError(blocked);
                    }
                    var (ok, msg) = WindowManager.Shared.FocusWindow(wid, app);
                    return ok ? ToolSuccess(new JsonObject { ["ok"] = true, ["message"] = msg }) : ToolError(msg);
                }

                case "move_resize":
                {
                    var bounds = GetDoubleArray(args, "bounds");
                    if (bounds == null) return ToolError("Missing 'bounds': [x1, y1, x2, y2] in 0..1000");
                    var targetWin = WindowManager.Shared.FindWindow(wid, app);
                    if (targetWin != null)
                    {
                        string? blocked = PolicyGuard.Shared.Check(targetWin.AppName, targetWin.ProcessPath, isWrite: true);
                        if (blocked != null) return ToolError(blocked);
                    }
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
            long? wid = GetLongOpt(args, "window_id");
            string? app = GetStringOpt(args, "app");

            if (!string.IsNullOrEmpty(fid))
            {
                var vp = CaptureEngine.Shared.GetViewport(fid);
                if (vp == null) return (CaptureTarget.ForPrimaryDisplay(), null, null, $"Unknown or expired frame_id: {fid}");

                // Bridge: allow `frame_id` from `look(screen: true)` (or another frame) combined with explicit `window_id`/`app`
                // so 0..1000 coordinates map via `frame_id` while actions & capture target the explicit window!
                if (wid.HasValue || !string.IsNullOrWhiteSpace(app))
                {
                    var explicitWin = WindowManager.Shared.FindWindow(wid, app);
                    if (explicitWin == null)
                        return (CaptureTarget.ForPrimaryDisplay(), null, null, $"Target window not found (window_id={wid}, app={app}). Call `windows` to inspect open windows.");
                    var explicitTarget = CaptureTarget.ForWindow(new IntPtr(explicitWin.WindowID), explicitWin.Pid);
                    var coordVp = (!vp.Target.IsDisplay && vp.Target.Hwnd == explicitTarget.Hwnd)
                        ? new ViewportState
                        {
                            FrameID = vp.FrameID,
                            Target = vp.Target,
                            TargetBounds = explicitWin.Bounds,
                            CropNorm = vp.CropNorm,
                            ImageWidth = vp.ImageWidth,
                            ImageHeight = vp.ImageHeight,
                            AppName = explicitWin.AppName,
                            WindowTitle = explicitWin.Title
                        }
                        : vp;
                    return (explicitTarget, explicitWin, coordVp, null);
                }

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

            if (winInfo != null)
            {
                string? blocked = PolicyGuard.Shared.Check(winInfo.AppName, winInfo.ProcessPath, isWrite: false);
                if (blocked != null) return ToolError(blocked);
            }

            bool includePanels = GetBool(args, "include_panels", true);
            var zoomNums = GetDoubleArray(args, "zoom");
            var bboxNums = GetDoubleArray(args, "bbox");
            var captureZoomNums = zoomNums ?? bboxNums;
            bool drawGrid = GetBool(args, "grid", false);
            bool drawRuler = GetBool(args, "ruler", false);
            bool wantAX = GetBool(args, "ax_hints", false);
            bool wantOcr = GetBool(args, "ocr", false);
            var ocrLangReq = GetStringArray(args, "ocr_languages");
            int maxDim = GetInt(args, "max_dim", 1440);
            double? watchSec = GetDoubleOpt(args, "watch_seconds");
            bool showOverlay = GetBool(args, "overlay", true);
            bool isDone = GetBool(args, "done", false);
            bool inlineImg = GetBool(args, "inline_image", ClientIdentity.PrefersInlineImages);
            bool persistImage = !(wantOcr && !inlineImg && !watchSec.HasValue);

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
                        if (KillSwitch.Shared.IsAborted())
                        {
                            OverlayHUD.Shared.PulseAborted(KillSwitch.Shared.AbortReason() ?? "double_esc");
                            break;
                        }
                        await Task.Delay(50);
                    }
                    var fin = await rec.StopAndEncodeAsync();
                    if (fin.HasValue) { videoPath = fin.Value.path; videoFrames = fin.Value.frames; }
                }

                var raw = CaptureEngine.Shared.GrabRawImage(target, includePanels);
                using (raw.image)
                {
                    if (showOverlay)
                    {
                        var hud = ResolveHudTarget(target, raw.bounds, raw.appName, false);
                        OverlayHUD.Shared.ShowWindowGlow(hud.bounds, isDone ? "done ✓" : (zoomNums != null ? "zoomed · thinking…" : "thinking…"), hud.appName, hud.controllingComputer, false, hud.hwnd);
                        OverlayHUD.Shared.EnsureCursorVisible(hud.bounds);
                        OverlayHUD.Shared.ScheduleFadeOut(isDone ? 0.75 : 120.0);
                    }

                    int captureMs = (int)sw.ElapsedMilliseconds;
                    var rendered = CaptureEngine.Shared.RenderFrame(
                        raw.image, target, raw.bounds, raw.appName, raw.title,
                        zoomNorm: captureZoomNums, maxDim: maxDim, drawGrid: drawGrid, drawRuler: drawRuler, captureMs: captureMs, persist: persistImage);

                    var meta = new JsonObject
                    {
                        ["frame_id"] = rendered.Viewport.FrameID,
                        ["target"] = target.CacheKey,
                        ["app"] = rendered.Viewport.AppName ?? "Screen",
                        ["image_size"] = new JsonArray(rendered.Viewport.ImageWidth, rendered.Viewport.ImageHeight),
                        ["capture_ms"] = captureMs
                    };
                    if (!string.IsNullOrEmpty(rendered.FilePath)) meta["image_path"] = rendered.FilePath;
                    if (!string.IsNullOrEmpty(rendered.Viewport.WindowTitle)) meta["title"] = rendered.Viewport.WindowTitle;
                    if (!target.IsDisplay) { meta["window_id"] = target.Hwnd.ToInt64(); meta["pid"] = target.Pid; }
                    if (captureZoomNums != null)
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
                    if (wantOcr)
                    {
                        try
                        {
                            var bboxRect = ParseNormRect(bboxNums);
                            var zoomRect = ParseNormRect(zoomNums);
                            var ocrRegion = bboxRect ?? zoomRect ?? new RectangleF(0, 0, 1, 1);
                            int px = (int)Math.Floor(ocrRegion.X * raw.image.Width);
                            int py = (int)Math.Floor(ocrRegion.Y * raw.image.Height);
                            int pw = Math.Max(1, Math.Min(raw.image.Width - px, (int)Math.Round(ocrRegion.Width * raw.image.Width)));
                            int ph = Math.Max(1, Math.Min(raw.image.Height - py, (int)Math.Round(ocrRegion.Height * raw.image.Height)));
                            using var cropBmp = raw.image.Clone(new Rectangle(px, py, pw, ph), PixelFormat.Format32bppArgb);
                            var ocrRes = await WindowsOCR.RecognizeAsync(cropBmp, ocrRegion, ocrLangReq.Length > 0 ? ocrLangReq : null);
                            var ocrArr = new JsonArray();
                            foreach (var l in ocrRes.lines) ocrArr.Add(l.ToJson());
                            meta["ocr"] = ocrArr;
                            meta["ocr_ms"] = ocrRes.ocrMs;
                            var langArr = new JsonArray();
                            foreach (var lg in ocrRes.languages) langArr.Add(lg);
                            meta["ocr_languages"] = langArr;
                        }
                        catch (Exception ex)
                        {
                            meta["ocr_error"] = ex.Message;
                        }
                    }

                    return ToolSuccess(meta, (inlineImg && rendered.Base64.Length > 0) ? rendered.Base64 : null, (inlineImg && rendered.Base64.Length > 0) ? rendered.MimeType : null);
                }
            }
            catch (Exception ex)
            {
                return ToolError($"Capture failed: {ex.Message}");
            }
        }

        private static StepOutcome AnnotateRouted(StepOutcome o, IntPtr usedHwnd, IntPtr targetHwnd)
        {
            if (usedHwnd == IntPtr.Zero || usedHwnd == targetHwnd) return o;
            string suffix = $"(routed->wid={usedHwnd.ToInt64()})";
            string detail = string.IsNullOrEmpty(o.Detail) ? suffix : $"{o.Detail} {suffix}";
            return new StepOutcome { Op = o.Op, Ok = o.Ok, Backend = o.Backend, Detail = detail };
        }

        private async Task<JsonObject> HandleActAsync(JsonObject args)
        {
            var sw = Stopwatch.StartNew();
            if (args["steps"] is not JsonArray stepsArr || stepsArr.Count == 0)
                return ToolError("Missing or empty 'steps' array");

            var (target, winInfo, baseVp, err) = ResolveTarget(args);
            if (err != null) return ToolError(err);

            bool isWin = !target.IsDisplay;
            bool background = GetBool(args, "background", isWin);
            bool includePanels = GetBool(args, "include_panels", true);
            bool focusHint = GetBool(args, "focus_hint", false);
            bool keepFocus = GetBool(args, "keep_focus", !background);
            bool wantSettle = GetBool(args, "settle", true);
            int settleTimeoutMs = GetInt(args, "settle_timeout_ms", 1200);
            bool showMarker = GetBool(args, "show_marker", true);
            bool keepZoom = GetBool(args, "keep_zoom", false);
            bool wantRecord = GetBool(args, "record", false);
            bool restoreCursor = GetBool(args, "restore_cursor", true);
            bool showOverlay = GetBool(args, "overlay", true);
            bool isDone = GetBool(args, "done", false);
            bool cropChanged = GetBool(args, "crop_changed", false);
            bool verifySteps = GetBool(args, "verify_steps", false);
            // act deliberately defaults inline_image to false (explicit opt-in) so JS loops don't flood context.
            bool inlineImg = GetBool(args, "inline_image", false);
            bool hasMutatingSteps = false;
            foreach (var st in stepsArr)
            {
                if (st is not JsonObject so) continue;
                string sop = (GetStringOpt(so, "op") ?? "").ToLowerInvariant();
                if (sop == "click" || sop == "drag" || sop == "scroll" || sop == "type" || sop == "paste" || sop == "key" || sop == "menu")
                {
                    hasMutatingSteps = true;
                    break;
                }
            }

            // PolicyGuard scoping check (target window or active foreground app in screen mode)
            if (winInfo != null)
            {
                string? blocked = PolicyGuard.Shared.Check(winInfo.AppName, winInfo.ProcessPath, isWrite: true);
                if (blocked != null) return ToolError(blocked);
            }
            else if (!background)
            {
                var fgInfo = WindowManager.Shared.ForegroundAppInfo();
                if (fgInfo.HasValue)
                {
                    string? blocked = PolicyGuard.Shared.Check(fgInfo.Value.appName, fgInfo.Value.processPath, isWrite: true);
                    if (blocked != null) return ToolError(blocked);
                }
            }

            KillSwitch.Shared.EnsureStarted();
            KillSwitch.Shared.Reset();

            try
            {
                var before = CaptureEngine.Shared.GrabRawImage(target, includePanels);
                FrameFingerprint beforeFP = before.fp;
                // wait_until baseline = frame BEFORE the previous action (or batch start), so fast popups can't race past it.
                FrameFingerprint waitBaselineFP = beforeFP;
                FrameFingerprint stepCheckFP = beforeFP;
                var noopStepIndices = new List<int>();
                bool stopBatch = false;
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
                IntPtr prevFgForHint = IntPtr.Zero;

                // focus_hint: temporarily activate target window for Qt/native widgets that require activation,
                // keeping it focused through WaitForSettleAsync so dropdown popups never collapse before capture!
                if (background && focusHint && isWin && targetHwnd != IntPtr.Zero)
                {
                    IntPtr fgNow = NativeMethods.GetForegroundWindow();
                    if (fgNow != targetHwnd)
                    {
                        prevFgForHint = fgNow;
                        WindowManager.Shared.FocusWindow(targetHwnd.ToInt64(), before.appName);
                        await Task.Delay(60);
                    }
                }
                // If foreground mode targets a specific window, auto-focus it when obscured so HID clicks never hit another window!
                else if (!background && isWin && targetHwnd != IntPtr.Zero)
                {
                    bool firstIsFocus = stepsArr[0] is JsonObject s0 && (GetStringOpt(s0, "op") ?? "").Equals("focus", StringComparison.OrdinalIgnoreCase);
                    if (!firstIsFocus)
                    {
                        IntPtr fg = NativeMethods.GetForegroundWindow();
                        double vis = WindowManager.Shared.VisibleFraction(targetHwnd, before.bounds);
                        if (fg != targetHwnd || vis < 0.92)
                        {
                            WindowManager.Shared.FocusWindow(targetHwnd.ToInt64(), before.appName);
                            await Task.Delay(110);
                        }
                    }
                }

                var hud = ResolveHudTarget(target, before.bounds, before.appName, !background);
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
                IntPtr lastRoutedHwnd = IntPtr.Zero;
                bool sawPopupRoute = false;
                bool aborted = false;
                var winCenter = new Point(before.bounds.X + before.bounds.Width / 2, before.bounds.Y + before.bounds.Height / 2);
                int totalSteps = stepsArr.Count;

                IntPtr ResolvePointerHwnd(Point pt)
                {
                    if (!background || !includePanels || targetPid <= 0 || targetHwnd == IntPtr.Zero)
                        return targetHwnd;
                    var hit = WindowManager.Shared.TopmostWindowOfPid(targetPid, pt, targetHwnd, before.bounds);
                    if (hit.hwnd != targetHwnd) lastRoutedHwnd = hit.hwnd;
                    if (hit.isPopup) sawPopupRoute = true;
                    return hit.hwnd;
                }

                IntPtr ResolveKeyboardHwnd()
                {
                    if (!background || !includePanels || targetPid <= 0 || targetHwnd == IntPtr.Zero)
                        return targetHwnd;
                    var popup = WindowManager.Shared.ActivePopupWindowOfPid(targetPid);
                    if (popup.HasValue)
                    {
                        sawPopupRoute = true;
                        return popup.Value.hwnd;
                    }
                    if (lastRoutedHwnd != IntPtr.Zero && NativeMethods.IsWindow(lastRoutedHwnd))
                        return lastRoutedHwnd;
                    return targetHwnd;
                }

                try
                {
                    // Arm physical mouse-move takeover kill-switch in foreground mode (ignored for our own SyntheticEventMagic events)
                    if (!background) KillSwitch.Shared.ArmForegroundMouseAbort(true);

                    for (int idx = 0; idx < totalSteps; idx++)
                    {
                        if (KillSwitch.Shared.IsAborted())
                        {
                            aborted = true;
                            if (showOverlay) OverlayHUD.Shared.PulseAborted(KillSwitch.Shared.AbortReason() ?? "double_esc");
                            break;
                        }
                        if (stepsArr[idx] is not JsonObject step) continue;
                        string op = (GetStringOpt(step, "op") ?? "").ToLowerInvariant();
                        string stepTag = totalSteps > 1 ? $"{idx + 1}/{totalSteps} · " : "";
                        int outcomeStartIndex = outcomes.Count;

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
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}clicking{(wantRecord ? " ●" : "")}", wantRecord);
                                    OverlayHUD.Shared.GlideCursor(pt, 80);
                                    await Task.Delay(45);
                                    OverlayHUD.Shared.PulseClick(pt, btn, cnt);
                                }
                                IntPtr stepHwnd = ResolvePointerHwnd(pt);
                                var res = InputEngine.Shared.Click(pt, btn, cnt, mods, background, stepHwnd, targetPid, method);
                                outcomes.Add(AnnotateRouted(res, stepHwnd, targetHwnd));
                                break;
                            }

                            case "move":
                            {
                                double? nx = GetDoubleOpt(step, "x"), ny = GetDoubleOpt(step, "y");
                                if (!nx.HasValue || !ny.HasValue) { outcomes.Add(new StepOutcome { Op = "move", Ok = false, Backend = "error", Detail = "Missing x/y" }); continue; }
                                var pt = activeVP.ToGlobalPoint(nx.Value, ny.Value);
                                lastPoint = pt;
                                if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen) OverlayHUD.Shared.GlideCursor(pt, 100);
                                IntPtr stepHwnd = ResolvePointerHwnd(pt);
                                var res = InputEngine.Shared.Move(pt, background, stepHwnd);
                                outcomes.Add(AnnotateRouted(res, stepHwnd, targetHwnd));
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
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}{(btn == "middle" ? "orbiting" : "dragging")}", wantRecord);
                                    OverlayHUD.Shared.PulseClick(fPt, btn, 1);
                                }
                                IntPtr stepHwnd = ResolvePointerHwnd(fPt);
                                var res = InputEngine.Shared.Drag(fPt, tPt, btn, mods, dur, background, stepHwnd,
                                    trackHud ? pt => OverlayHUD.Shared.MoveCursorInstant(pt) : null);
                                outcomes.Add(AnnotateRouted(res, stepHwnd, targetHwnd));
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
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}scrolling", wantRecord);
                                    OverlayHUD.Shared.GlideCursor(pt, 80);
                                    string arrow = dy < 0 ? "↓" : (dy > 0 ? "↑" : (dx < 0 ? "←" : "→"));
                                    string pref = mods.Length > 0 ? string.Join("+", mods) + "+" : "";
                                    OverlayHUD.Shared.ShowActionToast(pt, $"{arrow} {pref}scroll", "key");
                                }
                                IntPtr stepHwnd = ResolvePointerHwnd(pt);
                                var res = InputEngine.Shared.Scroll(pt, dx, dy, mods, background, stepHwnd);
                                outcomes.Add(AnnotateRouted(res, stepHwnd, targetHwnd));
                                break;
                            }

                            case "type":
                            {
                                string? text = GetStringOpt(step, "text");
                                if (text == null) { outcomes.Add(new StepOutcome { Op = "type", Ok = false, Backend = "error", Detail = "Missing text" }); continue; }
                                bool replace = GetBool(step, "replace", false);
                                bool forceReplace = GetBool(step, "force_replace", false);
                                string method = GetStringOpt(step, "method") ?? "auto";
                                if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                                {
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}typing", wantRecord);
                                    OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"⌨ {text}", "type");
                                }
                                IntPtr kbHwnd = ResolveKeyboardHwnd();
                                var res = InputEngine.Shared.TypeText(text, replace, background, kbHwnd, targetPid, lastPoint, method, forceReplace);
                                outcomes.Add(AnnotateRouted(res, kbHwnd, targetHwnd));
                                break;
                            }

                            case "paste":
                            {
                                string? text = GetStringOpt(step, "text");
                                if (text == null) { outcomes.Add(new StepOutcome { Op = "paste", Ok = false, Backend = "error", Detail = "Missing text" }); continue; }
                                if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                                {
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}pasting", wantRecord);
                                    OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"📋 {text}", "type");
                                }
                                IntPtr kbHwnd = ResolveKeyboardHwnd();
                                var res = InputEngine.Shared.PasteText(text, background, kbHwnd);
                                outcomes.Add(AnnotateRouted(res, kbHwnd, targetHwnd));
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
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}key {lbl}", wantRecord);
                                    OverlayHUD.Shared.ShowActionToast(lastPoint ?? winCenter, $"⌘ {lbl}", "key");
                                }
                                IntPtr kbHwnd = ResolveKeyboardHwnd();
                                var res = InputEngine.Shared.PressKey(keySpec, mods, background, kbHwnd);
                                outcomes.Add(AnnotateRouted(res, kbHwnd, targetHwnd));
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
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}menu", wantRecord);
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

                            case "wait_until":
                            {
                                int timeoutMs = Math.Clamp(GetInt(step, "timeout_ms", 3000), 50, 30_000);
                                int pollMs = Math.Clamp(GetInt(step, "poll_ms", 80), 30, 500);
                                double? changedThreshold = GetDoubleOpt(step, "changed_pct_gt");
                                int? stableMsOpt = step["stable_ms"] != null ? GetInt(step, "stable_ms", 0) : (int?)null;
                                double stablePct = GetDoubleOpt(step, "stable_pct") ?? 0.1;
                                bool? popupWanted = step["popup_open"] != null ? step["popup_open"]!.GetValue<bool>() : (bool?)null;
                                if (!changedThreshold.HasValue && !stableMsOpt.HasValue && !popupWanted.HasValue)
                                {
                                    outcomes.Add(new StepOutcome { Op = "wait_until", Ok = false, Backend = "error", Detail = "wait_until requires changed_pct_gt, stable_ms, or popup_open" });
                                    stopBatch = true;
                                    break;
                                }
                                if (showOverlay && OverlayHUD.Shared.IsTargetVisibleOnScreen)
                                    OverlayHUD.Shared.UpdateStepStatus($"{stepTag}waiting…", wantRecord);

                                long wStart = Environment.TickCount64;
                                long wDeadline = wStart + timeoutMs;
                                bool matched = false, timedOut = false, captureFailed = false;
                                double lastPct = 0.0;
                                FrameFingerprint? lastFrameFP = null;
                                FrameFingerprint? stablePrevFP = null;
                                long? stableSince = null;

                                while (true)
                                {
                                    if (KillSwitch.Shared.IsAborted()) break;
                                    FrameFingerprint fp;
                                    try
                                    {
                                        var snap = CaptureEngine.Shared.GrabRawImage(target, includePanels);
                                        snap.image.Dispose();
                                        fp = snap.fp;
                                    }
                                    catch { captureFailed = true; break; }
                                    lastFrameFP = fp;
                                    long now = Environment.TickCount64;
                                    bool condOK = true;

                                    // Already changed at tick 0 => instant exit (baseline is pre-previous-action / batch start).
                                    if (changedThreshold.HasValue)
                                    {
                                        var d = waitBaselineFP.DiffAgainst(fp);
                                        lastPct = d.pct;
                                        if (d.pct < changedThreshold.Value) condOK = false;
                                    }
                                    if (popupWanted.HasValue)
                                    {
                                        bool isOpen = targetPid > 0 && WindowManager.Shared.ActivePopupWindowOfPid(targetPid).HasValue;
                                        if (isOpen != popupWanted.Value) condOK = false;
                                    }
                                    if (stableMsOpt.HasValue)
                                    {
                                        if (stablePrevFP != null)
                                        {
                                            double d = stablePrevFP.DiffAgainst(fp).pct;
                                            if (d <= stablePct) { if (!stableSince.HasValue) stableSince = now; }
                                            else stableSince = now;
                                        }
                                        else stableSince = now;
                                        stablePrevFP = fp;
                                        if (stableSince.HasValue && (now - stableSince.Value) < stableMsOpt.Value) condOK = false;
                                    }

                                    if (condOK) { matched = true; break; }
                                    if (Environment.TickCount64 >= wDeadline) { timedOut = true; break; }
                                    await Task.Delay(pollMs);
                                }

                                int waited = (int)(Environment.TickCount64 - wStart);
                                if (matched)
                                {
                                    if (lastFrameFP != null) waitBaselineFP = lastFrameFP;
                                    var details = new List<string> { $"waited={waited}ms" };
                                    if (changedThreshold.HasValue) details.Add($"changed_pct={lastPct:F2}");
                                    if (stableMsOpt.HasValue) details.Add($"stable_ms={stableMsOpt.Value}");
                                    if (popupWanted.HasValue) details.Add($"popup_open={(popupWanted.Value ? "true" : "false")}");
                                    outcomes.Add(new StepOutcome { Op = "wait_until", Ok = true, Backend = "wait_until", Detail = string.Join(" ", details) });
                                }
                                else
                                {
                                    stopBatch = true;
                                    string reason = captureFailed ? "capture_failed" : (timedOut ? "timeout" : "aborted");
                                    outcomes.Add(new StepOutcome { Op = "wait_until", Ok = false, Backend = "wait_until", Detail = $"{reason} after {waited}ms (last changed_pct={lastPct:F2})" });
                                }
                                break;
                            }

                            case "focus":
                            {
                                var (fOk, fMsg) = WindowManager.Shared.FocusWindow(isWin ? target.Hwnd.ToInt64() : null, before.appName);
                                outcomes.Add(new StepOutcome { Op = "focus", Ok = fOk, Backend = "win32", Detail = fMsg });
                                break;
                            }

                            default:
                                outcomes.Add(new StepOutcome { Op = op, Ok = false, Backend = "error", Detail = "Unsupported op" });
                                break;
                        }

                        if (stopBatch) break;

                        if (idx + 1 < totalSteps && op != "wait")
                        {
                            string? nextOp = (stepsArr[idx + 1] as JsonObject)?["op"]?.GetValue<string>()?.ToLowerInvariant();
                            int pauseMs = (op == "key" && nextOp == "key") ? 14 : (op == "click" ? 45 : 30);
                            await Task.Delay(pauseMs);
                        }

                        // Optional per-step no-op verification (explicit flag; one raw capture per mutating step).
                        if (verifySteps && op != "wait" && op != "wait_until" && op != "move" && op != "focus"
                            && outcomeStartIndex < outcomes.Count && outcomes[outcomeStartIndex].Ok)
                        {
                            await Task.Delay(55);
                            try
                            {
                                var snap2 = CaptureEngine.Shared.GrabRawImage(target, includePanels);
                                snap2.image.Dispose();
                                var d2 = stepCheckFP.DiffAgainst(snap2.fp);
                                if (d2.pct < 0.12) noopStepIndices.Add(idx);
                                stepCheckFP = snap2.fp;
                            }
                            catch { }
                        }
                    }
                }
                finally
                {
                    KillSwitch.Shared.ArmForegroundMouseAbort(false);
                }

                string? abortReason = KillSwitch.Shared.AbortReason();
                bool finalAborted = aborted || KillSwitch.Shared.IsAborted();
                if (finalAborted && !aborted && showOverlay)
                {
                    OverlayHUD.Shared.PulseAborted(abortReason ?? "double_esc");
                }

                // Never yank the physical mouse back when the user intentionally took over control!
                if (savedCursor.HasValue && abortReason != "mouse_move")
                {
                    InputEngine.Shared.RestoreCursor(savedCursor.Value);
                }

                if (showOverlay && !finalAborted)
                {
                    OverlayHUD.Shared.UpdateStepStatus(isDone ? "done ✓" : "thinking…", false);
                    OverlayHUD.Shared.EnsureCursorVisible(hud.bounds);
                    OverlayHUD.Shared.ScheduleFadeOut(isDone ? 0.75 : 120.0);
                }

                Bitmap postImg;
                Rectangle postBounds;
                string? postApp, postTitle;
                DiffMetrics metrics;

                if (wantSettle && !finalAborted)
                {
                    var settled = await CaptureEngine.Shared.WaitForSettleAsync(target, beforeFP, settleTimeoutMs, 105, () => KillSwitch.Shared.IsAborted(), includePanels);
                    postImg = settled.image;
                    postBounds = settled.bounds;
                    postApp = settled.appName;
                    postTitle = settled.title;
                    metrics = settled.metrics;
                }
                else
                {
                    var snap = CaptureEngine.Shared.GrabRawImage(target, includePanels);
                    var diff = beforeFP.DiffAgainst(snap.fp);
                    postImg = snap.image;
                    postBounds = snap.bounds;
                    postApp = snap.appName;
                    postTitle = snap.title;
                    metrics = new DiffMetrics
                    {
                        Changed = diff.pct > 0.005,
                        ChangedPct = Math.Round(diff.pct, 2),
                        ChangedBBox = diff.bboxNorm,
                        Settled = true,
                        ElapsedMs = (int)sw.ElapsedMilliseconds
                    };
                }

                var openPopup = (isWin && targetPid > 0) ? WindowManager.Shared.ActivePopupWindowOfPid(targetPid) : null;

                // Restore previous focus only AFTER post-action capture AND only if no popup menu is waiting for the next click
                if (prevFgForHint != IntPtr.Zero && !keepFocus && !openPopup.HasValue && !sawPopupRoute)
                {
                    NativeMethods.SetForegroundWindow(prevFgForHint);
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
                    bool sameFrameBounds = Math.Abs(activeVP.TargetBounds.X - postBounds.X) <= 2
                        && Math.Abs(activeVP.TargetBounds.Y - postBounds.Y) <= 2
                        && Math.Abs(activeVP.TargetBounds.Width - postBounds.Width) <= 2
                        && Math.Abs(activeVP.TargetBounds.Height - postBounds.Height) <= 2;
                    bool applyKeepZoom = keepZoom && hadZoom && sameFrameBounds;

                    var postCrop = applyKeepZoom ? activeVP.CropNorm : new RectangleF(0, 0, 1, 1);
                    double[]? postZoomNums = applyKeepZoom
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
                        ["aborted"] = finalAborted,
                        ["image_path"] = rendered.FilePath,
                        ["steps"] = stepsJson
                    };
                    if (finalAborted && !string.IsNullOrEmpty(abortReason))
                        meta["abort_reason"] = abortReason;
                    if (metrics.ChangedBBox != null)
                        meta["changed_bbox"] = new JsonArray(metrics.ChangedBBox[0], metrics.ChangedBBox[1], metrics.ChangedBBox[2], metrics.ChangedBBox[3]);
                    if (isWin) meta["window_id"] = target.Hwnd.ToInt64();
                    if (openPopup.HasValue)
                    {
                        meta["popup_open"] = true;
                        meta["popup_window_id"] = openPopup.Value.hwnd.ToInt64();
                    }
                    if (postZoomNums != null)
                    {
                        var c = rendered.Viewport.CropNorm;
                        meta["crop_norm"] = new JsonArray(
                            (int)Math.Round(c.Left * 1000), (int)Math.Round(c.Top * 1000),
                            (int)Math.Round(c.Right * 1000), (int)Math.Round(c.Bottom * 1000));
                    }
                    if (videoPath != null) { meta["video_path"] = videoPath; meta["video_frames"] = videoFrames ?? 0; }
                    if (verifySteps && noopStepIndices.Count > 0)
                    {
                        var noopArr = new JsonArray();
                        foreach (var ni in noopStepIndices) noopArr.Add(ni);
                        meta["noop_step_indices"] = noopArr;
                    }
                    // Never auto-grab foreground focus; only hint that a background no-op batch may need an explicit retry.
                    if (!metrics.Changed && !finalAborted && background && hasMutatingSteps)
                        meta["suggestion"] = "retry_foreground";

                    string? inlineB64 = inlineImg ? rendered.Base64 : null;
                    string? inlineMime = inlineImg ? rendered.MimeType : null;
                    if (inlineImg) meta["image_kind"] = "full";

                    // Optional changed-region crop: >=60px padding, >=256x256 floor, clamped to frame.
                    if (cropChanged && !finalAborted && metrics.ChangedBBox != null && metrics.ChangedBBox.Length == 4)
                    {
                        double fullScale = Math.Min(1.0, 1440.0 / Math.Max(Math.Max(postImg.Width, postImg.Height), 1));
                        double fullOutW = Math.Max(16.0, postImg.Width * fullScale);
                        double fullOutH = Math.Max(16.0, postImg.Height * fullScale);
                        double x1 = metrics.ChangedBBox[0] / 1000.0 * fullOutW;
                        double y1 = metrics.ChangedBBox[1] / 1000.0 * fullOutH;
                        double x2 = metrics.ChangedBBox[2] / 1000.0 * fullOutW;
                        double y2 = metrics.ChangedBBox[3] / 1000.0 * fullOutH;
                        const double pad = 60.0, minSize = 256.0;
                        x1 -= pad; y1 -= pad; x2 += pad; y2 += pad;
                        if (x2 - x1 < minSize) { double mid = (x1 + x2) / 2.0; x1 = mid - minSize / 2.0; x2 = mid + minSize / 2.0; }
                        if (y2 - y1 < minSize) { double mid = (y1 + y2) / 2.0; y1 = mid - minSize / 2.0; y2 = mid + minSize / 2.0; }
                        if (x1 < 0) { x2 += -x1; x1 = 0; }
                        if (y1 < 0) { y2 += -y1; y1 = 0; }
                        if (x2 > fullOutW) { x1 -= (x2 - fullOutW); x2 = fullOutW; }
                        if (y2 > fullOutH) { y1 -= (y2 - fullOutH); y2 = fullOutH; }
                        x1 = Math.Max(0, x1); y1 = Math.Max(0, y1);
                        x2 = Math.Min(fullOutW, x2); y2 = Math.Min(fullOutH, y2);
                        double areaFrac = ((x2 - x1) * (y2 - y1)) / Math.Max(1.0, fullOutW * fullOutH);
                        if ((x2 - x1) >= 64 && (y2 - y1) >= 64 && areaFrac < 0.92)
                        {
                            double[] cropNorm4 =
                            {
                                x1 / fullOutW * 1000.0, y1 / fullOutH * 1000.0,
                                x2 / fullOutW * 1000.0, y2 / fullOutH * 1000.0
                            };
                            try
                            {
                                var cropped = CaptureEngine.Shared.RenderFrame(
                                    postImg, target, postBounds, postApp, postTitle,
                                    zoomNorm: cropNorm4, maxDim: 1440, captureMs: totalMs);
                                meta["changed_crop_norm"] = new JsonArray(
                                    (int)Math.Round(cropNorm4[0]), (int)Math.Round(cropNorm4[1]),
                                    (int)Math.Round(cropNorm4[2]), (int)Math.Round(cropNorm4[3]));
                                meta["changed_crop_path"] = cropped.FilePath;
                                meta["changed_crop_size"] = new JsonArray(cropped.Viewport.ImageWidth, cropped.Viewport.ImageHeight);
                                if (inlineImg)
                                {
                                    inlineB64 = cropped.Base64;
                                    inlineMime = cropped.MimeType;
                                    meta["image_kind"] = "changed_crop";
                                }
                            }
                            catch { }
                        }
                    }

                    return ToolSuccess(meta, inlineB64, inlineMime);
                }
            }
            catch (Exception ex)
            {
                return ToolError($"Action failed: {ex.Message}");
            }
        }
    }
}
