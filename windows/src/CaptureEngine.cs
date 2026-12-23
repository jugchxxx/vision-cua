using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace VisionCUA
{
    internal sealed class RenderedFrame
    {
        public ViewportState Viewport { get; init; } = new ViewportState();
        public string Base64 { get; init; } = "";
        public string MimeType { get; init; } = "image/jpeg";
        public string FilePath { get; init; } = "";
        public int CaptureMs { get; init; }
    }

    internal sealed class CaptureEngine
    {
        public static readonly CaptureEngine Shared = new CaptureEngine();

        public readonly string CacheDir;
        private readonly object _lock = new object();
        private readonly Dictionary<string, ViewportState> _viewports = new Dictionary<string, ViewportState>();
        private readonly List<string> _viewportOrder = new List<string>();
        private readonly string _sessionPrefix = $"p{Environment.ProcessId}_";
        private int _frameCounter = 0;
        private int _clipCounter = 0;

        private CaptureEngine()
        {
            CacheDir = Path.Combine(Path.GetTempPath(), "vision-cua");
            Directory.CreateDirectory(CacheDir);
        }

        /// <summary>Removes all temporary frames and clips created by this MCP process on shutdown.</summary>
        public void CleanupSessionFiles()
        {
            try
            {
                foreach (var f in new DirectoryInfo(CacheDir).GetFiles($"{_sessionPrefix}*"))
                {
                    try { f.Delete(); } catch { }
                }
            }
            catch { }
        }

        public ViewportState? GetViewport(string frameId)
        {
            lock (_lock)
            {
                return _viewports.TryGetValue(frameId, out var vp) ? vp : null;
            }
        }

        private string NextFrameID()
        {
            lock (_lock)
            {
                _frameCounter++;
                return $"{_sessionPrefix}f{_frameCounter}";
            }
        }

        public string NextClipPath()
        {
            lock (_lock)
            {
                _clipCounter++;
                return Path.Combine(CacheDir, $"{_sessionPrefix}clip_{_clipCounter}.mp4");
            }
        }

        private void SaveViewport(ViewportState vp)
        {
            lock (_lock)
            {
                _viewports[vp.FrameID] = vp;
                _viewportOrder.Add(vp.FrameID);
                while (_viewportOrder.Count > 40)
                {
                    string old = _viewportOrder[0];
                    _viewportOrder.RemoveAt(0);
                    _viewports.Remove(old);
                }
            }
        }

        /// <summary>
        /// Captures a background window (even when occluded) via PrintWindow(PW_RENDERFULLCONTENT)
        /// cropped to exact shadowless DWMWA_EXTENDED_FRAME_BOUNDS, compositing any visible same-PID
        /// floating panels/popups above it when `includePanels` is true, or primary screen via BitBlt.
        /// </summary>
        public (Bitmap image, FrameFingerprint fp, Rectangle bounds, string? appName, string? title) GrabRawImage(CaptureTarget target, bool includePanels = true)
        {
            if (target.IsDisplay)
            {
                var disp = WindowManager.Shared.PrimaryDisplayBounds();
                var bmp = CaptureScreenRect(disp);
                return (bmp, FrameFingerprint.FromBitmap(bmp), disp, "Screen", null);
            }

            IntPtr hwnd = target.Hwnd;
            if (!NativeMethods.IsWindow(hwnd))
                throw new InvalidOperationException($"Target window handle {hwnd} no longer exists.");

            var winInfo = WindowManager.Shared.FindWindow(hwnd.ToInt64(), null);
            var rawRect = WindowManager.Shared.GetRawWindowBounds(hwnd);
            var extRect = WindowManager.Shared.GetShadowlessBounds(hwnd);
            if (extRect.IsEmpty) extRect = rawRect;
            if (rawRect.Width <= 0 || rawRect.Height <= 0)
                throw new InvalidOperationException("Target window has empty bounds (may be minimized).");

            Bitmap? captured = CaptureWindowPrintWindow(hwnd, rawRect, extRect);
            if (captured == null)
            {
                // Fallback to desktop BitBlt if PrintWindow failed
                captured = CaptureScreenRect(extRect);
            }
            else if (includePanels && target.Pid > 0)
            {
                // Composite same-PID floating panels, dialogs, and QMenu/QComboBox popups strictly above targetHwnd
                // (mirrors macOS v0.2.9 app-composite capture without pulling in overlapping foreign apps!)
                var overlays = WindowManager.Shared.SamePidOverlayWindowsAbove(hwnd, target.Pid, extRect);
                if (overlays.Count > 0)
                {
                    using var g = Graphics.FromImage(captured);
                    foreach (var ov in overlays)
                    {
                        using var ovBmp = CaptureWindowPrintWindow(ov.hwnd, ov.rawRect, ov.extRect);
                        if (ovBmp != null)
                        {
                            g.DrawImage(ovBmp, ov.extRect.Left - extRect.Left, ov.extRect.Top - extRect.Top, ov.extRect.Width, ov.extRect.Height);
                        }
                    }
                }
            }

            var fp = FrameFingerprint.FromBitmap(captured);
            return (captured, fp, extRect, winInfo?.AppName, winInfo?.Title);
        }

        private static Bitmap? CaptureWindowPrintWindow(IntPtr hwnd, Rectangle rawRect, Rectangle extRect)
        {
            int rw = Math.Max(rawRect.Width, 1);
            int rh = Math.Max(rawRect.Height, 1);

            using var fullBmp = new Bitmap(rw, rh, PixelFormat.Format32bppArgb);
            bool ok;
            using (var g = Graphics.FromImage(fullBmp))
            {
                IntPtr hdc = g.GetHdc();
                try
                {
                    ok = NativeMethods.PrintWindow(hwnd, hdc, NativeMethods.PW_RENDERFULLCONTENT);
                    if (!ok) ok = NativeMethods.PrintWindow(hwnd, hdc, 0);
                }
                finally
                {
                    g.ReleaseHdc(hdc);
                }
            }
            if (!ok) return null;

            // Crop invisible Windows 10/11 DWM drop-shadow padding so 0..1000 is pixel-exact!
            int cx = Math.Clamp(extRect.Left - rawRect.Left, 0, Math.Max(0, rw - 1));
            int cy = Math.Clamp(extRect.Top - rawRect.Top, 0, Math.Max(0, rh - 1));
            int cw = Math.Clamp(extRect.Width, 1, rw - cx);
            int ch = Math.Clamp(extRect.Height, 1, rh - cy);

            var cropped = new Bitmap(cw, ch, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(cropped))
            {
                g.DrawImage(fullBmp, new Rectangle(0, 0, cw, ch), new Rectangle(cx, cy, cw, ch), GraphicsUnit.Pixel);
            }
            return cropped;
        }

        private static Bitmap CaptureScreenRect(Rectangle rect)
        {
            int w = Math.Max(rect.Width, 1);
            int h = Math.Max(rect.Height, 1);
            var bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                IntPtr hdcDest = g.GetHdc();
                IntPtr hdcSrc = NativeMethods.GetDC(IntPtr.Zero);
                try
                {
                    NativeMethods.BitBlt(hdcDest, 0, 0, w, h, hdcSrc, rect.Left, rect.Top, NativeMethods.SRCCOPY);
                }
                finally
                {
                    NativeMethods.ReleaseDC(IntPtr.Zero, hdcSrc);
                    g.ReleaseHdc(hdcDest);
                }
            }
            return bmp;
        }

        /// <summary>Smart visual settle matching macOS v0.2.9 timings (105ms stable window, 22ms poll, 380ms react deadline).</summary>
        public async Task<(Bitmap image, DiffMetrics metrics, Rectangle bounds, string? appName, string? title)> WaitForSettleAsync(
            CaptureTarget target,
            FrameFingerprint beforeFP,
            int timeoutMs = 1200,
            int stableMs = 105,
            Func<bool>? abortCheck = null,
            bool includePanels = true)
        {
            var sw = Stopwatch.StartNew();
            int reactDeadlineMs = Math.Min(380, Math.Max(120, timeoutMs));
            int hardDeadlineMs = Math.Max(150, timeoutMs);
            int stableTargetMs = Math.Max(50, stableMs);

            Bitmap? bestImg = null;
            FrameFingerprint prevFP = beforeFP;
            (double pct, int[]? bboxNorm) bestDiff = (0.0, null);
            bool sawChange = false;
            long stableSinceMs = -1;
            Rectangle lastBounds = Rectangle.Empty;
            string? lastApp = null;
            string? lastTitle = null;

            while (sw.ElapsedMilliseconds < hardDeadlineMs)
            {
                if (abortCheck?.Invoke() == true) break;

                var snap = GrabRawImage(target, includePanels);
                bestImg?.Dispose();
                bestImg = snap.image;
                lastBounds = snap.bounds;
                lastApp = snap.appName;
                lastTitle = snap.title;

                var fromBefore = beforeFP.DiffAgainst(snap.fp);
                var fromPrev = prevFP.DiffAgainst(snap.fp);
                prevFP = snap.fp;

                long now = sw.ElapsedMilliseconds;
                if (fromBefore.pct > 0.005)
                {
                    sawChange = true;
                    bestDiff = fromBefore;
                    if (fromPrev.pct < 0.25)
                    {
                        if (stableSinceMs < 0) stableSinceMs = now;
                    }
                    else
                    {
                        stableSinceMs = -1;
                    }
                }
                else if (sawChange)
                {
                    if (fromPrev.pct < 0.25)
                    {
                        if (stableSinceMs < 0) stableSinceMs = now;
                    }
                    else
                    {
                        stableSinceMs = -1;
                    }
                }

                if (sawChange && stableSinceMs >= 0 && (now - stableSinceMs) >= stableTargetMs)
                    break;
                if (!sawChange && now >= reactDeadlineMs)
                    break;

                await Task.Delay(22);
            }

            if (bestImg == null)
            {
                var snap = GrabRawImage(target, includePanels);
                bestImg = snap.image;
                lastBounds = snap.bounds;
                lastApp = snap.appName;
                lastTitle = snap.title;
            }

            var finalFP = FrameFingerprint.FromBitmap(bestImg);
            var finalDiff = beforeFP.DiffAgainst(finalFP);
            // 0.005% = one fingerprint cell (160x100 grid): catches single-digit edits in numeric fields too.
            bool changed = sawChange || finalDiff.pct > 0.005;
            var metrics = new DiffMetrics
            {
                Changed = changed,
                ChangedPct = Math.Round(finalDiff.pct, 2),
                ChangedBBox = finalDiff.bboxNorm ?? bestDiff.bboxNorm,
                Settled = (stableSinceMs >= 0) || !changed,
                ElapsedMs = (int)sw.ElapsedMilliseconds
            };
            return (bestImg, metrics, lastBounds, lastApp, lastTitle);
        }

        public RenderedFrame RenderFrame(
            Bitmap rawImage,
            CaptureTarget target,
            Rectangle bounds,
            string? appName,
            string? title,
            double[]? zoomNorm = null,
            int maxDim = 1440,
            bool drawGrid = false,
            bool drawRuler = false,
            List<(double xNorm, double yNorm, string label)>? markers = null,
            bool usePng = false,
            int captureMs = 0,
            bool persist = true)
        {
            var cropRectNorm = new RectangleF(0, 0, 1, 1);
            Rectangle srcRect = new Rectangle(0, 0, rawImage.Width, rawImage.Height);

            if (zoomNorm != null && zoomNorm.Length == 4)
            {
                double x1 = Math.Clamp(zoomNorm[0] / 1000.0, 0.0, 0.99);
                double y1 = Math.Clamp(zoomNorm[1] / 1000.0, 0.0, 0.99);
                double x2 = Math.Clamp(zoomNorm[2] / 1000.0, x1 + 0.01, 1.0);
                double y2 = Math.Clamp(zoomNorm[3] / 1000.0, y1 + 0.01, 1.0);
                cropRectNorm = new RectangleF((float)x1, (float)y1, (float)(x2 - x1), (float)(y2 - y1));

                int px = (int)Math.Floor(x1 * rawImage.Width);
                int py = (int)Math.Floor(y1 * rawImage.Height);
                int pw = Math.Max(8, (int)Math.Round((x2 - x1) * rawImage.Width));
                int ph = Math.Max(8, (int)Math.Round((y2 - y1) * rawImage.Height));
                pw = Math.Min(pw, rawImage.Width - px);
                ph = Math.Min(ph, rawImage.Height - py);
                srcRect = new Rectangle(px, py, Math.Max(1, pw), Math.Max(1, ph));
            }

            int cap = (zoomNorm != null) ? Math.Max(maxDim, 1600) : maxDim;
            double scale = Math.Min(1.0, cap / (double)Math.Max(Math.Max(srcRect.Width, srcRect.Height), 1));
            int outW = Math.Max(16, (int)Math.Round(srcRect.Width * scale));
            int outH = Math.Max(16, (int)Math.Round(srcRect.Height * scale));

            using var outBmp = new Bitmap(outW, outH, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(outBmp))
            {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.DrawImage(rawImage, new Rectangle(0, 0, outW, outH), srcRect, GraphicsUnit.Pixel);

                if (drawGrid) DrawCoordinateGrid(g, outW, outH);
                else if (drawRuler) DrawEdgeRuler(g, outW, outH);

                if (markers != null && markers.Count > 0) DrawClickMarkers(g, outW, outH, markers);
            }

            string fid = NextFrameID();
            if (!persist)
            {
                // OCR-only captures: register the viewport coordinate space, but write no image file/JPEG to disk.
                var vpOnly = new ViewportState
                {
                    FrameID = fid,
                    Target = target,
                    TargetBounds = bounds,
                    CropNorm = cropRectNorm,
                    ImageWidth = outW,
                    ImageHeight = outH,
                    AppName = appName,
                    WindowTitle = title
                };
                SaveViewport(vpOnly);
                return new RenderedFrame
                {
                    Viewport = vpOnly,
                    Base64 = "",
                    MimeType = "",
                    FilePath = "",
                    CaptureMs = captureMs
                };
            }

            bool wantPng = usePng || (zoomNorm != null);
            string ext = wantPng ? "png" : "jpg";
            string mime = wantPng ? "image/png" : "image/jpeg";
            string filePath = Path.Combine(CacheDir, $"{fid}.{ext}");

            byte[] encoded;
            using (var ms = new MemoryStream())
            {
                if (wantPng)
                {
                    outBmp.Save(ms, ImageFormat.Png);
                }
                else
                {
                    var jpegCodec = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
                    using var ep = new EncoderParameters(1);
                    ep.Param[0] = new EncoderParameter(Encoder.Quality, 84L);
                    outBmp.Save(ms, jpegCodec, ep);
                }
                encoded = ms.ToArray();
            }

            try { File.WriteAllBytes(filePath, encoded); } catch { }
            PruneCacheFilesAsync();

            var vp = new ViewportState
            {
                FrameID = fid,
                Target = target,
                TargetBounds = bounds,
                CropNorm = cropRectNorm,
                ImageWidth = outW,
                ImageHeight = outH,
                AppName = appName,
                WindowTitle = title
            };
            SaveViewport(vp);

            return new RenderedFrame
            {
                Viewport = vp,
                Base64 = Convert.ToBase64String(encoded),
                MimeType = mime,
                FilePath = filePath,
                CaptureMs = captureMs
            };
        }

        private static void DrawCoordinateGrid(Graphics g, int w, int h)
        {
            using var pen = new Pen(Color.FromArgb(115, 0, 217, 255), 1f) { DashPattern = new[] { 4f, 4f } };
            using var font = new Font("Consolas", 9.5f, FontStyle.Bold);
            using var bgBrush = new SolidBrush(Color.FromArgb(165, 0, 0, 0));
            using var fgBrush = new SolidBrush(Color.White);

            for (int step = 100; step <= 900; step += 100)
            {
                float x = step / 1000f * w;
                float y = step / 1000f * h;
                g.DrawLine(pen, x, 0, x, h);
                g.DrawLine(pen, 0, y, w, y);

                string s = step.ToString();
                g.FillRectangle(bgBrush, x + 2, 2, 28, 14);
                g.DrawString(s, font, fgBrush, x + 2, 2);
                g.FillRectangle(bgBrush, 2, y - 7, 28, 14);
                g.DrawString(s, font, fgBrush, 2, y - 7);
            }
        }

        private static void DrawEdgeRuler(Graphics g, int w, int h)
        {
            using var darkMajor = new Pen(Color.FromArgb(185, 0, 0, 0), 2.6f);
            using var darkMinor = new Pen(Color.FromArgb(165, 0, 0, 0), 1.8f);
            using var cyanMajor = new Pen(Color.FromArgb(235, 64, 217, 255), 1.2f);
            using var cyanMinor = new Pen(Color.FromArgb(165, 64, 217, 255), 0.9f);
            using var font = new Font("Consolas", 8.5f, FontStyle.Bold);
            using var bgBrush = new SolidBrush(Color.FromArgb(185, 10, 15, 25));
            using var fgBrush = new SolidBrush(Color.FromArgb(245, 217, 245, 255));

            for (int step = 50; step <= 950; step += 50)
            {
                bool major = step % 100 == 0;
                float len = major ? 10f : 5f;
                float x = step / 1000f * w;
                float y = step / 1000f * h;

                g.DrawLine(major ? darkMajor : darkMinor, x, 0, x, len);
                g.DrawLine(major ? darkMajor : darkMinor, 0, y, len, y);
                g.DrawLine(major ? cyanMajor : cyanMinor, x, 0, x, len);
                g.DrawLine(major ? cyanMajor : cyanMinor, 0, y, len, y);

                if (major)
                {
                    string s = step.ToString();
                    g.FillRectangle(bgBrush, x + 2, 1, 25, 13);
                    g.DrawString(s, font, fgBrush, x + 2, 1);
                    g.FillRectangle(bgBrush, 2, y - 6, 25, 13);
                    g.DrawString(s, font, fgBrush, 2, y - 6);
                }
            }
        }

        private static void DrawClickMarkers(Graphics g, int w, int h, List<(double xNorm, double yNorm, string label)> markers)
        {
            using var halo = new Pen(Color.FromArgb(215, 0, 0, 0), 4.5f);
            using var ring = new Pen(Color.FromArgb(242, 255, 38, 140), 2.2f);
            using var dot = new SolidBrush(Color.FromArgb(255, 255, 38, 140));

            foreach (var m in markers)
            {
                float x = (float)(Math.Clamp(m.xNorm / 1000.0, 0, 1) * w);
                float y = (float)(Math.Clamp(m.yNorm / 1000.0, 0, 1) * h);
                g.DrawEllipse(halo, x - 11, y - 11, 22, 22);
                g.DrawEllipse(ring, x - 11, y - 11, 22, 22);
                g.DrawLine(ring, x - 16, y, x + 16, y);
                g.DrawLine(ring, x, y - 16, x, y + 16);
                g.FillEllipse(dot, x - 2.5f, y - 2.5f, 5, 5);
            }
        }

        private void PruneCacheFilesAsync()
        {
            ThreadPool.QueueUserWorkItem(_ =>
            {
                try
                {
                    var files = new DirectoryInfo(CacheDir).GetFiles()
                        .OrderBy(f => f.LastWriteTimeUtc)
                        .ToList();
                    if (files.Count <= 75) return;
                    foreach (var f in files.Take(files.Count - 55))
                    {
                        try { f.Delete(); } catch { }
                    }
                }
                catch { }
            });
        }
    }
}
