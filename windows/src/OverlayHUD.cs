using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Threading;

namespace VisionCUA
{
    /// <summary>
    /// Pure Win32 click-through, non-activating layered transparent HUD window (zero WinForms dependency!)
    /// protected with WDA_EXCLUDEFROMCAPTURE so screenshots & settle diffs stay 100% pure.
    /// </summary>
    internal sealed class LayeredHUDWindow
    {
        private const string WindowClassName = "VisionCUA_LayeredHUD";
        private static bool _classRegistered;
        private static NativeMethods.WndProcDelegate? _sharedWndProc;

        public IntPtr Handle { get; private set; }
        public bool Visible { get; private set; }

        public static void RegisterWindowClass(NativeMethods.WndProcDelegate wndProc)
        {
            if (_classRegistered) return;
            _sharedWndProc = wndProc;
            var wc = new NativeMethods.WNDCLASSEXW
            {
                cbSize = (uint)Marshal.SizeOf<NativeMethods.WNDCLASSEXW>(),
                lpfnWndProc = _sharedWndProc,
                hInstance = NativeMethods.GetModuleHandleW(null),
                lpszClassName = WindowClassName
            };
            NativeMethods.RegisterClassExW(ref wc);
            _classRegistered = true;
        }

        public LayeredHUDWindow()
        {
            uint exStyle = NativeMethods.WS_EX_LAYERED
                | NativeMethods.WS_EX_TRANSPARENT
                | NativeMethods.WS_EX_TOPMOST
                | NativeMethods.WS_EX_NOACTIVATE
                | NativeMethods.WS_EX_TOOLWINDOW;
            Handle = NativeMethods.CreateWindowExW(
                exStyle, WindowClassName, "", NativeMethods.WS_POPUP,
                0, 0, 1, 1, IntPtr.Zero, IntPtr.Zero, NativeMethods.GetModuleHandleW(null), IntPtr.Zero);
            if (Handle != IntPtr.Zero && Environment.GetEnvironmentVariable("VISION_CUA_CAPTURE_HUD") != "1")
            {
                try { NativeMethods.SetWindowDisplayAffinity(Handle, NativeMethods.WDA_EXCLUDEFROMCAPTURE); } catch { }
            }
        }

        public void ShowNoActivate()
        {
            if (Handle == IntPtr.Zero || Visible) return;
            NativeMethods.ShowWindow(Handle, NativeMethods.SW_SHOWNOACTIVATE);
            Visible = true;
        }

        public void Hide()
        {
            if (Handle == IntPtr.Zero || !Visible) return;
            NativeMethods.ShowWindow(Handle, NativeMethods.SW_HIDE);
            Visible = false;
        }

        public void PresentBitmap(Bitmap bmp, int screenX, int screenY, byte masterAlpha = 255)
        {
            if (Handle == IntPtr.Zero || bmp.Width <= 0 || bmp.Height <= 0) return;

            IntPtr screenDc = NativeMethods.GetDC(IntPtr.Zero);
            IntPtr memDc = NativeMethods.CreateCompatibleDC(screenDc);
            IntPtr hBitmap = IntPtr.Zero;
            IntPtr oldBitmap = IntPtr.Zero;
            try
            {
                hBitmap = bmp.GetHbitmap(Color.FromArgb(0));
                oldBitmap = NativeMethods.SelectObject(memDc, hBitmap);
                var ptDst = new NativeMethods.POINT(screenX, screenY);
                var size = new NativeMethods.SIZE(bmp.Width, bmp.Height);
                var ptSrc = new NativeMethods.POINT(0, 0);
                var blend = new NativeMethods.BLENDFUNCTION
                {
                    BlendOp = NativeMethods.AC_SRC_OVER,
                    BlendFlags = 0,
                    SourceConstantAlpha = masterAlpha,
                    AlphaFormat = NativeMethods.AC_SRC_ALPHA
                };
                NativeMethods.UpdateLayeredWindow(Handle, screenDc, ref ptDst, ref size, memDc, ref ptSrc, 0, ref blend, NativeMethods.ULW_ALPHA);
            }
            finally
            {
                if (oldBitmap != IntPtr.Zero) NativeMethods.SelectObject(memDc, oldBitmap);
                if (hBitmap != IntPtr.Zero) NativeMethods.DeleteObject(hBitmap);
                NativeMethods.DeleteDC(memDc);
                NativeMethods.ReleaseDC(IntPtr.Zero, screenDc);
            }
        }
    }

    internal sealed class OverlayHUD
    {
        public static readonly OverlayHUD Shared = new OverlayHUD();

