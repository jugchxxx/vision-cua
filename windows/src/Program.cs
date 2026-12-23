using System;
using System.Drawing;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;

namespace VisionCUA
{
    internal static class Program
    {
        public static async Task<int> Main(string[] args)
        {
            // Enforce PerMonitorV2 DPI awareness so 0..1000 maps pixel-exact across 100%/125%/150%/200% displays
            try { NativeMethods.SetProcessDpiAwarenessContext(NativeMethods.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2); } catch { }

            string cmd = args.Length > 0 ? args[0].ToLowerInvariant() : "mcp";
            switch (cmd)
            {
                case "mcp":
                {
                    var server = new MCPServer();
                    await server.RunAsync();
                    return 0;
                }

                case "doctor":
                {
                    var screen = WindowManager.Shared.PrimaryDisplayBounds();
                    var wins = WindowManager.Shared.ListWindows();
                    var report = new JsonObject
                    {
                        ["version"] = "0.4.0",
                        ["platform"] = "windows",
                        ["primary_display"] = new JsonArray(screen.Width, screen.Height),
                        ["window_count"] = wins.Count,
                        ["policy"] = PolicyGuard.Shared.SummaryJson(),
                        ["features"] = new JsonObject
                        {
                            ["background_capture"] = "PrintWindow(PW_RENDERFULLCONTENT) + DWMWA_EXTENDED_FRAME_BOUNDS + Same-PID Panel Composite",
                            ["background_input"] = "UIAutomation (with uia_guard) + Same-PID Popup Routing + Win32 PostMessageW",
                            ["kill_switch"] = "Double-Esc (WH_KEYBOARD_LL) + Foreground Physical Mouse Takeover (WH_MOUSE_LL)",
                            ["hud"] = "Layered WDA_EXCLUDEFROMCAPTURE + Z-order Occlusion Cutout (120s continuous session)",
                            ["video"] = "Windows Media Foundation H.264 IMFSinkWriter"
                        }
                    };
                    Console.WriteLine(report.ToJsonString());
                    return 0;
                }

                case "windows":
                {
                    string? filter = args.Length > 1 ? args[1] : null;
                    var list = WindowManager.Shared.ListWindows(filter);
                    var arr = new JsonArray();
                    foreach (var w in list) arr.Add(w.ToJson());
                    Console.WriteLine(new JsonObject { ["count"] = list.Count, ["windows"] = arr }.ToJsonString());
                    return 0;
                }

                case "demo-hud":
                {
                    string? app = args.Length > 1 ? args[1] : null;
                    await RunHudDemoAsync(app);
                    return 0;
                }

                default:
                    Console.Error.WriteLine("Usage: vision-cua [mcp | doctor | windows [filter] | demo-hud [app]]");
                    return 1;
            }
        }

        private static async Task RunHudDemoAsync(string? appName)
        {
            Rectangle targetBounds;
            IntPtr targetHwnd = IntPtr.Zero;
            string label;

            var found = !string.IsNullOrEmpty(appName)
                ? WindowManager.Shared.FindWindow(null, appName)
                : WindowManager.Shared.ListWindows().FirstOrDefault(w => w.IsFrontmost);

            if (found != null)
            {
                targetBounds = found.Bounds;
                targetHwnd = new IntPtr(found.WindowID);
                label = found.AppName;
            }
            else
            {
                var s = WindowManager.Shared.PrimaryDisplayBounds();
                targetBounds = new Rectangle(s.Width / 2 - 420, s.Height / 2 - 260, 840, 520);
                label = "Screen";
            }

            bool fullCtrl = targetHwnd == IntPtr.Zero;
            Console.WriteLine($"Running Inner Google Light HUD Demo on '{label}' bounds={targetBounds}");
            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "thinking…", label, fullCtrl, false, targetHwnd);
            OverlayHUD.Shared.EnsureCursorVisible(targetBounds);
            await Task.Delay(550);

            var p1 = new Point(targetBounds.X + (int)(targetBounds.Width * 0.25), targetBounds.Y + (int)(targetBounds.Height * 0.35));
            var p2 = new Point(targetBounds.X + (int)(targetBounds.Width * 0.72), targetBounds.Y + (int)(targetBounds.Height * 0.42));
            var p3 = new Point(targetBounds.X + (int)(targetBounds.Width * 0.50), targetBounds.Y + (int)(targetBounds.Height * 0.68));

            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "1/4 · clicking", label, fullCtrl, false, targetHwnd);
            OverlayHUD.Shared.GlideCursor(p1, 260);
            await Task.Delay(320);
            OverlayHUD.Shared.PulseClick(p1, "left", 1);
            await Task.Delay(650);

            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "2/4 · scrolling", label, fullCtrl, false, targetHwnd);
            OverlayHUD.Shared.GlideCursor(p2, 320);
            await Task.Delay(380);
            OverlayHUD.Shared.PulseClick(p2, "middle", 1);
            await Task.Delay(650);

            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "3/4 · typing", label, true, false, targetHwnd);
            OverlayHUD.Shared.GlideCursor(p3, 240);
            await Task.Delay(300);
            OverlayHUD.Shared.ShowActionToast(p3, "⌨ VisionCUA v0.4.0", "type");
            await Task.Delay(950);

            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "4/4 · recording ●", label, fullCtrl, true, targetHwnd);
            OverlayHUD.Shared.ShowActionToast(p3, "⌘ ctrl+k", "key");
            await Task.Delay(950);

            OverlayHUD.Shared.ShowWindowGlow(targetBounds, "done ✓", label, fullCtrl, false, targetHwnd);
            OverlayHUD.Shared.ScheduleFadeOut(0.6);
            await Task.Delay(1100);
            Console.WriteLine("HUD Demo complete!");
        }
    }
}
