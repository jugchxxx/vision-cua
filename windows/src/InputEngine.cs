using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;

namespace VisionCUA
{
    internal sealed class KillSwitch
    {
        public static readonly KillSwitch Shared = new KillSwitch();

        /// <summary>Magic tag ("VCUA") stamped on VisionCUA synthetic SendInput mouse events so WH_MOUSE_LL distinguishes human mouse takeover.</summary>
        public static readonly UIntPtr SyntheticEventMagic = new UIntPtr(0x56435541);

        private readonly object _lock = new object();
        private bool _started = false;
        private bool _aborted = false;
        private string? _abortReason = null;
        private long _lastEscMs = 0;

        // Foreground physical mouse-move takeover detector (mirrors macOS v0.2.9 / Codex behavior)
        private bool _armForegroundMouseAbort = false;
        private bool _hasLastMousePt = false;
        private NativeMethods.POINT _lastMousePt;
        private long _lastMouseMoveMs = 0;
        private double _mouseAccumPx = 0.0;

        private NativeMethods.LowLevelHookProc? _kbHookProc;
        private NativeMethods.LowLevelHookProc? _mouseHookProc;
        private IntPtr _kbHookHandle = IntPtr.Zero;
        private IntPtr _mouseHookHandle = IntPtr.Zero;

        private KillSwitch() { }

        public void EnsureStarted()
        {
            lock (_lock)
            {
                if (_started) return;
                _started = true;
            }

            var t = new Thread(() =>
            {
                _kbHookProc = KbHookCallback;
                _mouseHookProc = MouseHookCallback;
                IntPtr hMod = NativeMethods.GetModuleHandleW(null);
                _kbHookHandle = NativeMethods.SetWindowsHookExW(NativeMethods.WH_KEYBOARD_LL, _kbHookProc, hMod, 0);
                _mouseHookHandle = NativeMethods.SetWindowsHookExW(NativeMethods.WH_MOUSE_LL, _mouseHookProc, hMod, 0);
                if (_kbHookHandle != IntPtr.Zero || _mouseHookHandle != IntPtr.Zero)
                {
                    while (NativeMethods.GetMessageW(out var msg, IntPtr.Zero, 0, 0) > 0)
                    {
                        NativeMethods.TranslateMessage(ref msg);
                        NativeMethods.DispatchMessageW(ref msg);
                    }
                }
            })
            { IsBackground = true };
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
        }