        private static readonly Color GoogleBlue = Color.FromArgb(255, 66, 133, 244);   // #4285F4
        private static readonly Color GoogleRed = Color.FromArgb(255, 234, 67, 53);     // #EA4335
        private static readonly Color GoogleYellow = Color.FromArgb(255, 251, 188, 5);  // #FBBC05
        private static readonly Color GoogleGreen = Color.FromArgb(255, 52, 168, 83);   // #34A853

        private readonly bool _enabled;
        private readonly object _stateLock = new object();
        private readonly ManualResetEventSlim _uiReady = new ManualResetEventSlim(false);
        private Thread? _uiThread;
        private LayeredHUDWindow? _borderWin;
        private LayeredHUDWindow? _cursorWin;

        // Shared HUD state
        private volatile bool _targetVisible = true;
        private bool _active = false;
        private Rectangle _targetBounds = Rectangle.Empty;
        private List<Rectangle> _occluders = new List<Rectangle>();
        private string _status = "thinking…";
        private string? _appName = null;
        private bool _controllingComputer = false;
        private bool _recording = false;
        private long _fadeStartMs = long.MaxValue;
        private double _alpha = 0.0;

        // Cursor state
        private bool _cursorVisible = false;
        private PointF _cursorCur = new PointF(0, 0);
        private PointF _cursorFrom = new PointF(0, 0);
        private PointF _cursorTo = new PointF(0, 0);
        private long _glideStartMs = 0;
        private int _glideDurationMs = 0;

        private sealed class ClickRipple
        {
            public long StartMs;
            public Color Color;
            public float MaxScale;
        }
        private readonly List<ClickRipple> _ripples = new List<ClickRipple>();
        private string? _toastText;
        private Color _toastColor = GoogleBlue;
        private long _toastStartMs = 0;

        private readonly Stopwatch _clock = Stopwatch.StartNew();

        public bool IsTargetVisibleOnScreen => _targetVisible;

        private OverlayHUD()
        {
            _enabled = Environment.GetEnvironmentVariable("VISION_CUA_NO_OVERLAY") != "1";
        }

        public void EnsureStarted()
        {
            if (!_enabled) return;
            lock (_stateLock)
            {
                if (_uiThread != null) return;
                _uiThread = new Thread(UiThreadMain) { IsBackground = true };
                _uiThread.SetApartmentState(ApartmentState.STA);
                _uiThread.Start();
            }
            _uiReady.Wait(1500);
        }

        private void UiThreadMain()
        {
            LayeredHUDWindow.RegisterWindowClass((hwnd, msg, wp, lp) =>
            {
                if (msg == NativeMethods.WM_TIMER)
                {
                    RenderTick();
                    return IntPtr.Zero;
                }
                return NativeMethods.DefWindowProcW(hwnd, msg, wp, lp);
            });

            _borderWin = new LayeredHUDWindow();
            _cursorWin = new LayeredHUDWindow();
            if (_borderWin.Handle != IntPtr.Zero)
            {
                NativeMethods.SetTimer(_borderWin.Handle, new IntPtr(1), 24, IntPtr.Zero); // ~42fps smooth Google light
            }

            _uiReady.Set();
            while (NativeMethods.GetMessageW(out var msg, IntPtr.Zero, 0, 0) > 0)
            {
                NativeMethods.TranslateMessage(ref msg);
                NativeMethods.DispatchMessageW(ref msg);
            }
        }

        public void ShowWindowGlow(
            Rectangle bounds,
            string status,
            string? appName = null,
            bool controllingComputer = false,
            bool recording = false,
            IntPtr targetHwnd = default)
        {
            if (!_enabled) return;
            EnsureStarted();

            var occluders = new List<Rectangle>();
            if (targetHwnd != IntPtr.Zero)
            {
                double vis = WindowManager.Shared.VisibleFraction(targetHwnd, bounds);
                if (vis < 0.05)
                {
                    _targetVisible = false;
                    lock (_stateLock)
                    {
                        _active = false;
                        _cursorVisible = false;
                        _occluders = new List<Rectangle> { bounds };
                    }
                    return;
                }
                occluders = WindowManager.Shared.OccludingRects(targetHwnd, bounds);
            }

            _targetVisible = true;
            lock (_stateLock)
            {
                _targetBounds = bounds;
                _occluders = occluders;
                _status = status;
                _appName = appName;
                _controllingComputer = controllingComputer;
                _recording = recording;
                _active = true;
                _fadeStartMs = long.MaxValue;
                if (_alpha < 0.1) _alpha = 0.2;
            }
        }

