using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace VisionCUA
{
    internal sealed class WindowManager
    {
        public static readonly WindowManager Shared = new WindowManager();
        private readonly int _myPid = Process.GetCurrentProcess().Id;

        private WindowManager() { }

        public Rectangle PrimaryDisplayBounds()
        {
            int w = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SM_CXSCREEN), 1);
            int h = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SM_CYSCREEN), 1);
            return new Rectangle(0, 0, w, h);
        }

        public Rectangle VirtualDisplayBounds()
        {
            int x = NativeMethods.GetSystemMetrics(NativeMethods.SM_XVIRTUALSCREEN);
            int y = NativeMethods.GetSystemMetrics(NativeMethods.SM_YVIRTUALSCREEN);
            int w = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SM_CXVIRTUALSCREEN), 1);
            int h = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SM_CYVIRTUALSCREEN), 1);
            return new Rectangle(x, y, w, h);
        }

        public bool IsCloaked(IntPtr hwnd)
        {
            if (NativeMethods.DwmGetWindowAttribute(hwnd, NativeMethods.DWMWA_CLOAKED, out int cloaked, sizeof(int)) == 0)
            {
                return cloaked != 0;
            }
            return false;
        }

        /// <summary>Returns exact shadowless window bounds via DWMWA_EXTENDED_FRAME_BOUNDS.</summary>
        public Rectangle GetShadowlessBounds(IntPtr hwnd)
        {
            if (NativeMethods.DwmGetWindowAttribute(hwnd, NativeMethods.DWMWA_EXTENDED_FRAME_BOUNDS, out NativeMethods.RECT rect, Marshal.SizeOf<NativeMethods.RECT>()) == 0
                && rect.Width > 0 && rect.Height > 0)
            {
                return Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom);
            }
            if (NativeMethods.GetWindowRect(hwnd, out var fallback) && fallback.Width > 0 && fallback.Height > 0)
            {
                return Rectangle.FromLTRB(fallback.Left, fallback.Top, fallback.Right, fallback.Bottom);
            }
            return Rectangle.Empty;
        }

        public Rectangle GetRawWindowBounds(IntPtr hwnd)
        {
            if (NativeMethods.GetWindowRect(hwnd, out var r) && r.Width > 0 && r.Height > 0)
                return Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom);
            return Rectangle.Empty;
        }

        /// <summary>Returns rectangles of visible normal windows from OTHER processes strictly ABOVE `hwnd` in Z-order that intersect `bounds`.</summary>
        public List<Rectangle> OccludingRects(IntPtr hwnd, Rectangle bounds)
        {
            var occluders = new List<Rectangle>();
            if (hwnd == IntPtr.Zero || bounds.Width <= 1 || bounds.Height <= 1) return occluders;

            NativeMethods.GetWindowThreadProcessId(hwnd, out uint targetPid);
            IntPtr cur = NativeMethods.GetWindow(hwnd, NativeMethods.GW_HWNDPREV);
            int guard = 0;
            while (cur != IntPtr.Zero && guard++ < 512)
            {
                if (NativeMethods.IsWindowVisible(cur) && !NativeMethods.IsIconic(cur) && !IsCloaked(cur))
                {
                    NativeMethods.GetWindowThreadProcessId(cur, out uint ownerPid);
                    // Never treat VisionCUA itself or same-PID floating panels/dialogs as external occluders
                    if (ownerPid != (uint)_myPid && (targetPid == 0 || ownerPid != targetPid))
                    {
                        int ex = NativeMethods.GetWindowLongW(cur, NativeMethods.GWL_EXSTYLE);
                        bool isToolOrTransparent = (ex & (int)NativeMethods.WS_EX_TRANSPARENT) != 0
                            || (ex & (int)NativeMethods.WS_EX_TOOLWINDOW) != 0;
                        if (!isToolOrTransparent)
                        {
                            var r = GetShadowlessBounds(cur);
                            if (r.Width >= 40 && r.Height >= 40 && r.IntersectsWith(bounds))
                            {
                                occluders.Add(Rectangle.Intersect(r, bounds));
                            }
                        }
                    }
                }
                cur = NativeMethods.GetWindow(cur, NativeMethods.GW_HWNDPREV);
            }
            return occluders;
        }

        private static string GetWindowClassName(IntPtr hwnd)
        {
            var sb = new StringBuilder(128);
            NativeMethods.GetClassNameW(hwnd, sb, sb.Capacity);
            return sb.ToString();
        }

        private static bool IsPopupWindow(IntPtr hwnd, string cls, Rectangle bounds)
        {
            if (cls == "#32768" || cls == "ComboLBox") return true;
            if (cls.Contains("QMenu", StringComparison.OrdinalIgnoreCase)
                || cls.Contains("QPopup", StringComparison.OrdinalIgnoreCase)
                || cls.Contains("DropDown", StringComparison.OrdinalIgnoreCase)
                || cls.Contains("Popup", StringComparison.OrdinalIgnoreCase))
            {
                return bounds.Width < 1400 && bounds.Height < 1200;
            }
            uint style = unchecked((uint)NativeMethods.GetWindowLongW(hwnd, NativeMethods.GWL_STYLE));
            uint ex = unchecked((uint)NativeMethods.GetWindowLongW(hwnd, NativeMethods.GWL_EXSTYLE));
            bool isPopupStyle = (style & NativeMethods.WS_POPUP) != 0 && (style & NativeMethods.WS_CHILD) == 0;
            bool isFloatingOverlay = (ex & (NativeMethods.WS_EX_TOOLWINDOW | NativeMethods.WS_EX_TOPMOST)) != 0;
            return isPopupStyle && isFloatingOverlay && bounds.Width < 1100 && bounds.Height < 1100;
        }

        /// <summary>
        /// Returns visible same-PID floating panels, dialogs, and popup menus strictly ABOVE `targetHwnd`
        /// that intersect `targetBounds`, ordered back-to-front for clean offscreen compositing.
        /// </summary>
        public List<(IntPtr hwnd, Rectangle rawRect, Rectangle extRect)> SamePidOverlayWindowsAbove(IntPtr targetHwnd, int pid, Rectangle targetBounds)
        {
            var list = new List<(IntPtr hwnd, Rectangle rawRect, Rectangle extRect)>();
            if (targetHwnd == IntPtr.Zero || pid <= 0 || targetBounds.Width <= 1 || targetBounds.Height <= 1)
                return list;

            IntPtr cur = NativeMethods.GetWindow(targetHwnd, NativeMethods.GW_HWNDPREV);
            int guard = 0;
            while (cur != IntPtr.Zero && guard++ < 512)
            {
                if (NativeMethods.IsWindowVisible(cur) && !NativeMethods.IsIconic(cur) && !IsCloaked(cur))
                {
                    NativeMethods.GetWindowThreadProcessId(cur, out uint ownerPid);
                    if ((int)ownerPid == pid && (int)ownerPid != _myPid)
                    {
                        uint ex = unchecked((uint)NativeMethods.GetWindowLongW(cur, NativeMethods.GWL_EXSTYLE));
                        if ((ex & NativeMethods.WS_EX_TRANSPARENT) == 0)
                        {
                            var raw = GetRawWindowBounds(cur);
                            var ext = GetShadowlessBounds(cur);
                            if (ext.IsEmpty) ext = raw;
                            if (ext.Width >= 20 && ext.Height >= 20 && ext.IntersectsWith(targetBounds))
                            {
                                list.Add((cur, raw, ext));
                            }
                        }
                    }
                }
                cur = NativeMethods.GetWindow(cur, NativeMethods.GW_HWNDPREV);
            }

            // GW_HWNDPREV walked frontward; reverse so callers paint back-to-front
            list.Reverse();
            return list;
        }

        /// <summary>
        /// Same-PID hit-testing: returns the frontmost visible window (floating panel, dialog, or popup menu)
        /// owned by `pid` that contains `pt`. Prevents clicks from punching through floating panels into the main window.
        /// </summary>
        public (IntPtr hwnd, Rectangle bounds, bool isPopup) TopmostWindowOfPid(int pid, Point pt, IntPtr fallbackHwnd, Rectangle fallbackBounds)
        {
            if (pid <= 0) return (fallbackHwnd, fallbackBounds, false);
            IntPtr hitHwnd = IntPtr.Zero;
            Rectangle hitBounds = Rectangle.Empty;
            bool hitPopup = false;

            NativeMethods.EnumWindows((hwnd, _) =>
            {
                if (!NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd) || IsCloaked(hwnd))
                    return true;
                NativeMethods.GetWindowThreadProcessId(hwnd, out uint ownerPid);
                if ((int)ownerPid != pid || (int)ownerPid == _myPid) return true;

                uint ex = unchecked((uint)NativeMethods.GetWindowLongW(hwnd, NativeMethods.GWL_EXSTYLE));
                if ((ex & NativeMethods.WS_EX_TRANSPARENT) != 0) return true;

                var b = GetShadowlessBounds(hwnd);
                if (b.Width < 24 || b.Height < 24) return true;
                if (b.Contains(pt))
                {
                    hitHwnd = hwnd;
                    hitBounds = b;
                    hitPopup = IsPopupWindow(hwnd, GetWindowClassName(hwnd), b);
                    return false; // EnumWindows iterates strictly front-to-back
                }
                return true;
            }, IntPtr.Zero);

            return hitHwnd != IntPtr.Zero ? (hitHwnd, hitBounds, hitPopup) : (fallbackHwnd, fallbackBounds, false);
        }

        /// <summary>
        /// Detects an active transient popup menu / QComboBox / QMenu / Win32 menu belonging to `pid`.
        /// </summary>
        public (IntPtr hwnd, Rectangle bounds)? ActivePopupWindowOfPid(int pid)
        {
            if (pid <= 0) return null;
            (IntPtr hwnd, Rectangle bounds)? found = null;

            NativeMethods.EnumWindows((hwnd, _) =>
            {
                if (!NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd) || IsCloaked(hwnd))
                    return true;
                NativeMethods.GetWindowThreadProcessId(hwnd, out uint ownerPid);
                if ((int)ownerPid != pid || (int)ownerPid == _myPid) return true;

                uint ex = unchecked((uint)NativeMethods.GetWindowLongW(hwnd, NativeMethods.GWL_EXSTYLE));
                if ((ex & NativeMethods.WS_EX_TRANSPARENT) != 0) return true;

                var b = GetShadowlessBounds(hwnd);
                if (b.Width < 32 || b.Height < 20) return true;

                string cls = GetWindowClassName(hwnd);
                if (IsPopupWindow(hwnd, cls, b))
                {
                    found = (hwnd, b);
                    return false;
                }
                return true;
            }, IntPtr.Zero);

            return found;
        }

        /// <summary>Returns the current foreground application's process name and path (for PolicyGuard checks in screen mode).</summary>
        public (string appName, string processPath)? ForegroundAppInfo()
        {
            IntPtr fg = NativeMethods.GetForegroundWindow();
            if (fg == IntPtr.Zero) return null;
            NativeMethods.GetWindowThreadProcessId(fg, out uint pidU);
            if (pidU == 0) return null;
            try
            {
                using var p = Process.GetProcessById((int)pidU);
                string path = "";
                try { path = p.MainModule?.FileName ?? ""; } catch { }
                return (p.ProcessName, path);
            }
            catch
            {
                return null;
            }
        }

        public double VisibleFraction(IntPtr hwnd, Rectangle bounds)
        {
            if (hwnd == IntPtr.Zero || bounds.Width <= 1 || bounds.Height <= 1) return 0.0;
            if (!NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd) || IsCloaked(hwnd)) return 0.0;

            var occluders = OccludingRects(hwnd, bounds);
            if (occluders.Count == 0) return 1.0;

            int visible = 0;
            for (int iy = 0; iy < 10; iy++)
            {
                for (int ix = 0; ix < 10; ix++)
                {
                    int px = bounds.X + (int)((ix + 0.5) / 10.0 * bounds.Width);
                    int py = bounds.Y + (int)((iy + 0.5) / 10.0 * bounds.Height);
                    bool covered = false;
                    for (int k = 0; k < occluders.Count; k++)
                    {
                        if (occluders[k].Contains(px, py)) { covered = true; break; }
                    }
                    if (!covered) visible++;
                }
            }
            return visible / 100.0;
        }

        public List<WindowInfo> ListWindows(string? appFilter = null, bool includeOffscreen = false)
        {
            var display = PrimaryDisplayBounds();
            double dw = Math.Max(display.Width, 1);
            double dh = Math.Max(display.Height, 1);
            IntPtr fgHwnd = NativeMethods.GetForegroundWindow();
            NativeMethods.GetWindowThreadProcessId(fgHwnd, out uint fgPid);

            string? filterLower = string.IsNullOrWhiteSpace(appFilter) ? null : appFilter.Trim().ToLowerInvariant();
            var procCache = new Dictionary<int, (string name, string path)>();
            var appMatchedResults = new List<WindowInfo>();
            var titleOnlyResults = new List<WindowInfo>();

            var noiseClasses = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd",
                "Windows.UI.Core.CoreWindow", "DummyDWMListenerWindow", "EdgeUiInputTopWndClass"
            };

            NativeMethods.EnumWindows((hwnd, _) =>
            {
                bool visible = NativeMethods.IsWindowVisible(hwnd);
                bool iconic = NativeMethods.IsIconic(hwnd);
                bool cloaked = IsCloaked(hwnd);
                bool onScreen = visible && !iconic && !cloaked;

                if (!includeOffscreen && !onScreen) return true;

                int ex = NativeMethods.GetWindowLongW(hwnd, NativeMethods.GWL_EXSTYLE);
                bool isTool = (ex & (int)NativeMethods.WS_EX_TOOLWINDOW) != 0;
                if (!includeOffscreen && isTool && filterLower == null) return true;

                NativeMethods.GetWindowThreadProcessId(hwnd, out uint pidU);
                int pid = (int)pidU;
                if (pid == _myPid || pid == 0) return true;

                var clsSb = new StringBuilder(128);
                NativeMethods.GetClassNameW(hwnd, clsSb, clsSb.Capacity);
                string cls = clsSb.ToString();
                if (filterLower == null && noiseClasses.Contains(cls)) return true;

                var bounds = GetShadowlessBounds(hwnd);
                if (bounds.Width < 80 || bounds.Height < 80) return true;
                if (isTool && !includeOffscreen && (bounds.Width < 120 || bounds.Height < 100)) return true;

                int titleLen = NativeMethods.GetWindowTextLengthW(hwnd);
                var titleSb = new StringBuilder(Math.Max(titleLen + 2, 2));
                if (titleLen > 0) NativeMethods.GetWindowTextW(hwnd, titleSb, titleSb.Capacity);
                string title = titleSb.ToString();

                if (!includeOffscreen && string.IsNullOrWhiteSpace(title)) return true;

                if (!procCache.TryGetValue(pid, out var pInfo))
                {
                    try
                    {
                        using var p = Process.GetProcessById(pid);
                        string pName = p.ProcessName;
                        string pPath = "";
                        try { pPath = p.MainModule?.FileName ?? ""; } catch { }
                        pInfo = (pName, pPath);
                    }
                    catch
                    {
                        pInfo = ("Unknown", "");
                    }
                    procCache[pid] = pInfo;
                }

                bool matchedAppName = true;
                if (filterLower != null)
                {
                    bool appHit = pInfo.name.ToLowerInvariant().Contains(filterLower)
                        || pInfo.path.ToLowerInvariant().Contains(filterLower);
                    bool titleHit = title.ToLowerInvariant().Contains(filterLower);
                    if (!appHit && !titleHit) return true;
                    matchedAppName = appHit;
                }

                int x1 = (int)Math.Round((bounds.Left - display.Left) / dw * 1000.0);
                int y1 = (int)Math.Round((bounds.Top - display.Top) / dh * 1000.0);
                int x2 = (int)Math.Round((bounds.Right - display.Left) / dw * 1000.0);
                int y2 = (int)Math.Round((bounds.Bottom - display.Top) / dh * 1000.0);

                var info = new WindowInfo
                {
                    WindowID = hwnd.ToInt64(),
                    Pid = pid,
                    AppName = pInfo.name,
                    ProcessPath = pInfo.path,
                    Title = title,
                    Bounds = bounds,
                    BoundsNorm = new[] { x1, y1, x2, y2 },
                    IsOnScreen = onScreen,
                    IsFrontmost = hwnd == fgHwnd || pidU == fgPid,
                    IsFloating = isTool
                };
                if (matchedAppName) appMatchedResults.Add(info);
                else titleOnlyResults.Add(info);
                return true;
            }, IntPtr.Zero);

            var results = appMatchedResults.Count > 0 ? appMatchedResults : titleOnlyResults;
            results.Sort((a, b) =>
            {
                if (a.IsFrontmost != b.IsFrontmost) return a.IsFrontmost ? -1 : 1;
                if (a.IsOnScreen != b.IsOnScreen) return a.IsOnScreen ? -1 : 1;
                long areaA = (long)a.Bounds.Width * a.Bounds.Height;
                long areaB = (long)b.Bounds.Width * b.Bounds.Height;
                return areaB.CompareTo(areaA);
            });
            return results;
        }

        public WindowInfo? FindWindow(long? windowId, string? app)
        {
            if (windowId.HasValue && windowId.Value != 0)
            {
                return ListWindows(null, includeOffscreen: true).FirstOrDefault(w => w.WindowID == windowId.Value);
            }
            if (!string.IsNullOrWhiteSpace(app))
            {
                string q = app.Trim().ToLowerInvariant();
                var candidates = ListWindows(app, includeOffscreen: true);
                var exact = candidates.Where(w => w.AppName.ToLowerInvariant() == q).ToList();
                var appSub = candidates.Where(w => w.AppName.ToLowerInvariant().Contains(q) || w.ProcessPath.ToLowerInvariant().Contains(q)).ToList();
                var pool = exact.Count > 0 ? exact : (appSub.Count > 0 ? appSub : candidates);
                return pool
                    .OrderByDescending(w => w.IsOnScreen)
                    .ThenBy(w => w.IsFloating ? 1 : 0)
                    .ThenByDescending(w => (long)w.Bounds.Width * w.Bounds.Height)
                    .FirstOrDefault();
            }
            return null;
        }

        public (bool ok, string message, int? pid) LaunchApp(string nameOrPath, bool background)
        {
            string target = ResolveExecutable(nameOrPath);
            IntPtr prevFg = background ? NativeMethods.GetForegroundWindow() : IntPtr.Zero;

            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = target,
                    UseShellExecute = true,
                    WindowStyle = background ? ProcessWindowStyle.Normal : ProcessWindowStyle.Normal
                };
                var proc = Process.Start(psi);
                if (background && prevFg != IntPtr.Zero)
                {
                    // Restore user's foreground window once launched app maps
                    ThreadPool.QueueUserWorkItem(_ =>
                    {
                        Thread.Sleep(250);
                        NativeMethods.SetForegroundWindow(prevFg);
                    });
                }
                return (true, $"Launched '{nameOrPath}' (background={background})", proc?.Id);
            }
            catch (Exception ex)
            {
                return (false, $"Failed to launch '{nameOrPath}': {ex.Message}", null);
            }
        }

        private static string ResolveExecutable(string raw)
        {
            string trimmed = raw.Trim();
            if (File.Exists(trimmed)) return trimmed;
            var aliases = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
            {
                ["calculator"] = "calc.exe",
                ["calc"] = "calc.exe",
                ["notepad"] = "notepad.exe",
                ["explorer"] = "explorer.exe",
                ["paint"] = "mspaint.exe",
                ["cmd"] = "cmd.exe",
                ["powershell"] = "powershell.exe",
                ["terminal"] = "wt.exe",
                ["settings"] = "ms-settings:",
                ["chrome"] = "chrome.exe",
                ["edge"] = "msedge.exe",
                ["firefox"] = "firefox.exe",
                ["code"] = "code.exe",
                ["vscode"] = "code.exe"
            };
            if (aliases.TryGetValue(trimmed, out var mapped)) return mapped;

            if (trimmed.Equals("blender", StringComparison.OrdinalIgnoreCase))
            {
                string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                string bf = Path.Combine(pf, "Blender Foundation");
                if (Directory.Exists(bf))
                {
                    var found = Directory.GetDirectories(bf)
                        .OrderByDescending(d => d)
                        .Select(d => Path.Combine(d, "blender.exe"))
                        .FirstOrDefault(File.Exists);
                    if (found != null) return found;
                }
            }
            return trimmed;
        }

        public (bool ok, string message) FocusWindow(long? windowId, string? app)
        {
            var win = FindWindow(windowId, app);
            if (win == null) return (false, "Target window not found");
            var hwnd = new IntPtr(win.WindowID);
            if (NativeMethods.IsIconic(hwnd))
                NativeMethods.ShowWindow(hwnd, NativeMethods.SW_RESTORE);
            NativeMethods.BringWindowToTop(hwnd);
            NativeMethods.SetForegroundWindow(hwnd);
            return (true, $"Focused {win.AppName} (wid={win.WindowID})");
        }

        public (bool ok, string message) MoveResizeWindow(long? windowId, string? app, double[] normBounds)
        {
            if (normBounds.Length != 4) return (false, "bounds must be [x1, y1, x2, y2] in 0..1000");
            var win = FindWindow(windowId, app);
            if (win == null) return (false, "Target window not found");

            var display = PrimaryDisplayBounds();
            int x = display.Left + (int)Math.Round(normBounds[0] / 1000.0 * display.Width);
            int y = display.Top + (int)Math.Round(normBounds[1] / 1000.0 * display.Height);
            int w = Math.Max(120, (int)Math.Round((normBounds[2] - normBounds[0]) / 1000.0 * display.Width));
            int h = Math.Max(100, (int)Math.Round((normBounds[3] - normBounds[1]) / 1000.0 * display.Height));

            var hwnd = new IntPtr(win.WindowID);
            bool ok = NativeMethods.SetWindowPos(hwnd, IntPtr.Zero, x, y, w, h,
                NativeMethods.SWP_NOZORDER | NativeMethods.SWP_NOACTIVATE);
            return ok
                ? (true, $"Moved/resized {win.AppName} (wid={win.WindowID})")
                : (false, $"SetWindowPos failed for {win.AppName} (wid={win.WindowID})");
        }

        /// <summary>Invokes a window's menu bar item by path (e.g. ["File", "Save"]) via Windows COM UI Automation.</summary>
        public (bool ok, string detail) InvokeMenuBar(IntPtr hwnd, string[] path)
        {
            var steps = path.Select(s => s.Trim()).Where(s => s.Length > 0).ToArray();
            if (steps.Length == 0) return (false, "Empty menu path");

            try
            {
                var uia = UIA.Create();
                if (uia == null) return (false, "Could not initialize COM CUIAutomation");
                var root = uia.ElementFromHandle(hwnd);
                if (root == null) return (false, "Could not bind UIAutomation root for window");

                var menuBarCond = uia.CreatePropertyCondition(UIA.UIA_ControlTypePropertyId, UIA.UIA_MenuBarControlTypeId);
                var menuBar = root.FindFirst(UIA.TreeScope_Descendants, menuBarCond);
                if (menuBar == null) return (false, "Window has no accessible UIA MenuBar");

                static string Norm(string s) => s.Trim().Replace("&", "").Replace("…", "").Replace("...", "").Trim().ToLowerInvariant();

                UIA.IUIAutomationElement container = menuBar;
                var menuItemCond = uia.CreatePropertyCondition(UIA.UIA_ControlTypePropertyId, UIA.UIA_MenuItemControlTypeId);
                var menuCond = uia.CreatePropertyCondition(UIA.UIA_ControlTypePropertyId, UIA.UIA_MenuControlTypeId);
                var matched = new List<string>();

                for (int i = 0; i < steps.Length; i++)
                {
                    string q = Norm(steps[i]);
                    var items = container.FindAll(UIA.TreeScope_Children, menuItemCond);
                    var list = new List<(UIA.IUIAutomationElement el, string name, string norm)>();
                    if (items != null)
                    {
                        for (int k = 0; k < items.Length; k++)
                        {
                            var el = items.GetElement(k);
                            string name = el.CurrentName ?? "";
                            if (!string.IsNullOrWhiteSpace(name)) list.Add((el, name, Norm(name)));
                        }
                    }

                    var hit = list.FirstOrDefault(x => x.norm == q);
                    if (hit.el == null) hit = list.FirstOrDefault(x => x.norm.StartsWith(q));
                    if (hit.el == null) hit = list.FirstOrDefault(x => x.norm.Contains(q));

                    if (hit.el == null)
                    {
                        string avail = string.Join(", ", list.Take(12).Select(x => x.name));
                        return (false, $"Menu item '{steps[i]}' not found (available: {avail})");
                    }

                    matched.Add(hit.name);

                    if (i == steps.Length - 1)
                    {
                        if (hit.el.CurrentIsEnabled == 0)
                            return (false, $"Menu item '{string.Join(" › ", matched)}' is disabled");

                        if (hit.el.GetCurrentPattern(UIA.UIA_InvokePatternId) is UIA.IUIAutomationInvokePattern inv)
                        {
                            inv.Invoke();
                            return (true, string.Join(" › ", matched));
                        }
                        if (hit.el.GetCurrentPattern(UIA.UIA_TogglePatternId) is UIA.IUIAutomationTogglePattern tog)
                        {
                            tog.Toggle();
                            return (true, string.Join(" › ", matched));
                        }
                        return (false, $"Menu item '{string.Join(" › ", matched)}' does not support InvokePattern");
                    }

                    if (hit.el.GetCurrentPattern(UIA.UIA_ExpandCollapsePatternId) is UIA.IUIAutomationExpandCollapsePattern exp)
                    {
                        exp.Expand();
                        Thread.Sleep(45);
                    }
                    var subMenu = hit.el.FindFirst(UIA.TreeScope_Children, menuCond);
                    container = subMenu ?? hit.el;
                }
                return (false, "Menu traversal ended unexpectedly");
            }
            catch (Exception ex)
            {
                return (false, $"UIA menu invocation failed: {ex.Message}");
            }
        }

        public List<AXHint> CollectCompactAXHints(IntPtr hwnd, ViewportState viewport, int maxHints = 60)
        {
            var hints = new List<AXHint>();
            try
            {
                var uia = UIA.Create();
                var root = uia?.ElementFromHandle(hwnd);
                if (uia == null || root == null) return hints;

                var interesting = new HashSet<int>
                {
                    UIA.UIA_ButtonControlTypeId, UIA.UIA_EditControlTypeId, UIA.UIA_CheckBoxControlTypeId,
                    UIA.UIA_RadioButtonControlTypeId, UIA.UIA_ComboBoxControlTypeId, UIA.UIA_TabItemControlTypeId,
                    UIA.UIA_HyperlinkControlTypeId, UIA.UIA_MenuItemControlTypeId, UIA.UIA_SliderControlTypeId,
                    UIA.UIA_SplitButtonControlTypeId, UIA.UIA_ListItemControlTypeId
                };

                var walker = uia.ControlViewWalker;
                var queue = new Queue<(UIA.IUIAutomationElement el, int depth)>();
                queue.Enqueue((root, 0));
                int visited = 0;

                while (queue.Count > 0 && hints.Count < maxHints && visited < 700)
                {
                    var (el, depth) = queue.Dequeue();
                    visited++;

                    int ct;
                    UIA.tagRECT rect;
                    string name;
                    try
                    {
                        ct = el.CurrentControlType;
                        rect = el.CurrentBoundingRectangle;
                        name = el.CurrentName ?? "";
                    }
                    catch { continue; }

                    int rw = rect.right - rect.left;
                    int rh = rect.bottom - rect.top;
                    if (interesting.Contains(ct) && rw >= 6 && rh >= 6)
                    {
                        var center = viewport.ToFrameNorm(new Point(rect.left + rw / 2, rect.top + rh / 2));
                        if (center.X >= 0 && center.X <= 1000 && center.Y >= 0 && center.Y <= 1000)
                        {
                            var tl = viewport.ToFrameNorm(new Point(rect.left, rect.top));
                            var br = viewport.ToFrameNorm(new Point(rect.right, rect.bottom));
                            string clean = name.Trim();
                            if (clean.Length > 50) clean = clean.Substring(0, 50);
                            hints.Add(new AXHint
                            {
                                Role = UIA.ControlTypeName(ct),
                                Title = clean,
                                NormX = (int)Math.Round(center.X),
                                NormY = (int)Math.Round(center.Y),
                                BoundsNorm = new[]
                                {
                                    Math.Max(0, (int)Math.Round(tl.X)),
                                    Math.Max(0, (int)Math.Round(tl.Y)),
                                    Math.Min(1000, (int)Math.Round(br.X)),
                                    Math.Min(1000, (int)Math.Round(br.Y))
                                }
                            });
                        }
                    }

                    if (depth < 8)
                    {
                        try
                        {
                            var child = walker.GetFirstChildElement(el);
                            int cCount = 0;
                            while (child != null && cCount++ < 50)
                            {
                                queue.Enqueue((child, depth + 1));
                                child = walker.GetNextSiblingElement(child);
                            }
                        }
                        catch { }
                    }
                }
            }
            catch { }
            return hints;
        }
    }
}
