using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Text.Json.Nodes;

namespace VisionCUA
{
    internal sealed class WindowInfo
    {
        public long WindowID { get; init; }
        public int Pid { get; init; }
        public string AppName { get; init; } = "";
        public string ProcessPath { get; init; } = "";
        public string Title { get; init; } = "";
        public Rectangle Bounds { get; init; }
        public int[] BoundsNorm { get; init; } = Array.Empty<int>();
        public bool IsOnScreen { get; init; }
        public bool IsFrontmost { get; init; }
        public bool IsFloating { get; init; }

        public JsonObject ToJson()
        {
            var obj = new JsonObject
            {
                ["window_id"] = WindowID,
                ["pid"] = Pid,
                ["app"] = AppName,
                ["bundle_id"] = ProcessPath,
                ["title"] = Title,
                ["bounds_norm"] = new JsonArray(BoundsNorm[0], BoundsNorm[1], BoundsNorm[2], BoundsNorm[3]),
                ["bounds_px"] = new JsonArray(Bounds.X, Bounds.Y, Bounds.Width, Bounds.Height),
                ["on_screen"] = IsOnScreen,
                ["frontmost"] = IsFrontmost
            };
            if (IsFloating) obj["floating"] = true;
            return obj;
        }
    }

    internal sealed class CaptureTarget
    {
        public bool IsDisplay { get; init; }
        public IntPtr Hwnd { get; init; }
        public int Pid { get; init; }

        public string CacheKey => IsDisplay ? "display_primary" : $"window_{Hwnd.ToInt64()}";

        public static CaptureTarget ForWindow(IntPtr hwnd, int pid) =>
            new CaptureTarget { IsDisplay = false, Hwnd = hwnd, Pid = pid };

        public static CaptureTarget ForPrimaryDisplay() =>
            new CaptureTarget { IsDisplay = true, Hwnd = IntPtr.Zero, Pid = 0 };
    }

    internal sealed class ViewportState
    {
        public string FrameID { get; init; } = "";
        public CaptureTarget Target { get; init; } = CaptureTarget.ForPrimaryDisplay();
        public Rectangle TargetBounds { get; init; }
        public RectangleF CropNorm { get; init; } = new RectangleF(0, 0, 1, 1);
        public int ImageWidth { get; init; }
        public int ImageHeight { get; init; }
        public string? AppName { get; init; }
        public string? WindowTitle { get; init; }
        public long CreatedAtTicks { get; init; } = Environment.TickCount64;

        /// <summary>Converts normalized 0..1000 coordinates in the returned frame to global screen pixels.</summary>
        public Point ToGlobalPoint(double normX, double normY)
        {
            double fx = Math.Clamp(normX / 1000.0, 0.0, 1.0);
            double fy = Math.Clamp(normY / 1000.0, 0.0, 1.0);
            double targetX = CropNorm.X + fx * CropNorm.Width;
            double targetY = CropNorm.Y + fy * CropNorm.Height;
            int gx = (int)Math.Round(TargetBounds.X + targetX * TargetBounds.Width);
            int gy = (int)Math.Round(TargetBounds.Y + targetY * TargetBounds.Height);
            return new Point(gx, gy);
        }

        /// <summary>Converts global screen pixels back to 0..1000 coordinates in this viewport.</summary>
        public PointF ToFrameNorm(Point globalPt)
        {
            double tw = Math.Max(TargetBounds.Width, 1);
            double th = Math.Max(TargetBounds.Height, 1);
            double tx = (globalPt.X - TargetBounds.X) / tw;
            double ty = (globalPt.Y - TargetBounds.Y) / th;
            double fx = (tx - CropNorm.X) / Math.Max(CropNorm.Width, 0.0001);
            double fy = (ty - CropNorm.Y) / Math.Max(CropNorm.Height, 0.0001);
            return new PointF((float)(fx * 1000.0), (float)(fy * 1000.0));
        }
    }

    internal sealed class FrameFingerprint
    {
        public const int GridW = 160;
        public const int GridH = 100;
        public readonly byte[] Luma;

        private FrameFingerprint(byte[] luma) => Luma = luma;

        public static unsafe FrameFingerprint FromBitmap(Bitmap bmp)
        {
            var small = new Bitmap(GridW, GridH, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(small))
            {
                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                g.DrawImage(bmp, 0, 0, GridW, GridH);
            }

            var luma = new byte[GridW * GridH];
            var rect = new Rectangle(0, 0, GridW, GridH);
            var data = small.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                byte* ptr = (byte*)data.Scan0;
                for (int y = 0; y < GridH; y++)
                {
                    byte* row = ptr + y * data.Stride;
                    for (int x = 0; x < GridW; x++)
                    {
                        byte b = row[x * 4 + 0];
                        byte g = row[x * 4 + 1];
                        byte r = row[x * 4 + 2];
                        luma[y * GridW + x] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
                    }
                }
            }
            finally
            {
                small.UnlockBits(data);
                small.Dispose();
            }
            return new FrameFingerprint(luma);
        }

        public (double pct, int[]? bboxNorm) DiffAgainst(FrameFingerprint other)
        {
            int minX = GridW, minY = GridH, maxX = -1, maxY = -1;
            int changed = 0;
            for (int y = 0; y < GridH; y++)
            {
                int rowOff = y * GridW;
                for (int x = 0; x < GridW; x++)
                {
                    int delta = Math.Abs(Luma[rowOff + x] - other.Luma[rowOff + x]);
                    if (delta > 14)
                    {
                        changed++;
                        if (x < minX) minX = x;
                        if (y < minY) minY = y;
                        if (x > maxX) maxX = x;
                        if (y > maxY) maxY = y;
                    }
                }
            }
            double pct = (double)changed / (GridW * GridH) * 100.0;
            if (changed == 0) return (0.0, null);
            return (pct, new[]
            {
                (int)Math.Floor(minX / (double)GridW * 1000.0),
                (int)Math.Floor(minY / (double)GridH * 1000.0),
                (int)Math.Ceiling((maxX + 1) / (double)GridW * 1000.0),
                (int)Math.Ceiling((maxY + 1) / (double)GridH * 1000.0)
            });
        }
    }

    internal sealed class DiffMetrics
    {
        public bool Changed { get; init; }
        public double ChangedPct { get; init; }
        public int[]? ChangedBBox { get; init; }
        public bool Settled { get; init; }
        public int ElapsedMs { get; init; }
    }

    internal sealed class AXHint
    {
        public string Role { get; init; } = "";
        public string Title { get; init; } = "";
        public int NormX { get; init; }
        public int NormY { get; init; }
        public int[] BoundsNorm { get; init; } = Array.Empty<int>();

        public JsonObject ToJson() => new JsonObject
        {
            ["role"] = Role,
            ["title"] = Title,
            ["x"] = NormX,
            ["y"] = NormY,
            ["bbox"] = new JsonArray(BoundsNorm[0], BoundsNorm[1], BoundsNorm[2], BoundsNorm[3])
        };
    }

    internal sealed class StepOutcome
    {
        public string Op { get; init; } = "";
        public bool Ok { get; init; }
        public string Backend { get; init; } = "";
        public string? Detail { get; init; }

        public JsonObject ToJson()
        {
            var obj = new JsonObject
            {
                ["op"] = Op,
                ["ok"] = Ok,
                ["backend"] = Backend
            };
            if (!string.IsNullOrEmpty(Detail))
                obj["detail"] = Detail;
            return obj;
        }
    }
}