        public void EnsureCursorVisible(Rectangle bounds)
        {
            if (!_enabled || !_targetVisible) return;
            EnsureStarted();
            lock (_stateLock)
            {
                if (_cursorVisible && bounds.Contains((int)_cursorCur.X, (int)_cursorCur.Y) && !IsOccludedUnlocked(_cursorCur))
                    return;
                var def = new PointF(bounds.X + bounds.Width * 0.50f, bounds.Y + bounds.Height * 0.42f);
                if (IsOccludedUnlocked(def)) return;
                _cursorCur = def;
                _cursorFrom = def;
                _cursorTo = def;
                _glideDurationMs = 0;
                _cursorVisible = true;
            }
        }

        public void MoveCursorInstant(Point pt)
        {
            if (!_enabled || !_targetVisible) return;
            EnsureStarted();
            lock (_stateLock)
            {
                var pf = new PointF(pt.X, pt.Y);
                if (IsOccludedUnlocked(pf)) { _cursorVisible = false; return; }
                _cursorCur = pf;
                _cursorFrom = pf;
                _cursorTo = pf;
                _glideDurationMs = 0;
                _cursorVisible = true;
                _fadeStartMs = long.MaxValue;
            }
        }

        public void GlideCursor(Point pt, int durationMs = 90)
        {
            if (!_enabled || !_targetVisible) return;
            EnsureStarted();
            lock (_stateLock)
            {
                var pf = new PointF(pt.X, pt.Y);
                if (IsOccludedUnlocked(pf)) { _cursorVisible = false; return; }
                if (!_cursorVisible) _cursorCur = pf;
                _cursorFrom = _cursorCur;
                _cursorTo = pf;
                _glideStartMs = _clock.ElapsedMilliseconds;
                _glideDurationMs = Math.Clamp(durationMs, 30, 350);
                _cursorVisible = true;
                _fadeStartMs = long.MaxValue;
            }
        }

        public void PulseClick(Point pt, string button = "left", int count = 1)
        {
            if (!_enabled || !_targetVisible) return;
            EnsureStarted();
            Color col = button.ToLowerInvariant() switch
            {
                "right" => GoogleRed,
                "middle" => GoogleYellow,
                _ => GoogleBlue
            };
            lock (_stateLock)
            {
                var pf = new PointF(pt.X, pt.Y);
                if (IsOccludedUnlocked(pf)) return;
                _cursorCur = pf;
                _cursorFrom = pf;
                _cursorTo = pf;
                _glideDurationMs = 0;
                _cursorVisible = true;
                long now = _clock.ElapsedMilliseconds;
                for (int i = 0; i < Math.Clamp(count, 1, 3); i++)
                {
                    _ripples.Add(new ClickRipple { StartMs = now + i * 100, Color = col, MaxScale = 2.8f + i * 0.4f });
                }
            }
        }

        public void ShowActionToast(Point? pt, string text, string style = "key")
        {
            if (!_enabled || !_targetVisible) return;
            EnsureStarted();
            lock (_stateLock)
            {
                if (pt.HasValue)
                {
                    var pf = new PointF(pt.Value.X, pt.Value.Y);
                    if (IsOccludedUnlocked(pf)) return;
                    if (!_cursorVisible) { _cursorCur = pf; _cursorVisible = true; }
                }
                _toastText = text.Length > 28 ? text.Substring(0, 28) : text;
                _toastColor = style == "abort" ? GoogleRed : (style == "type" ? GoogleGreen : GoogleYellow);
                _toastStartMs = _clock.ElapsedMilliseconds;
            }
        }

        /// <summary>Zero-flicker in-place step status update inside an `act` batch without re-running Z-order occlusion scans.</summary>
        public void UpdateStepStatus(string status, bool? recording = null)
        {
            if (!_enabled || !_targetVisible) return;
            lock (_stateLock)
            {
                if (!_active) return;
                _status = status;
                if (recording.HasValue) _recording = recording.Value;
                _fadeStartMs = long.MaxValue;
            }
        }

        /// <summary>Extends the active HUD session hold across `windows()` lookups between `look`/`act` calls.</summary>
        public void KeepSessionAlive(double seconds = 120.0)
        {
            if (!_enabled) return;
            lock (_stateLock)
            {
                if (!_active) return;
                _fadeStartMs = _clock.ElapsedMilliseconds + (long)(seconds * 1000.0);
            }
        }