        private IntPtr KbHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && (wParam == (IntPtr)NativeMethods.WM_KEYDOWN || wParam == (IntPtr)NativeMethods.WM_SYSKEYDOWN))
            {
                var kb = Marshal.PtrToStructure<NativeMethods.KBDLLHOOKSTRUCT>(lParam);
                if (kb.vkCode == NativeMethods.VK_ESCAPE)
                {
                    long now = Environment.TickCount64;
                    lock (_lock)
                    {
                        if (now - _lastEscMs < 450)
                        {
                            _aborted = true;
                            _abortReason = "double_esc";
                        }
                        _lastEscMs = now;
                    }
                }
            }
            return NativeMethods.CallNextHookEx(_kbHookHandle, nCode, wParam, lParam);
        }

        private IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && wParam == (IntPtr)NativeMethods.WM_MOUSEMOVE)
            {
                var ms = Marshal.PtrToStructure<NativeMethods.MSLLHOOKSTRUCT>(lParam);
                // Ignore our own synthetic SendInput pointer movements stamped with SyntheticEventMagic
                if (ms.dwExtraInfo != SyntheticEventMagic)
                {
                    long now = Environment.TickCount64;
                    lock (_lock)
                    {
                        if (_armForegroundMouseAbort && !_aborted)
                        {
                            if (!_hasLastMousePt || (now - _lastMouseMoveMs) > 600)
                            {
                                _lastMousePt = ms.pt;
                                _hasLastMousePt = true;
                                _mouseAccumPx = 0.0;
                                _lastMouseMoveMs = now;
                            }
                            else
                            {
                                double dx = ms.pt.X - _lastMousePt.X;
                                double dy = ms.pt.Y - _lastMousePt.Y;
                                _mouseAccumPx += Math.Sqrt(dx * dx + dy * dy);
                                _lastMousePt = ms.pt;
                                _lastMouseMoveMs = now;
                                if (_mouseAccumPx >= 48.0)
                                {
                                    _aborted = true;
                                    _abortReason = "mouse_move";
                                }
                            }
                        }
                    }
                }
            }
            return NativeMethods.CallNextHookEx(_mouseHookHandle, nCode, wParam, lParam);
        }

        public void Reset()
        {
            lock (_lock)
            {
                _aborted = false;
                _abortReason = null;
                _armForegroundMouseAbort = false;
                _hasLastMousePt = false;
                _mouseAccumPx = 0.0;
            }
        }

        public void ArmForegroundMouseAbort(bool armed)
        {
            lock (_lock)
            {
                _armForegroundMouseAbort = armed;
                _hasLastMousePt = false;
                _mouseAccumPx = 0.0;
            }
        }

        public bool IsAborted() { lock (_lock) { return _aborted; } }
        public string? AbortReason() { lock (_lock) { return _abortReason; } }
    }

    internal sealed class InputEngine
    {
        public static readonly InputEngine Shared = new InputEngine();
        private InputEngine() { }

        public Point? CurrentCursorLocation() =>
            NativeMethods.GetCursorPos(out var pt) ? new Point(pt.X, pt.Y) : null;

        public void RestoreCursor(Point pt) =>
            NativeMethods.SetCursorPos(pt.X, pt.Y);

        private static (IntPtr targetHwnd, Point clientPt) ResolveTargetChild(IntPtr rootHwnd, Point globalPt)
        {
            var pt = new NativeMethods.POINT(globalPt.X, globalPt.Y);
            NativeMethods.ScreenToClient(rootHwnd, ref pt);
            IntPtr child = NativeMethods.ChildWindowFromPointEx(rootHwnd, pt, 0x0003); // skip invisible/disabled
            if (child != IntPtr.Zero && child != rootHwnd)
            {
                var cPt = new NativeMethods.POINT(globalPt.X, globalPt.Y);
                NativeMethods.ScreenToClient(child, ref cPt);
                return (child, new Point(cPt.X, cPt.Y));
            }
            return (rootHwnd, new Point(pt.X, pt.Y));
        }

        private static int ModifiersToMK(IEnumerable<string> modifiers)
        {
            int mk = 0;
            foreach (var raw in modifiers)
            {
                switch (raw.ToLowerInvariant())
                {
                    case "shift": mk |= NativeMethods.MK_SHIFT; break;
                    case "ctrl": case "control": case "cmd": case "command": mk |= NativeMethods.MK_CONTROL; break;
                }
            }
            return mk;
        }

        private static List<ushort> ParseModifierVKs(IEnumerable<string> modifiers)
        {
            var list = new List<ushort>();
            foreach (var raw in modifiers)
            {
                switch (raw.ToLowerInvariant())
                {
                    case "shift": list.Add(0x10); break;
                    case "ctrl": case "control": list.Add(0x11); break;
                    case "alt": case "opt": case "option": list.Add(0x12); break;
                    case "win": case "meta": case "super": case "cmd": case "command": list.Add(0x5B); break;
                }
            }
            return list;
        }

        // MARK: - Click (Tier 1: UIA, Tier 2: Background PostMessageW, Tier 3: Foreground SendInput)

        public StepOutcome Click(
            Point point,
            string button = "left",
            int count = 1,
            string[]? modifiers = null,
            bool background = true,
            IntPtr hwnd = default,
            int pid = 0,
            string method = "auto")
        {
            string btn = button.ToLowerInvariant();
            int clicks = Math.Clamp(count, 1, 3);
            var mods = modifiers ?? Array.Empty<string>();

            if (background && hwnd != IntPtr.Zero)
            {
                // Tier 1: Silent UI Automation Invoke/Toggle/Selection (skips non-clickable containers & Qt-tricky CheckBox/ComboBox in auto mode)
                if (btn == "left" && clicks == 1 && mods.Length == 0 && method != "event")
                {
                    var uia = TryBackgroundUIAClick(point, pid, hwnd, method);
                    if (uia != null) return uia;
                    if (method == "ax")
                        return new StepOutcome { Op = "click", Ok = false, Backend = "uia_miss", Detail = "No invokable UIA element at coordinate" };
                }

                // Tier 2: Window-bound Win32 PostMessageW (never moves hardware cursor or raises window!)
                var (target, cPt) = ResolveTargetChild(hwnd, point);
                IntPtr lParam = NativeMethods.MakeLParam(cPt.X, cPt.Y);
                int mkMods = ModifiersToMK(mods);

                (uint downMsg, uint upMsg, uint dblMsg, int mkBtn) = btn switch
                {
                    "right" => (NativeMethods.WM_RBUTTONDOWN, NativeMethods.WM_RBUTTONUP, NativeMethods.WM_RBUTTONDBLCLK, NativeMethods.MK_RBUTTON),
                    "middle" => (NativeMethods.WM_MBUTTONDOWN, NativeMethods.WM_MBUTTONUP, NativeMethods.WM_MBUTTONDBLCLK, NativeMethods.MK_MBUTTON),
                    _ => (NativeMethods.WM_LBUTTONDOWN, NativeMethods.WM_LBUTTONUP, NativeMethods.WM_LBUTTONDBLCLK, NativeMethods.MK_LBUTTON)
                };

                NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEMOVE, new IntPtr(mkMods), lParam);
                Thread.Sleep(14);

                for (int i = 1; i <= clicks; i++)
                {
                    uint msg = (i == 2) ? dblMsg : downMsg;
                    NativeMethods.PostMessageW(target, msg, new IntPtr(mkMods | mkBtn), lParam);
                    Thread.Sleep(24);
                    NativeMethods.PostMessageW(target, upMsg, new IntPtr(mkMods), lParam);
                    if (i < clicks) Thread.Sleep(30);
                }

                return new StepOutcome
                {
                    Op = "click",
                    Ok = true,
                    Backend = "win32_post",
                    Detail = $"{btn}x{clicks} @({point.X},{point.Y})"
                };
            }

            // Tier 3: Foreground SendInput
            return SendForegroundClick(point, btn, clicks, mods);
        }

        private static StepOutcome? TryBackgroundUIAClick(Point pt, int expectedPid, IntPtr expectedHwnd, string method)
        {
            try
            {
                var uia = UIA.Create();
                var el = uia?.ElementFromPoint(new UIA.tagPOINT { x = pt.X, y = pt.Y });
                if (uia == null || el == null) return null;
                if (expectedPid != 0 && el.CurrentProcessId != expectedPid) return null;

                // Window-ownership guard: if the element exposes a native HWND, ensure its root belongs to expectedHwnd
                if (expectedHwnd != IntPtr.Zero)
                {
                    IntPtr elHwnd = el.CurrentNativeWindowHandle;
                    if (elHwnd != IntPtr.Zero)
                    {
                        IntPtr elRoot = NativeMethods.GetAncestor(elHwnd, NativeMethods.GA_ROOT);
                        if (elRoot != IntPtr.Zero && elRoot != expectedHwnd) return null;
                    }
                }

                var skipRoles = new HashSet<int>
                {
                    UIA.UIA_WindowControlTypeId, UIA.UIA_PaneControlTypeId, UIA.UIA_DocumentControlTypeId,
                    UIA.UIA_GroupControlTypeId, UIA.UIA_TextControlTypeId, UIA.UIA_ImageControlTypeId,
                    UIA.UIA_HeaderControlTypeId, UIA.UIA_TableControlTypeId, UIA.UIA_ListControlTypeId,
                    UIA.UIA_DataGridControlTypeId, UIA.UIA_ScrollBarControlTypeId, UIA.UIA_CustomControlTypeId
                };

                // In method="auto", Qt/custom CheckBox/RadioButton/ComboBox often flip only visual ToggleState via UIA
                // without firing clicked() slots or opening dropdown popups — let Tier 2 win32_post handle them directly!
                bool preferWin32ForToggles = method != "ax";

                var walker = uia.ControlViewWalker;
                UIA.IUIAutomationElement? cur = el;
                for (int depth = 0; depth < 4 && cur != null; depth++)
                {
                    int ct = cur.CurrentControlType;
                    string role = UIA.ControlTypeName(ct);
                    string name = cur.CurrentName ?? "";

                    if (preferWin32ForToggles && (ct == UIA.UIA_CheckBoxControlTypeId
                        || ct == UIA.UIA_RadioButtonControlTypeId
                        || ct == UIA.UIA_ComboBoxControlTypeId))
                    {
                        return null;
                    }

                    if (ct == UIA.UIA_EditControlTypeId)
                    {
                        try { cur.SetFocus(); return new StepOutcome { Op = "click", Ok = true, Backend = "uia_focus", Detail = $"{role} {name}".Trim() }; }
                        catch { }
                    }

                    if (!skipRoles.Contains(ct))
                    {
                        if (cur.GetCurrentPattern(UIA.UIA_InvokePatternId) is UIA.IUIAutomationInvokePattern inv)
                        {
                            inv.Invoke();
                            return new StepOutcome { Op = "click", Ok = true, Backend = "uia_invoke", Detail = $"{role} {name}".Trim() };
                        }
                        if (cur.GetCurrentPattern(UIA.UIA_TogglePatternId) is UIA.IUIAutomationTogglePattern tog)
                        {
                            tog.Toggle();
                            return new StepOutcome { Op = "click", Ok = true, Backend = "uia_toggle", Detail = $"{role} {name}".Trim() };
                        }
                        if (cur.GetCurrentPattern(UIA.UIA_SelectionItemPatternId) is UIA.IUIAutomationSelectionItemPattern sel)
                        {
                            sel.Select();
                            return new StepOutcome { Op = "click", Ok = true, Backend = "uia_select", Detail = $"{role} {name}".Trim() };
                        }
                    }

                    cur = walker.GetParentElement(cur);
                }
            }
            catch { }
            return null;
        }

        private static (int ax, int ay) ToAbsoluteSendInput(Point pt)
        {
            var virt = WindowManager.Shared.VirtualDisplayBounds();
            int ax = (int)Math.Round((pt.X - virt.Left) * 65535.0 / Math.Max(virt.Width - 1, 1));
            int ay = (int)Math.Round((pt.Y - virt.Top) * 65535.0 / Math.Max(virt.Height - 1, 1));
            return (Math.Clamp(ax, 0, 65535), Math.Clamp(ay, 0, 65535));
        }

        private static void SendMouseEvent(Point pt, uint flags, uint mouseData = 0)
        {
            var (ax, ay) = ToAbsoluteSendInput(pt);
            var inp = new NativeMethods.INPUT
            {
                type = NativeMethods.INPUT_MOUSE,
                U = new NativeMethods.INPUTUNION
                {
                    mi = new NativeMethods.MOUSEINPUT
                    {
                        dx = ax,
                        dy = ay,
                        mouseData = mouseData,
                        dwFlags = flags | NativeMethods.MOUSEEVENTF_ABSOLUTE | NativeMethods.MOUSEEVENTF_VIRTUALDESK,
                        dwExtraInfo = KillSwitch.SyntheticEventMagic
                    }
                }
            };
            NativeMethods.SendInput(1, new[] { inp }, NativeMethods.INPUT.Size);
        }

        private static void SendVk(ushort vk, bool keyUp)
        {
            uint flags = keyUp ? NativeMethods.KEYEVENTF_KEYUP : 0;
            if (IsExtendedVk(vk)) flags |= NativeMethods.KEYEVENTF_EXTENDEDKEY;
            var inp = new NativeMethods.INPUT
            {
                type = NativeMethods.INPUT_KEYBOARD,
                U = new NativeMethods.INPUTUNION
                {
                    ki = new NativeMethods.KEYBDINPUT
                    {
                        wVk = vk,
                        wScan = (ushort)NativeMethods.MapVirtualKeyW(vk, 0),
                        dwFlags = flags
                    }
                }
            };
            NativeMethods.SendInput(1, new[] { inp }, NativeMethods.INPUT.Size);
        }

        private static StepOutcome SendForegroundClick(Point pt, string btn, int clicks, string[] mods)
        {
            var modVks = ParseModifierVKs(mods);
            (uint downF, uint upF) = btn switch
            {
                "right" => (NativeMethods.MOUSEEVENTF_RIGHTDOWN, NativeMethods.MOUSEEVENTF_RIGHTUP),
                "middle" => (NativeMethods.MOUSEEVENTF_MIDDLEDOWN, NativeMethods.MOUSEEVENTF_MIDDLEUP),
                _ => (NativeMethods.MOUSEEVENTF_LEFTDOWN, NativeMethods.MOUSEEVENTF_LEFTUP)
            };

            foreach (var vk in modVks) SendVk(vk, false);
            SendMouseEvent(pt, NativeMethods.MOUSEEVENTF_MOVE);
            Thread.Sleep(12);
            for (int i = 0; i < clicks; i++)
            {
                SendMouseEvent(pt, downF);
                Thread.Sleep(24);
                SendMouseEvent(pt, upF);
                if (i + 1 < clicks) Thread.Sleep(35);
            }
            for (int i = modVks.Count - 1; i >= 0; i--) SendVk(modVks[i], true);

            return new StepOutcome { Op = "click", Ok = true, Backend = "sendinput", Detail = $"{btn}x{clicks} @({pt.X},{pt.Y})" };
        }

        // MARK: - Move, Drag (Left/Middle/Right + Modifiers), Scroll

        public StepOutcome Move(Point pt, bool background, IntPtr hwnd)
        {
            if (background && hwnd != IntPtr.Zero)
            {
                var (target, cPt) = ResolveTargetChild(hwnd, pt);
                NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEMOVE, IntPtr.Zero, NativeMethods.MakeLParam(cPt.X, cPt.Y));
                return new StepOutcome { Op = "move", Ok = true, Backend = "win32_post" };
            }
            SendMouseEvent(pt, NativeMethods.MOUSEEVENTF_MOVE);
            return new StepOutcome { Op = "move", Ok = true, Backend = "sendinput" };
        }

        public StepOutcome Drag(
            Point from,
            Point to,
            string button = "left",
            string[]? modifiers = null,
            int durationMs = 360,
            bool background = true,
            IntPtr hwnd = default,
            Action<Point>? onStepPoint = null)
        {
            string btn = button.ToLowerInvariant();
            var mods = modifiers ?? Array.Empty<string>();
            int steps = Math.Clamp(durationMs / 18, 10, 32);
            int sleepMs = Math.Max(10, durationMs / steps);

            if (background && hwnd != IntPtr.Zero)
            {
                var (target, fromClient) = ResolveTargetChild(hwnd, from);
                int mkMods = ModifiersToMK(mods);
                (uint downMsg, uint upMsg, int mkBtn) = btn switch
                {
                    "right" => (NativeMethods.WM_RBUTTONDOWN, NativeMethods.WM_RBUTTONUP, NativeMethods.MK_RBUTTON),
                    "middle" => (NativeMethods.WM_MBUTTONDOWN, NativeMethods.WM_MBUTTONUP, NativeMethods.MK_MBUTTON),
                    _ => (NativeMethods.WM_LBUTTONDOWN, NativeMethods.WM_LBUTTONUP, NativeMethods.MK_LBUTTON)
                };

                onStepPoint?.Invoke(from);
                NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEMOVE, new IntPtr(mkMods), NativeMethods.MakeLParam(fromClient.X, fromClient.Y));
                Thread.Sleep(20);
                NativeMethods.PostMessageW(target, downMsg, new IntPtr(mkMods | mkBtn), NativeMethods.MakeLParam(fromClient.X, fromClient.Y));
                Thread.Sleep(22);

                for (int i = 1; i <= steps; i++)
                {
                    if (KillSwitch.Shared.IsAborted()) break;
                    double t = i / (double)steps;
                    var cur = new Point((int)Math.Round(from.X + (to.X - from.X) * t), (int)Math.Round(from.Y + (to.Y - from.Y) * t));
                    onStepPoint?.Invoke(cur);
                    var cp = new NativeMethods.POINT(cur.X, cur.Y);
                    NativeMethods.ScreenToClient(target, ref cp);
                    NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEMOVE, new IntPtr(mkMods | mkBtn), NativeMethods.MakeLParam(cp.X, cp.Y));
                    Thread.Sleep(sleepMs);
                }

                var endP = new NativeMethods.POINT(to.X, to.Y);
                NativeMethods.ScreenToClient(target, ref endP);
                NativeMethods.PostMessageW(target, upMsg, new IntPtr(mkMods), NativeMethods.MakeLParam(endP.X, endP.Y));
                return new StepOutcome { Op = "drag", Ok = true, Backend = "win32_post", Detail = $"{btn} {steps}steps" };
            }

            // Foreground drag
            var modVks = ParseModifierVKs(mods);
            (uint downF, uint upF) = btn switch
            {
                "right" => (NativeMethods.MOUSEEVENTF_RIGHTDOWN, NativeMethods.MOUSEEVENTF_RIGHTUP),
                "middle" => (NativeMethods.MOUSEEVENTF_MIDDLEDOWN, NativeMethods.MOUSEEVENTF_MIDDLEUP),
                _ => (NativeMethods.MOUSEEVENTF_LEFTDOWN, NativeMethods.MOUSEEVENTF_LEFTUP)
            };

            foreach (var vk in modVks) SendVk(vk, false);
            onStepPoint?.Invoke(from);
            SendMouseEvent(from, NativeMethods.MOUSEEVENTF_MOVE);
            Thread.Sleep(15);
            SendMouseEvent(from, downF);
            Thread.Sleep(20);
            for (int i = 1; i <= steps; i++)
            {
                if (KillSwitch.Shared.IsAborted()) break;
                double t = i / (double)steps;
                var cur = new Point((int)Math.Round(from.X + (to.X - from.X) * t), (int)Math.Round(from.Y + (to.Y - from.Y) * t));
                onStepPoint?.Invoke(cur);
                SendMouseEvent(cur, NativeMethods.MOUSEEVENTF_MOVE);
                Thread.Sleep(sleepMs);
            }
            SendMouseEvent(to, upF);
            for (int i = modVks.Count - 1; i >= 0; i--) SendVk(modVks[i], true);
            return new StepOutcome { Op = "drag", Ok = true, Backend = "sendinput", Detail = $"{btn} {steps}steps" };
        }

        public StepOutcome Scroll(Point pt, int dx, int dy, string[]? modifiers, bool background, IntPtr hwnd)
        {
            var mods = modifiers ?? Array.Empty<string>();
            if (background && hwnd != IntPtr.Zero)
            {
                var (target, _) = ResolveTargetChild(hwnd, pt);
                int mkMods = ModifiersToMK(mods);
                // WM_MOUSEWHEEL lParam is SCREEN coordinates per Win32 spec!
                IntPtr lParam = NativeMethods.MakeLParam(pt.X, pt.Y);
                if (dy != 0)
                {
                    int delta = dy * 120;
                    IntPtr wParam = new IntPtr((delta << 16) | (mkMods & 0xFFFF));
                    NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEWHEEL, wParam, lParam);
                }
                if (dx != 0)
                {
                    int delta = dx * 120;
                    IntPtr wParam = new IntPtr((delta << 16) | (mkMods & 0xFFFF));
                    NativeMethods.PostMessageW(target, NativeMethods.WM_MOUSEHWHEEL, wParam, lParam);
                }
                return new StepOutcome { Op = "scroll", Ok = true, Backend = "win32_post", Detail = $"dx={dx},dy={dy}" };
            }

            var modVks = ParseModifierVKs(mods);
            foreach (var vk in modVks) SendVk(vk, false);
            SendMouseEvent(pt, NativeMethods.MOUSEEVENTF_MOVE);
            Thread.Sleep(10);
            if (dy != 0) SendMouseEvent(pt, NativeMethods.MOUSEEVENTF_WHEEL, unchecked((uint)(dy * 120)));
            if (dx != 0) SendMouseEvent(pt, NativeMethods.MOUSEEVENTF_HWHEEL, unchecked((uint)(dx * 120)));
            for (int i = modVks.Count - 1; i >= 0; i--) SendVk(modVks[i], true);
            return new StepOutcome { Op = "scroll", Ok = true, Backend = "sendinput", Detail = $"dx={dx},dy={dy}" };
        }

        // MARK: - Type, Paste, Key (Full Unicode / Cyrillic Safe!)

        /// <summary>
        /// Safety guard for `type(replace: true)`: checks UIA GetFocusedElement() and returns the non-editable
        /// control type name if the focused widget is clearly non-textual (List/Table/Group/Button/Image/etc.),
        /// preventing blind `Ctrl+A + BackSpace` from wiping a Timeline or Media Pool in DAW/NLE apps.
        /// Returns null when focused element is editable, supports writable ValuePattern, or UIA is opaque.
        /// </summary>
        private static string? NonEditableFocusedRole(int expectedPid)
        {
            try
            {
                var uia = UIA.Create();
                var focused = uia?.GetFocusedElement();
                if (focused == null) return null;
                if (expectedPid != 0 && focused.CurrentProcessId != expectedPid) return null;

                int ct = focused.CurrentControlType;
                if (ct == UIA.UIA_EditControlTypeId
                    || ct == UIA.UIA_DocumentControlTypeId
                    || ct == UIA.UIA_ComboBoxControlTypeId
                    || ct == UIA.UIA_WindowControlTypeId
                    || ct == UIA.UIA_PaneControlTypeId
                    || ct == UIA.UIA_CustomControlTypeId)
                {
                    return null;
                }

                if (ct != UIA.UIA_SliderControlTypeId && ct != UIA.UIA_ScrollBarControlTypeId)
                {
                    if (focused.GetCurrentPattern(UIA.UIA_ValuePatternId) is UIA.IUIAutomationValuePattern vp
                        && vp.CurrentIsReadOnly == 0)
                    {
                        return null;
                    }
                }

                return UIA.ControlTypeName(ct);
            }
            catch
            {
                return null;
            }
        }

        public StepOutcome TypeText(string text, bool replace, bool background, IntPtr hwnd, int pid, Point? lastPoint, string method = "auto", bool forceReplace = false)
        {
            if (background && method != "event")
            {
                var uia = TryBackgroundUIAType(text, replace, pid, lastPoint);
                if (uia != null) return uia;
            }

            if (replace && !forceReplace)
            {
                string? badRole = NonEditableFocusedRole(pid);
                if (badRole != null)
                {
                    return new StepOutcome
                    {
                        Op = "type",
                        Ok = false,
                        Backend = "uia_guard",
                        Detail = $"Refused replace:true — focused UIA element is non-editable '{badRole}'; click inside an editable field first or pass force_replace:true"
                    };
                }
            }

            if (replace)
            {
                PressKey("ctrl+a", Array.Empty<string>(), background, hwnd);
                Thread.Sleep(18);
                PressKey("BackSpace", Array.Empty<string>(), background, hwnd);
                Thread.Sleep(12);
            }

            if (background && hwnd != IntPtr.Zero)
            {
                foreach (char ch in text)
                {
                    if (KillSwitch.Shared.IsAborted()) break;
                    if (ch == '\n') { PressKey("Return", Array.Empty<string>(), true, hwnd); continue; }
                    if (ch == '\t') { PressKey("Tab", Array.Empty<string>(), true, hwnd); continue; }
                    NativeMethods.PostMessageW(hwnd, NativeMethods.WM_CHAR, new IntPtr(ch), new IntPtr(1));
                    Thread.Sleep(6);
                }
                return new StepOutcome { Op = "type", Ok = true, Backend = "win32_post", Detail = $"chars={text.Length}" };
            }

            // Foreground Unicode SendInput
            foreach (char ch in text)
            {
                if (KillSwitch.Shared.IsAborted()) break;
                if (ch == '\n') { PressKey("Return", Array.Empty<string>(), false, hwnd); continue; }
                if (ch == '\t') { PressKey("Tab", Array.Empty<string>(), false, hwnd); continue; }
                var down = new NativeMethods.INPUT
                {
                    type = NativeMethods.INPUT_KEYBOARD,
                    U = new NativeMethods.INPUTUNION { ki = new NativeMethods.KEYBDINPUT { wScan = ch, dwFlags = NativeMethods.KEYEVENTF_UNICODE } }
                };
                var up = new NativeMethods.INPUT
                {
                    type = NativeMethods.INPUT_KEYBOARD,
                    U = new NativeMethods.INPUTUNION { ki = new NativeMethods.KEYBDINPUT { wScan = ch, dwFlags = NativeMethods.KEYEVENTF_UNICODE | NativeMethods.KEYEVENTF_KEYUP } }
                };
                NativeMethods.SendInput(2, new[] { down, up }, NativeMethods.INPUT.Size);
                Thread.Sleep(5);
            }
            return new StepOutcome { Op = "type", Ok = true, Backend = "sendinput", Detail = $"chars={text.Length}" };
        }

        private static StepOutcome? TryBackgroundUIAType(string text, bool replace, int expectedPid, Point? lastPoint)
        {
            try
            {
                var uia = UIA.Create();
                if (uia == null) return null;
                UIA.IUIAutomationElement? el = lastPoint.HasValue
                    ? uia.ElementFromPoint(new UIA.tagPOINT { x = lastPoint.Value.X, y = lastPoint.Value.Y })
                    : uia.GetFocusedElement();
                if (el == null) el = uia.GetFocusedElement();
                if (el == null) return null;
                if (expectedPid != 0 && el.CurrentProcessId != expectedPid) return null;

                int ct = el.CurrentControlType;
                if (ct == UIA.UIA_SliderControlTypeId || ct == UIA.UIA_ScrollBarControlTypeId) return null;

                if (el.GetCurrentPattern(UIA.UIA_ValuePatternId) is UIA.IUIAutomationValuePattern vp && vp.CurrentIsReadOnly == 0)
                {
                    string nextVal = replace ? text : (vp.CurrentValue ?? "") + text;
                    vp.SetValue(nextVal);
                    return new StepOutcome { Op = "type", Ok = true, Backend = "uia_value", Detail = replace ? $"replaced chars={text.Length}" : $"chars={text.Length}" };
                }
            }
            catch { }
            return null;
        }

        private static string? Win32GetClipboardText()
        {
            if (!NativeMethods.OpenClipboard(IntPtr.Zero)) return null;
            try
            {
                IntPtr hData = NativeMethods.GetClipboardData(NativeMethods.CF_UNICODETEXT);
                if (hData == IntPtr.Zero) return null;
                IntPtr ptr = NativeMethods.GlobalLock(hData);
                if (ptr == IntPtr.Zero) return null;
                try { return Marshal.PtrToStringUni(ptr); }
                finally { NativeMethods.GlobalUnlock(hData); }
            }
            finally { NativeMethods.CloseClipboard(); }
        }

        private static void SetClipboardDwordMarker(uint format, int value)
        {
            if (format == 0) return;
            IntPtr hMem = NativeMethods.GlobalAlloc(NativeMethods.GMEM_MOVEABLE, (UIntPtr)4);
            if (hMem == IntPtr.Zero) return;
            IntPtr ptr = NativeMethods.GlobalLock(hMem);
            if (ptr == IntPtr.Zero) { NativeMethods.GlobalFree(hMem); return; }
            try { Marshal.WriteInt32(ptr, value); }
            finally { NativeMethods.GlobalUnlock(hMem); }
            if (NativeMethods.SetClipboardData(format, hMem) == IntPtr.Zero)
                NativeMethods.GlobalFree(hMem);
        }

        private static readonly uint CfExcludeMonitor = NativeMethods.RegisterClipboardFormatW("ExcludeClipboardContentFromMonitorProcessing");
        private static readonly uint CfCanIncludeHistory = NativeMethods.RegisterClipboardFormatW("CanIncludeInClipboardHistory");
        private static readonly uint CfCanUploadCloud = NativeMethods.RegisterClipboardFormatW("CanUploadToCloudClipboard");

        private static void Win32SetClipboardText(string? text, bool transient = true)
        {
            if (!NativeMethods.OpenClipboard(IntPtr.Zero)) return;
            try
            {
                NativeMethods.EmptyClipboard();
                if (string.IsNullOrEmpty(text)) return;
                int bytes = (text.Length + 1) * 2;
                IntPtr hGlobal = NativeMethods.GlobalAlloc(NativeMethods.GMEM_MOVEABLE, (UIntPtr)bytes);
                if (hGlobal == IntPtr.Zero) return;
                IntPtr ptr = NativeMethods.GlobalLock(hGlobal);
                if (ptr == IntPtr.Zero) { NativeMethods.GlobalFree(hGlobal); return; }
                try { Marshal.Copy(text.ToCharArray(), 0, ptr, text.Length); Marshal.WriteInt16(ptr, text.Length * 2, 0); }
                finally { NativeMethods.GlobalUnlock(hGlobal); }
                if (NativeMethods.SetClipboardData(NativeMethods.CF_UNICODETEXT, hGlobal) == IntPtr.Zero)
                    NativeMethods.GlobalFree(hGlobal);

                // Prevent Windows Win+V Clipboard History, Microsoft Cloud Sync, and third-party clipboard monitors
                // from recording temporary VisionCUA `paste` text.
                if (transient)
                {
                    SetClipboardDwordMarker(CfExcludeMonitor, 1);
                    SetClipboardDwordMarker(CfCanIncludeHistory, 0);
                    SetClipboardDwordMarker(CfCanUploadCloud, 0);
                }
            }
            finally { NativeMethods.CloseClipboard(); }
        }

        public StepOutcome PasteText(string text, bool background, IntPtr hwnd)
        {
            string? saved = Win32GetClipboardText();
            Win32SetClipboardText(text);
            Thread.Sleep(25);

            var res = PressKey("ctrl+v", Array.Empty<string>(), background, hwnd);
            Thread.Sleep(200);

            Win32SetClipboardText(saved);
            return new StepOutcome { Op = "paste", Ok = res.Ok, Backend = res.Backend, Detail = $"chars={text.Length}" };
        }

        public StepOutcome PressKey(string spec, string[]? modifiers, bool background, IntPtr hwnd)
        {
            var parts = spec.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
                .Select(p => p.ToLowerInvariant()).ToList();
            var modList = (modifiers ?? Array.Empty<string>()).Select(m => m.ToLowerInvariant()).ToList();
            string keyName = spec.Trim().ToLowerInvariant();

            if (parts.Count > 1)
            {
                modList.AddRange(parts.Take(parts.Count - 1));
                keyName = parts[^1];
            }

            if (!TryGetVirtualKey(keyName, out ushort vk))
                return new StepOutcome { Op = "key", Ok = false, Backend = "error", Detail = $"Unknown key: {spec}" };

            var modVks = ParseModifierVKs(modList);

            if (background && hwnd != IntPtr.Zero)
            {
                uint scan = NativeMethods.MapVirtualKeyW(vk, 0);
                IntPtr downL = new IntPtr((int)(1 | (scan << 16)));
                IntPtr upL = new IntPtr(unchecked((int)(1 | (scan << 16) | (1u << 30) | (1u << 31))));

                foreach (var mv in modVks)
                {
                    uint mScan = NativeMethods.MapVirtualKeyW(mv, 0);
                    NativeMethods.PostMessageW(hwnd, NativeMethods.WM_KEYDOWN, new IntPtr(mv), new IntPtr((int)(1 | (mScan << 16))));
                }
                NativeMethods.PostMessageW(hwnd, NativeMethods.WM_KEYDOWN, new IntPtr(vk), downL);
                Thread.Sleep(24);
                NativeMethods.PostMessageW(hwnd, NativeMethods.WM_KEYUP, new IntPtr(vk), upL);
                for (int i = modVks.Count - 1; i >= 0; i--)
                {
                    uint mScan = NativeMethods.MapVirtualKeyW(modVks[i], 0);
                    NativeMethods.PostMessageW(hwnd, NativeMethods.WM_KEYUP, new IntPtr(modVks[i]), new IntPtr(unchecked((int)(1 | (mScan << 16) | (1u << 30) | (1u << 31)))));
                }
                return new StepOutcome { Op = "key", Ok = true, Backend = "win32_post", Detail = spec };
            }

            foreach (var mv in modVks) SendVk(mv, false);
            SendVk(vk, false);
            Thread.Sleep(22);
            SendVk(vk, true);
            for (int i = modVks.Count - 1; i >= 0; i--) SendVk(modVks[i], true);
            return new StepOutcome { Op = "key", Ok = true, Backend = "sendinput", Detail = spec };
        }

        private static bool IsExtendedVk(ushort vk) =>
            vk is 0x21 or 0x22 or 0x23 or 0x24 or 0x25 or 0x26 or 0x27 or 0x28 or 0x2D or 0x2E or 0x5B or 0x5C;

        private static bool TryGetVirtualKey(string name, out ushort vk)
        {
            if (name.Length == 1)
            {
                char ch = name[0];
                if (ch >= 'a' && ch <= 'z') { vk = (ushort)(ch - 'a' + 0x41); return true; }
                if (ch >= '0' && ch <= '9') { vk = (ushort)(ch - '0' + 0x30); return true; }
                short scan = NativeMethods.VkKeyScanW(ch);
                if (scan != -1) { vk = (ushort)(scan & 0xFF); return true; }
            }

            var map = new Dictionary<string, ushort>(StringComparer.OrdinalIgnoreCase)
            {
                ["return"] = 0x0D, ["enter"] = 0x0D,
                ["tab"] = 0x09,
                ["space"] = 0x20, [" "] = 0x20,
                ["backspace"] = 0x08, ["delete"] = 0x2E, ["del"] = 0x2E, ["forwarddelete"] = 0x2E,
                ["escape"] = 0x1B, ["esc"] = 0x1B,
                ["left"] = 0x25, ["arrowleft"] = 0x25,
                ["up"] = 0x26, ["arrowup"] = 0x26,
                ["right"] = 0x27, ["arrowright"] = 0x27,
                ["down"] = 0x28, ["arrowdown"] = 0x28,
                ["home"] = 0x24, ["end"] = 0x23,
                ["pageup"] = 0x21, ["pagedown"] = 0x22,
                ["insert"] = 0x2D,
                ["numpad0"] = 0x60, ["numpad1"] = 0x61, ["numpad2"] = 0x62, ["numpad3"] = 0x63, ["numpad4"] = 0x64,
                ["numpad5"] = 0x65, ["numpad6"] = 0x66, ["numpad7"] = 0x67, ["numpad8"] = 0x68, ["numpad9"] = 0x69,
                ["f1"] = 0x70, ["f2"] = 0x71, ["f3"] = 0x72, ["f4"] = 0x73, ["f5"] = 0x74, ["f6"] = 0x75,
                ["f7"] = 0x76, ["f8"] = 0x77, ["f9"] = 0x78, ["f10"] = 0x79, ["f11"] = 0x7A, ["f12"] = 0x7B,
                ["plus"] = 0xBB, ["="] = 0xBB, ["minus"] = 0xBD, ["-"] = 0xBD
            };
            return map.TryGetValue(name, out vk);
        }
    }
}
