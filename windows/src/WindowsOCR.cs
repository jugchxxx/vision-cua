using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Security.Cryptography;

namespace VisionCUA
{
    /// <summary>
    /// One recognized text line in full-window normalized 0..1000 coordinates (top-left origin),
    /// ready to feed straight into `act` clicks.
    /// </summary>
    internal sealed class OCRLine
    {
        public string Text { get; init; } = "";
        public int[] BboxNorm { get; init; } = Array.Empty<int>();
        public int[] Center { get; init; } = Array.Empty<int>();
        public double? Confidence { get; init; }

        public JsonObject ToJson()
        {
            var obj = new JsonObject
            {
                ["text"] = Text,
                ["bbox_norm"] = new JsonArray(BboxNorm[0], BboxNorm[1], BboxNorm[2], BboxNorm[3]),
                ["center"] = new JsonArray(Center[0], Center[1])
            };
            if (Confidence.HasValue) obj["confidence"] = Confidence.Value;
            return obj;
        }
    }

    /// <summary>
    /// Native Windows OCR (Windows.Media.Ocr.OcrEngine, built into Windows 10 2004+/11, zero external binaries).
    /// </summary>
    internal static class WindowsOCR
    {
        public static async Task<(List<OCRLine> lines, string[] languages, int ocrMs)> RecognizeAsync(
            Bitmap crop,
            RectangleF regionNorm,
            string[]? requestedLanguages)
        {
            var sw = Stopwatch.StartNew();
            Bitmap work = crop;
            bool disposeWork = false;
            int maxDim = Math.Max(crop.Width, crop.Height);
            if (maxDim > 0 && maxDim < 900)
            {
                double factor = Math.Min(2.0, 1800.0 / maxDim);
                if (factor > 1.05)
                {
                    work = ResizeBitmap(crop, factor);
                    disposeWork = true;
                }
            }

            try
            {
                var available = OcrEngine.AvailableRecognizerLanguages
                    .Select(l => l.LanguageTag)
                    .Where(t => !string.IsNullOrWhiteSpace(t))
                    .ToList();

                OcrEngine? engine = null;
                string usedLanguage = "";
                var requested = requestedLanguages ?? new[] { "ru-RU", "en-US" };
                foreach (var req in requested)
                {
                    if (engine != null) break;
                    string? tag = available.FirstOrDefault(a => a.Equals(req, StringComparison.OrdinalIgnoreCase));
                    if (tag == null)
                    {
                        string prefix = req.Split('-')[0];
                        tag = available.FirstOrDefault(a => a.StartsWith(prefix, StringComparison.OrdinalIgnoreCase));
                    }
                    if (tag == null) continue;
                    try
                    {
                        engine = OcrEngine.TryCreateFromLanguage(new Language(tag));
                        if (engine != null) usedLanguage = tag;
                    }
                    catch { }
                }
                if (engine == null)
                {
                    foreach (var tag in available)
                    {
                        try
                        {
                            engine = OcrEngine.TryCreateFromLanguage(new Language(tag));
                            if (engine != null) { usedLanguage = tag; break; }
                        }
                        catch { }
                    }
                }
                if (engine == null)
                {
                    engine = OcrEngine.TryCreateFromUserProfileLanguages();
                    if (engine != null) usedLanguage = engine.RecognizerLanguage?.LanguageTag ?? "";
                }
                if (engine == null)
                {
                    throw new InvalidOperationException(
                        "No Windows OCR recognizer available. Install an OCR language pack (Settings -> Time & language -> Language & region).");
                }

                using var sb = ToSoftwareBitmap(work);
                var result = await engine.RecognizeAsync(sb);

                var lines = new List<OCRLine>();
                foreach (var line in result.Lines)
                {
                    string text = (line.Text ?? "").Trim();
                    if (text.Length == 0) continue;
                    double minX = double.MaxValue, minY = double.MaxValue, maxX = double.MinValue, maxY = double.MinValue;
                    bool any = false;
                    foreach (var word in line.Words)
                    {
                        var r = word.BoundingRect;
                        if (r.Width <= 0 || r.Height <= 0) continue;
                        any = true;
                        if (r.X < minX) minX = r.X;
                        if (r.Y < minY) minY = r.Y;
                        if (r.X + r.Width > maxX) maxX = r.X + r.Width;
                        if (r.Y + r.Height > maxY) maxY = r.Y + r.Height;
                    }
                    if (!any) continue;

                    // Windows OCR BoundingRect is top-left origin pixel space of `work`.
                    // Map crop-local normalized coords into full-window coordinates (same as macOS Vision backend).
                    double lx1 = minX / work.Width;
                    double lx2 = maxX / work.Width;
                    double ly1 = minY / work.Height;
                    double ly2 = maxY / work.Height;
                    double wx1 = regionNorm.X + lx1 * regionNorm.Width;
                    double wx2 = regionNorm.X + lx2 * regionNorm.Width;
                    double wy1 = regionNorm.Y + ly1 * regionNorm.Height;
                    double wy2 = regionNorm.Y + ly2 * regionNorm.Height;

                    int Clamp(double v) => Math.Clamp((int)Math.Round(v * 1000.0), 0, 1000);
                    lines.Add(new OCRLine
                    {
                        Text = text,
                        BboxNorm = new[] { Clamp(wx1), Clamp(wy1), Clamp(wx2), Clamp(wy2) },
                        Center = new[] { Clamp((wx1 + wx2) / 2.0), Clamp((wy1 + wy2) / 2.0) }
                    });
                }
                lines.Sort((a, b) =>
                {
                    if (Math.Abs(a.BboxNorm[1] - b.BboxNorm[1]) > 25) return a.BboxNorm[1].CompareTo(b.BboxNorm[1]);
                    return a.BboxNorm[0].CompareTo(b.BboxNorm[0]);
                });

                var langs = string.IsNullOrEmpty(usedLanguage) ? Array.Empty<string>() : new[] { usedLanguage };
                return (lines, langs, (int)sw.ElapsedMilliseconds);
            }
            finally
            {
                if (disposeWork) work.Dispose();
            }
        }

        private static Bitmap ResizeBitmap(Bitmap src, double factor)
        {
            int w = Math.Max(1, (int)Math.Round(src.Width * factor));
            int h = Math.Max(1, (int)Math.Round(src.Height * factor));
            var dst = new Bitmap(w, h, PixelFormat.Format32bppArgb);
            using var g = Graphics.FromImage(dst);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.DrawImage(src, new Rectangle(0, 0, w, h), 0, 0, src.Width, src.Height, GraphicsUnit.Pixel);
            return dst;
        }

        private static SoftwareBitmap ToSoftwareBitmap(Bitmap bmp)
        {
            int w = bmp.Width, h = bmp.Height;
            var rect = new Rectangle(0, 0, w, h);
            var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            byte[] pixels = new byte[w * h * 4];
            try
            {
                for (int y = 0; y < h; y++)
                {
                    Marshal.Copy(data.Scan0 + y * data.Stride, pixels, y * w * 4, w * 4);
                }
            }
            finally
            {
                bmp.UnlockBits(data);
            }
            var buffer = CryptographicBuffer.CreateFromByteArray(pixels);
            return SoftwareBitmap.CreateCopyFromBuffer(buffer, BitmapPixelFormat.Bgra8, w, h, BitmapAlphaMode.Ignore);
        }
    }
}