        public void PulseAborted(string reason = "double_esc")
        {
            if (!_enabled) return;
            bool isMouse = string.Equals(reason, "mouse_move", StringComparison.OrdinalIgnoreCase);
            lock (_stateLock)
            {
                _status = isMouse ? "aborted (mouse)" : "aborted (Esc×2)";
                _recording = true;
                _toastText = isMouse ? "✋ Mouse Takeover" : "✕ Aborted";
                _toastColor = GoogleRed;
                _toastStartMs = _clock.ElapsedMilliseconds;
                _fadeStartMs = _clock.ElapsedMilliseconds + 650;
            }
        }

        public void ScheduleFadeOut(double afterSeconds = 120.0)
        {
            if (!_enabled) return;
            lock (_stateLock)
            {
                _fadeStartMs = _clock.ElapsedMilliseconds + (long)(afterSeconds * 1000.0);
            }
        }

        private bool IsOccludedUnlocked(PointF pt)
        {
            foreach (var r in _occluders)
            {
                if (r.Contains((int)pt.X, (int)pt.Y)) return true;
            }
            return false;
        }

        private void RenderTick()
        {
            if (_borderWin == null || _cursorWin == null) return;
            long now = _clock.ElapsedMilliseconds;

            bool active;
            Rectangle bounds;
            List<Rectangle> occ;
            string status;
            string? appName;
            bool controllingComputer;
            bool recording;
            bool showCursor;
            PointF cursorPt;
            byte masterAlpha;
            List<ClickRipple> ripples;
            string? toastText;
            Color toastColor;
            long toastAge;

            lock (_stateLock)
            {
                if (!_active)
                {
                    _borderWin.Hide();
                    _cursorWin.Hide();
                    return;
                }

                if (now >= _fadeStartMs)
                {
                    double fadeT = (now - _fadeStartMs) / 420.0;
                    _alpha = Math.Max(0.0, 1.0 - fadeT);
                    if (_alpha <= 0.01)
                    {
                        _active = false;
                        _cursorVisible = false;
                        _borderWin.Hide();
                        _cursorWin.Hide();
                        return;
                    }
                }
                else
                {
                    _alpha = Math.Min(1.0, _alpha + 0.14);
                }

                if (_glideDurationMs > 0)
                {
                    double rawT = Math.Clamp((now - _glideStartMs) / (double)_glideDurationMs, 0.0, 1.0);
                    double t = 1.0 - Math.Pow(1.0 - rawT, 3.0);
                    _cursorCur = new PointF(
                        (float)(_cursorFrom.X + (_cursorTo.X - _cursorFrom.X) * t),
                        (float)(_cursorFrom.Y + (_cursorTo.Y - _cursorFrom.Y) * t));
                    if (rawT >= 1.0) _glideDurationMs = 0;
                }

                _ripples.RemoveAll(r => now - r.StartMs > 520);
                active = _active;
                bounds = _targetBounds;
                occ = new List<Rectangle>(_occluders);
                status = _status;
                appName = _appName;
                controllingComputer = _controllingComputer;
                recording = _recording;
                showCursor = _cursorVisible && !IsOccludedUnlocked(_cursorCur);
                cursorPt = _cursorCur;
                masterAlpha = (byte)Math.Clamp((int)(_alpha * 255.0), 0, 255);
                ripples = new List<ClickRipple>(_ripples);
                toastText = _toastText;
                toastColor = _toastColor;
                toastAge = now - _toastStartMs;
            }

            if (!active || bounds.Width < 20 || bounds.Height < 20) return;

            double phase = (now / 1000.0) * (Math.PI * 2.0 / (recording ? 2.4 : 4.2));
            RenderBorderFrame(bounds, occ, appName, controllingComputer, recording, phase, masterAlpha);

            if (showCursor)
            {
                RenderCursorFrame(cursorPt, status, recording, phase, masterAlpha, ripples, toastText, toastColor, toastAge, now);
            }
            else
            {
                _cursorWin.Hide();
            }
        }

        private static Color SampleGoogleRing(double angleRad, bool recording)
        {
            double t = ((angleRad % (Math.PI * 2.0)) + Math.PI * 2.0) % (Math.PI * 2.0) / (Math.PI * 2.0);
            Color[] stops = recording
                ? new[] { GoogleRed, GoogleYellow, GoogleRed, GoogleBlue, GoogleRed }
                : new[] { GoogleBlue, GoogleRed, GoogleYellow, GoogleGreen, GoogleBlue };
            double scaled = t * 4.0;
            int idx = Math.Clamp((int)Math.Floor(scaled), 0, 3);
            double frac = scaled - idx;
            Color c1 = stops[idx], c2 = stops[idx + 1];
            return Color.FromArgb(
                255,
                (int)(c1.R + (c2.R - c1.R) * frac),
                (int)(c1.G + (c2.G - c1.G) * frac),
                (int)(c1.B + (c2.B - c1.B) * frac));
        }

        private void RenderBorderFrame(Rectangle bounds, List<Rectangle> occ, string? appName, bool controllingComputer, bool recording, double phase, byte alpha)
        {
            if (_borderWin == null) return;
            using var bmp = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppPArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                g.Clear(Color.Transparent);

                // Strictly clip inside rounded target window AND punch out any occluding windows above it!
                using var clipPath = RoundedRectPath(new RectangleF(0, 0, bounds.Width, bounds.Height), 10f);
                using var clipRegion = new Region(clipPath);
                foreach (var r in occ)
                {
                    clipRegion.Exclude(new Rectangle(r.X - bounds.X, r.Y - bounds.Y, r.Width, r.Height));
                }
                g.SetClip(clipRegion, CombineMode.Replace);

                // Multi-stage inward volumetric Google 4-color edge light (pouring strictly INSIDE the window!)
                Color cTop = SampleGoogleRing(phase, recording);
                Color cRight = SampleGoogleRing(phase + Math.PI * 0.5, recording);
                Color cBottom = SampleGoogleRing(phase + Math.PI, recording);
                Color cLeft = SampleGoogleRing(phase + Math.PI * 1.5, recording);

                DrawEdgeWash(g, bounds.Width, bounds.Height, 26f, 44, cTop, cRight, cBottom, cLeft);
                DrawEdgeWash(g, bounds.Width, bounds.Height, 13f, 82, cTop, cRight, cBottom, cLeft);
                DrawEdgeWash(g, bounds.Width, bounds.Height, 5f, 155, cTop, cRight, cBottom, cLeft);

                using var rimBrush = new LinearGradientBrush(new PointF(0, 0), new PointF(bounds.Width, bounds.Height), cTop, cBottom);
                rimBrush.InterpolationColors = new ColorBlend
                {
                    Colors = new[] { cTop, cRight, cBottom, cLeft },
                    Positions = new[] { 0f, 0.33f, 0.66f, 1f }
                };
                using var rimPen = new Pen(rimBrush, 2.2f);
                using var innerPath = RoundedRectPath(new RectangleF(1.2f, 1.2f, bounds.Width - 2.4f, bounds.Height - 2.4f), 9.5f);
                g.DrawPath(rimPen, innerPath);

                // Enlarged Dynamic-Island top banner pill ("<Client> is using <App>" / "<Client> is controlling computer")
                string clientLabel = ClientIdentity.DisplayName;
                string cleanApp = (appName ?? "").Trim();
                bool fullCtrl = controllingComputer || cleanApp.Length == 0 || cleanApp.Equals("screen", StringComparison.OrdinalIgnoreCase);
                string midText = fullCtrl ? (recording ? " is recording " : " is ") : (recording ? " is recording " : " is using ");
                string endText = fullCtrl ? (recording ? "computer" : "controlling computer") : cleanApp;

                using var boldFont = new Font("Segoe UI", 10.5f, FontStyle.Bold);
                using var medFont = new Font("Segoe UI", 10.5f, FontStyle.Regular);
                var sf = StringFormat.GenericTypographic;
                float w1 = g.MeasureString(clientLabel, boldFont, PointF.Empty, sf).Width;
                float w2 = g.MeasureString(midText, medFont, PointF.Empty, sf).Width;
                float w3 = g.MeasureString(endText, boldFont, PointF.Empty, sf).Width;
                float textH = g.MeasureString(clientLabel, boldFont, PointF.Empty, sf).Height;

                float ph = 34f;
                float pw = Math.Max(150f, w1 + w2 + w3 + 48f);
                float px = (bounds.Width - pw) / 2f;
                float py = bounds.Height > 120 ? 10f : 6f;

                using var pillPath = RoundedRectPath(new RectangleF(px, py, pw, ph), ph / 2f);
                using var pillBg = new SolidBrush(Color.FromArgb(236, 11, 14, 24));
                g.FillPath(pillBg, pillPath);
                using var pillRim = new LinearGradientBrush(new PointF(px, py), new PointF(px + pw, py + ph), cTop, cBottom);
                using var pillBorder = new Pen(pillRim, 1.45f);
                g.DrawPath(pillBorder, pillPath);

                if (recording)
                {
                    using var dotBrush = new SolidBrush(GoogleRed);
                    g.FillEllipse(dotBrush, px + 14f, py + (ph - 10f) / 2f, 10f, 10f);
                }
                else
                {
                    DrawGeminiSparkle(g, px + 19f, py + ph / 2f, 6.2f);
                }

                float tx = px + 32f;
                float ty = py + (ph - textH) / 2f;
                using var whiteBrush = new SolidBrush(Color.White);
                using var mutedBrush = new SolidBrush(Color.FromArgb(245, 184, 199, 226));
                g.DrawString(clientLabel, boldFont, whiteBrush, tx, ty, sf);
                g.DrawString(midText, medFont, mutedBrush, tx + w1, ty, sf);
                g.DrawString(endText, boldFont, whiteBrush, tx + w1 + w2, ty, sf);
            }

            _borderWin.ShowNoActivate();
            NativeMethods.SetWindowPos(_borderWin.Handle, NativeMethods.HWND_TOPMOST, bounds.X, bounds.Y, bounds.Width, bounds.Height, NativeMethods.SWP_NOACTIVATE);
            _borderWin.PresentBitmap(bmp, bounds.X, bounds.Y, alpha);
        }

        private static void DrawGeminiSparkle(Graphics g, float cx, float cy, float sr)
        {
            float sc = sr * 0.15f;
            using var star = new GraphicsPath();
            star.StartFigure();
            star.AddBezier(cx, cy - sr, cx + sc, cy - sc * 2.1f, cx + sc * 2.1f, cy - sc, cx + sr, cy);
            star.AddBezier(cx + sr, cy, cx + sc * 2.1f, cy + sc, cx + sc, cy + sc * 2.1f, cx, cy + sr);
            star.AddBezier(cx, cy + sr, cx - sc, cy + sc * 2.1f, cx - sc * 2.1f, cy + sc, cx - sr, cy);
            star.AddBezier(cx - sr, cy, cx - sc * 2.1f, cy - sc, cx - sc, cy - sc * 2.1f, cx, cy - sr);
            star.CloseFigure();
            using var sGrad = new LinearGradientBrush(new PointF(cx - sr, cy - sr), new PointF(cx + sr, cy + sr), GoogleBlue, GoogleGreen);
            sGrad.InterpolationColors = new ColorBlend
            {
                Colors = new[] { GoogleBlue, GoogleRed, GoogleYellow, GoogleGreen },
                Positions = new[] { 0f, 0.4f, 0.72f, 1f }
            };
            g.FillPath(sGrad, star);
        }

        private static void DrawEdgeWash(Graphics g, int w, int h, float depth, int maxAlpha, Color top, Color right, Color bottom, Color left)
        {
            if (depth <= 0 || w <= 2 || h <= 2) return;
            using (var bTop = new LinearGradientBrush(new RectangleF(0, 0, w, depth), Color.FromArgb(maxAlpha, top), Color.FromArgb(0, top), LinearGradientMode.Vertical))
                g.FillRectangle(bTop, 0, 0, w, depth);
            using (var bBot = new LinearGradientBrush(new RectangleF(0, h - depth, w, depth), Color.FromArgb(0, bottom), Color.FromArgb(maxAlpha, bottom), LinearGradientMode.Vertical))
                g.FillRectangle(bBot, 0, h - depth, w, depth);
            using (var bLeft = new LinearGradientBrush(new RectangleF(0, 0, depth, h), Color.FromArgb(maxAlpha, left), Color.FromArgb(0, left), LinearGradientMode.Horizontal))
                g.FillRectangle(bLeft, 0, 0, depth, h);
            using (var bRight = new LinearGradientBrush(new RectangleF(w - depth, 0, depth, h), Color.FromArgb(0, right), Color.FromArgb(maxAlpha, right), LinearGradientMode.Horizontal))
                g.FillRectangle(bRight, w - depth, 0, depth, h);
        }

        private void RenderCursorFrame(PointF tipScreen, string status, bool recording, double phase, byte alpha, List<ClickRipple> ripples, string? toastText, Color toastColor, long toastAge, long now)
        {
            if (_cursorWin == null) return;
            const int sz = 500;
            float tip = sz / 2f;

            using var bmp = new Bitmap(sz, sz, PixelFormat.Format32bppPArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                g.Clear(Color.Transparent);

                // 1. Soft glowing Google underglow beneath dart
                Color auraCol = SampleGoogleRing(-phase * 1.4, false);
                using (var orbPath = new GraphicsPath())
                {
                    orbPath.AddEllipse(tip - 18, tip - 14, 48, 48);
                    using var pgb = new PathGradientBrush(orbPath)
                    {
                        CenterColor = Color.FromArgb(125, auraCol),
                        SurroundColors = new[] { Color.FromArgb(0, auraCol) }
                    };
                    g.FillPath(pgb, orbPath);
                }

                // 2. Click ripples
                foreach (var rip in ripples)
                {
                    long age = now - rip.StartMs;
                    if (age < 0 || age > 480) continue;
                    float t = age / 480f;
                    float ease = 1f - (float)Math.Pow(1f - t, 3);
                    float radius = 6f + ease * 32f * (rip.MaxScale / 2.8f);
                    int rAlpha = (int)Math.Clamp((1f - t) * 230, 0, 230);
                    using var pen = new Pen(Color.FromArgb(rAlpha, rip.Color), Math.Max(0.8f, 3.0f * (1f - t)));
                    g.DrawEllipse(pen, tip - radius, tip - radius, radius * 2, radius * 2);
                }

                // 3. Sleek Figma/Gemini swept-wing SVG vector dart (hotspot exactly at tip, tip)
                PointF S(float sx, float sy) => new PointF(tip + (sx - 6.2f), tip + (sy - 4.6f));
                using var dart = new GraphicsPath();
                dart.StartFigure();
                dart.AddBezier(S(6.2f, 4.6f), S(5.5f, 3.2f), S(6.8f, 1.9f), S(8.2f, 2.6f));
                dart.AddLine(S(8.2f, 2.6f), S(26.8f, 11.9f));
                dart.AddBezier(S(26.8f, 11.9f), S(28.3f, 12.6f), S(28.0f, 14.8f), S(26.4f, 15.2f));
                dart.AddLine(S(26.4f, 15.2f), S(18.0f, 17.3f));
                dart.AddBezier(S(18.0f, 17.3f), S(17.3f, 17.5f), S(16.8f, 18.0f), S(16.6f, 18.7f));
                dart.AddLine(S(16.6f, 18.7f), S(14.1f, 26.9f));
                dart.AddBezier(S(14.1f, 26.9f), S(13.6f, 28.5f), S(11.4f, 28.7f), S(10.7f, 27.2f));
                dart.CloseFigure();

                // Soft shadow
                using (var shadowMat = new Matrix())
                {
                    shadowMat.Translate(0, 2.2f);
                    using var shPath = (GraphicsPath)dart.Clone();
                    shPath.Transform(shadowMat);
                    using var shBrush = new SolidBrush(Color.FromArgb(115, 0, 0, 0));
                    g.FillPath(shBrush, shPath);
                }

                // Dark obsidian glass body + crisp white outer stroke
                using (var bodyGrad = new LinearGradientBrush(S(5, 2), S(24, 28), Color.FromArgb(250, 32, 40, 62), Color.FromArgb(252, 8, 10, 16)))
                    g.FillPath(bodyGrad, dart);
                using (var whiteRim = new Pen(Color.FromArgb(250, 255, 255, 255), 1.65f) { LineJoin = LineJoin.Round })
                    g.DrawPath(whiteRim, dart);

                // Glossy upper-right facet
                using (var facet = new GraphicsPath())
                {
                    facet.AddPolygon(new[] { S(8.0f, 4.2f), S(24.6f, 12.5f), S(16.8f, 14.8f) });
                    using var specBrush = new LinearGradientBrush(S(8, 4), S(22, 14), Color.FromArgb(80, 255, 255, 255), Color.FromArgb(0, 255, 255, 255));
                    g.FillPath(specBrush, facet);
                }

                // Rotating Google 4-color inner prismatic hairline
                using (var inner = new GraphicsPath())
                {
                    inner.StartFigure();
                    inner.AddLine(S(8.1f, 5.1f), S(24.4f, 13.2f));
                    inner.AddLine(S(24.4f, 13.2f), S(17.2f, 15.1f));
                    inner.AddBezier(S(17.2f, 15.1f), S(15.9f, 15.4f), S(14.9f, 16.4f), S(14.6f, 17.7f));
                    inner.AddLine(S(14.6f, 17.7f), S(12.6f, 24.2f));
                    inner.CloseFigure();
                    Color rim1 = SampleGoogleRing(phase, false);
                    Color rim2 = SampleGoogleRing(phase + Math.PI, false);
                    using var innerBrush = new LinearGradientBrush(S(6, 4), S(24, 25), rim1, rim2);
                    using var innerPen = new Pen(innerBrush, 1.05f) { LineJoin = LineJoin.Round };
                    g.DrawPath(innerPen, inner);
                }

                // 4. Enlarged readable glass status bubble right beside dart ("✦ <Client> · clicking")
                string clientLabel = ClientIdentity.DisplayName;
                string cleanSt = (status ?? "").Trim();
                if (cleanSt.Length > 28) cleanSt = cleanSt.Substring(0, 28);
                using var bBold = new Font("Segoe UI", 9.0f, FontStyle.Bold);
                using var bReg = new Font("Segoe UI", 9.0f, FontStyle.Regular);
                var sf = StringFormat.GenericTypographic;
                float aw = g.MeasureString(clientLabel, bBold, PointF.Empty, sf).Width;
                float sepW = cleanSt.Length > 0 ? g.MeasureString(" · ", bReg, PointF.Empty, sf).Width : 0f;
                float stW = cleanSt.Length > 0 ? g.MeasureString(cleanSt, bReg, PointF.Empty, sf).Width : 0f;
                float thText = g.MeasureString(clientLabel, bBold, PointF.Empty, sf).Height;

                float px = tip + 15f, py = tip + 19f, ph = 26f;
                float pw = Math.Clamp(aw + sepW + stW + 38f, 64f, 230f);
                using var pill = RoundedRectPath(new RectangleF(px, py, pw, ph), ph / 2f);
                using (var pillBg = new SolidBrush(Color.FromArgb(240, 11, 14, 24)))
                    g.FillPath(pillBg, pill);
                Color p1 = SampleGoogleRing(phase * 1.2, recording);
                Color p2 = SampleGoogleRing(phase * 1.2 + Math.PI, recording);
                using (var pb = new LinearGradientBrush(new PointF(px, py), new PointF(px + pw, py + ph), p1, p2))
                using (var pp = new Pen(pb, 1.35f))
                    g.DrawPath(pp, pill);

                DrawGeminiSparkle(g, px + 13.5f, py + ph / 2f, 5.4f);

                float bty = py + (ph - thText) / 2f;
                using (var wBrush = new SolidBrush(Color.White))
                using (var sepBrush = new SolidBrush(Color.FromArgb(220, 148, 166, 200)))
                using (var sBrush = new SolidBrush(Color.FromArgb(250, 235, 242, 255)))
                {
                    g.DrawString(clientLabel, bBold, wBrush, px + 24f, bty, sf);
                    if (cleanSt.Length > 0)
                    {
                        g.DrawString(" · ", bReg, sepBrush, px + 24f + aw, bty, sf);
                        g.DrawString(cleanSt, bReg, sBrush, px + 24f + aw + sepW, bty, sf);
                    }
                }

                // 5. Optional action toast cleanly below enlarged status bubble
                if (!string.IsNullOrEmpty(toastText) && toastAge >= 0 && toastAge < 1150)
                {
                    float tAlpha = toastAge < 100 ? toastAge / 100f : (toastAge > 850 ? (1150 - toastAge) / 300f : 1f);
                    int ta = (int)Math.Clamp(tAlpha * 235, 0, 235);
                    using var tFont = new Font("Consolas", 8.8f, FontStyle.Bold);
                    var tsz = g.MeasureString(toastText, tFont);
                    float tw = Math.Max(54f, tsz.Width + 16f);
                    float th = 23f;
                    float tx = tip + 15f, ty = tip + 50f;
                    using var tPath = RoundedRectPath(new RectangleF(tx, ty, tw, th), 8f);
                    using var tBg = new SolidBrush(Color.FromArgb(ta, 12, 15, 24));
                    using var tBorder = new Pen(Color.FromArgb(ta, toastColor), 1.0f);
                    using var tBrush = new SolidBrush(Color.FromArgb(ta, 255, 255, 255));
                    g.FillPath(tBg, tPath);
                    g.DrawPath(tBorder, tPath);
                    g.DrawString(toastText, tFont, tBrush, tx + 8f, ty + 3.5f);
                }
            }

            int wx = (int)Math.Round(tipScreen.X - tip);
            int wy = (int)Math.Round(tipScreen.Y - tip);
            _cursorWin.ShowNoActivate();
            NativeMethods.SetWindowPos(_cursorWin.Handle, NativeMethods.HWND_TOPMOST, wx, wy, sz, sz, NativeMethods.SWP_NOACTIVATE);
            _cursorWin.PresentBitmap(bmp, wx, wy, alpha);
        }

        private static GraphicsPath RoundedRectPath(RectangleF rect, float radius)
        {
            float d = Math.Min(radius * 2f, Math.Min(rect.Width, rect.Height));
            var path = new GraphicsPath();
            path.AddArc(rect.X, rect.Y, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }
    }
}
