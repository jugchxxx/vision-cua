using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace VisionCUA
{
    /// <summary>
    /// Captures H.264 .mp4 micro-videos on Windows using native Windows Media Foundation (IMFSinkWriter)
    /// with zero external dependencies, plus automatic ffmpeg fallback if needed.
    /// </summary>
    internal sealed class MicroVideoRecorder : IDisposable
    {
        private readonly CaptureTarget _target;
        private readonly string _outputPath;
        private readonly CancellationTokenSource _cts = new CancellationTokenSource();
        private readonly List<(string path, double ptsSec)> _tempFrames = new List<(string, double)>();
        private readonly string _frameDir;
        private Task? _captureTask;
        private int _width;
        private int _height;
        public int FrameCount { get; private set; }

        public MicroVideoRecorder(CaptureTarget target, string outputPath)
        {
            _target = target;
            _outputPath = outputPath;
            _frameDir = Path.Combine(Path.GetTempPath(), "vision-cua", $"rec_{Environment.ProcessId}_{Environment.TickCount64}");
            Directory.CreateDirectory(_frameDir);
        }

        public void Start()
        {
            var sw = Stopwatch.StartNew();
            _captureTask = Task.Run(async () =>
            {
                int idx = 0;
                while (!_cts.IsCancellationRequested)
                {
                    try
                    {
                        var (bmp, _, _, _, _) = CaptureEngine.Shared.GrabRawImage(_target);
                        using (bmp)
                        {
                            if (_width == 0)
                            {
                                double scale = Math.Min(1.0, 1280.0 / Math.Max(Math.Max(bmp.Width, bmp.Height), 1));
                                _width = Math.Max(16, ((int)Math.Round(bmp.Width * scale)) & ~1);
                                _height = Math.Max(16, ((int)Math.Round(bmp.Height * scale)) & ~1);
                            }
                            string fPath = Path.Combine(_frameDir, $"frame_{idx:D5}.bmp");
                            using var resized = new Bitmap(_width, _height, PixelFormat.Format32bppRgb);
                            using (var g = Graphics.FromImage(resized))
                            {
                                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                                g.DrawImage(bmp, 0, 0, _width, _height);
                            }
                            resized.Save(fPath, ImageFormat.Bmp);
                            _tempFrames.Add((fPath, sw.Elapsed.TotalSeconds));
                            idx++;
                            FrameCount = idx;
                        }
                    }
                    catch { }
                    try { await Task.Delay(66, _cts.Token); } catch { break; }
                }
            });
        }

        public async Task<(string path, int frames)?> StopAndEncodeAsync()
        {
            _cts.Cancel();
            if (_captureTask != null)
            {
                try { await _captureTask; } catch { }
            }

            if (_tempFrames.Count == 0 || _width <= 0 || _height <= 0)
            {
                CleanupTemp();
                return null;
            }

            bool ok = TryEncodeWithMediaFoundation() || TryEncodeWithFfmpeg();
            CleanupTemp();
            return ok && File.Exists(_outputPath) ? (_outputPath, _tempFrames.Count) : null;
        }

        private bool TryEncodeWithMediaFoundation()
        {
            bool started = false;
            IMFSinkWriter? writer = null;
            try
            {
                if (MFStartup(MF_VERSION, 0) < 0) return false;
                started = true;

                if (MFCreateSinkWriterFromURL(_outputPath, IntPtr.Zero, IntPtr.Zero, out writer) < 0 || writer == null)
                    return false;

                // Configure H.264 output media type
                if (MFCreateMediaType(out var outType) < 0) return false;
                outType.SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
                outType.SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
                outType.SetUINT32(MF_MT_AVG_BITRATE, 2_400_000);
                outType.SetUINT32(MF_MT_INTERLACE_MODE, 2); // Progressive
                outType.SetUINT64(MF_MT_FRAME_SIZE, PackUInt64((uint)_width, (uint)_height));
                outType.SetUINT64(MF_MT_FRAME_RATE, PackUInt64(15, 1));
                outType.SetUINT64(MF_MT_PIXEL_ASPECT_RATIO, PackUInt64(1, 1));
                if (writer.AddStream(outType, out uint streamIdx) < 0) return false;
                Marshal.ReleaseComObject(outType);

                // Configure RGB32 input media type
                if (MFCreateMediaType(out var inType) < 0) return false;
                inType.SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
                inType.SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
                inType.SetUINT32(MF_MT_INTERLACE_MODE, 2);
                inType.SetUINT64(MF_MT_FRAME_SIZE, PackUInt64((uint)_width, (uint)_height));
                inType.SetUINT64(MF_MT_FRAME_RATE, PackUInt64(15, 1));
                inType.SetUINT64(MF_MT_PIXEL_ASPECT_RATIO, PackUInt64(1, 1));
                if (writer.SetInputMediaType(streamIdx, inType, IntPtr.Zero) < 0) return false;
                Marshal.ReleaseComObject(inType);

                if (writer.BeginWriting() < 0) return false;

                int cbWidth = _width * 4;
                int cbBuffer = cbWidth * _height;
                long frameDur = 10_000_000L / 15; // 100ns units

                for (int i = 0; i < _tempFrames.Count; i++)
                {
                    using var bmp = new Bitmap(_tempFrames[i].path);
                    var data = bmp.LockBits(new Rectangle(0, 0, _width, _height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
                    try
                    {
                        if (MFCreateMemoryBuffer((uint)cbBuffer, out var buffer) < 0) continue;
                        try
                        {
                            buffer.Lock(out IntPtr dstPtr, out _, out _);
                            try
                            {
                                // Media Foundation RGB32 expects bottom-up scanlines
                                for (int y = 0; y < _height; y++)
                                {
                                    IntPtr srcRow = IntPtr.Add(data.Scan0, (_height - 1 - y) * data.Stride);
                                    IntPtr dstRow = IntPtr.Add(dstPtr, y * cbWidth);
                                    CopyMemory(dstRow, srcRow, (UIntPtr)cbWidth);
                                }
                            }
                            finally { buffer.Unlock(); }

                            buffer.SetCurrentLength((uint)cbBuffer);
                            if (MFCreateSample(out var sample) >= 0)
                            {
                                try
                                {
                                    sample.AddBuffer(buffer);
                                    long pts = (long)(_tempFrames[i].ptsSec * 10_000_000.0);
                                    long dur = (i + 1 < _tempFrames.Count)
                                        ? Math.Max(100_000L, (long)((_tempFrames[i + 1].ptsSec - _tempFrames[i].ptsSec) * 10_000_000.0))
                                        : frameDur;
                                    sample.SetSampleTime(pts);
                                    sample.SetSampleDuration(dur);
                                    writer.WriteSample(streamIdx, sample);
                                }
                                finally { Marshal.ReleaseComObject(sample); }
                            }
                        }
                        finally { Marshal.ReleaseComObject(buffer); }
                    }
                    finally { bmp.UnlockBits(data); }
                }

                return writer.Finalize() >= 0;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (writer != null) { try { Marshal.ReleaseComObject(writer); } catch { } }
                if (started) { try { MFShutdown(); } catch { } }
            }
        }

        private bool TryEncodeWithFfmpeg()
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = "ffmpeg",
                    Arguments = $"-y -framerate 15 -i \"{Path.Combine(_frameDir, "frame_%05d.bmp")}\" -c:v libx264 -pix_fmt yuv420p -preset ultrafast \"{_outputPath}\"",
                    CreateNoWindow = true,
                    UseShellExecute = false,
                    RedirectStandardError = true,
                    RedirectStandardOutput = true
                };
                using var p = Process.Start(psi);
                if (p == null) return false;
                p.WaitForExit(15000);
                return p.ExitCode == 0 && File.Exists(_outputPath);
            }
            catch { return false; }
        }

        private void CleanupTemp()
        {
            try { if (Directory.Exists(_frameDir)) Directory.Delete(_frameDir, true); } catch { }
        }

        public void Dispose()
        {
            _cts.Cancel();
            _cts.Dispose();
            CleanupTemp();
        }

        // MARK: - Media Foundation COM Interop (zero third-party NuGet required!)

        private const uint MF_VERSION = 0x00020070;
        private static readonly Guid MF_MT_MAJOR_TYPE = new Guid("48eba18e-f8c9-4687-bf11-0a74c9f96a8f");
        private static readonly Guid MF_MT_SUBTYPE = new Guid("f7e34c9a-42e8-4714-b74b-cb29d72c35e5");
        private static readonly Guid MF_MT_AVG_BITRATE = new Guid("20332624-fb0d-4d9e-bd0d-cbf6786c102e");
        private static readonly Guid MF_MT_INTERLACE_MODE = new Guid("e2724bb8-e676-4806-b4b2-a8d6efb44ccd");
        private static readonly Guid MF_MT_FRAME_SIZE = new Guid("1652c33d-d6b2-4012-b834-72030849a37d");
        private static readonly Guid MF_MT_FRAME_RATE = new Guid("c459a2e8-3d2c-4e44-b132-fee5156c7bb0");
        private static readonly Guid MF_MT_PIXEL_ASPECT_RATIO = new Guid("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6");
        private static readonly Guid MFMediaType_Video = new Guid("73646976-0000-0010-8000-00aa00389b71");
        private static readonly Guid MFVideoFormat_H264 = new Guid("34363248-0000-0010-8000-00aa00389b71");
        private static readonly Guid MFVideoFormat_RGB32 = new Guid("00000016-0000-0010-8000-00aa00389b71");

        private static ulong PackUInt64(uint high, uint low) => ((ulong)high << 32) | low;

        [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")]
        private static extern void CopyMemory(IntPtr dest, IntPtr src, UIntPtr count);

        [DllImport("mfplat.dll")]
        private static extern int MFStartup(uint version, uint flags);

        [DllImport("mfplat.dll")]
        private static extern int MFShutdown();

        [DllImport("mfplat.dll")]
        private static extern int MFCreateMediaType(out IMFMediaType ppMFType);

        [DllImport("mfplat.dll")]
        private static extern int MFCreateMemoryBuffer(uint cbMaxLength, out IMFMediaBuffer ppBuffer);

        [DllImport("mfplat.dll")]
        private static extern int MFCreateSample(out IMFSample ppIMFSample);

        [DllImport("mfreadwrite.dll", CharSet = CharSet.Unicode)]
        private static extern int MFCreateSinkWriterFromURL(string pwszOutputURL, IntPtr pByteStream, IntPtr pAttributes, out IMFSinkWriter ppSinkWriter);

        [ComImport, Guid("2cd2d921-c447-44a7-a13c-4adabfc247e3"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFAttributes
        {
            int GetItem(in Guid guidKey, IntPtr pValue);
            int GetItemType(in Guid guidKey, out int pType);
            int CompareItem(in Guid guidKey, IntPtr Value, out bool pbResult);
            int Compare(IMFAttributes pTheirs, int MatchType, out bool pbResult);
            int GetUINT32(in Guid guidKey, out uint punValue);
            int GetUINT64(in Guid guidKey, out ulong punValue);
            int GetDouble(in Guid guidKey, out double pfValue);
            int GetGUID(in Guid guidKey, out Guid pguidValue);
            int GetStringLength(in Guid guidKey, out uint pcchLength);
            int GetString(in Guid guidKey, IntPtr pwszValue, uint cchBufSize, out uint pcchLength);
            int GetAllocatedString(in Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);
            int GetBlobSize(in Guid guidKey, out uint pcbBlobSize);
            int GetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize, out uint pcbBlobSize);
            int GetAllocatedBlob(in Guid guidKey, out IntPtr ppBuf, out uint pcbSize);
            int GetUnknown(in Guid guidKey, in Guid riid, out IntPtr ppv);
            int SetItem(in Guid guidKey, IntPtr Value);
            int DeleteItem(in Guid guidKey);
            int DeleteAllItems();
            int SetUINT32(in Guid guidKey, uint unValue);
            int SetUINT64(in Guid guidKey, ulong unValue);
            int SetDouble(in Guid guidKey, double fValue);
            int SetGUID(in Guid guidKey, in Guid guidValue);
            int SetString(in Guid guidKey, [MarshalAs(UnmanagedType.LPWStr)] string wszValue);
            int SetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize);
            int SetUnknown(in Guid guidKey, [MarshalAs(UnmanagedType.IUnknown)] object pUnknown);
            int LockStore();
            int UnlockStore();
            int GetCount(out uint pcItems);
            int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);
            int CopyAllItems(IMFAttributes pDest);
        }

        [ComImport, Guid("44ae0fa8-ea31-4109-8d2e-4cae4997c555"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFMediaType : IMFAttributes
        {
            new int GetItem(in Guid guidKey, IntPtr pValue);
            new int GetItemType(in Guid guidKey, out int pType);
            new int CompareItem(in Guid guidKey, IntPtr Value, out bool pbResult);
            new int Compare(IMFAttributes pTheirs, int MatchType, out bool pbResult);
            new int GetUINT32(in Guid guidKey, out uint punValue);
            new int GetUINT64(in Guid guidKey, out ulong punValue);
            new int GetDouble(in Guid guidKey, out double pfValue);
            new int GetGUID(in Guid guidKey, out Guid pguidValue);
            new int GetStringLength(in Guid guidKey, out uint pcchLength);
            new int GetString(in Guid guidKey, IntPtr pwszValue, uint cchBufSize, out uint pcchLength);
            new int GetAllocatedString(in Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);
            new int GetBlobSize(in Guid guidKey, out uint pcbBlobSize);
            new int GetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize, out uint pcbBlobSize);
            new int GetAllocatedBlob(in Guid guidKey, out IntPtr ppBuf, out uint pcbSize);
            new int GetUnknown(in Guid guidKey, in Guid riid, out IntPtr ppv);
            new int SetItem(in Guid guidKey, IntPtr Value);
            new int DeleteItem(in Guid guidKey);
            new int DeleteAllItems();
            new int SetUINT32(in Guid guidKey, uint unValue);
            new int SetUINT64(in Guid guidKey, ulong unValue);
            new int SetDouble(in Guid guidKey, double fValue);
            new int SetGUID(in Guid guidKey, in Guid guidValue);
            new int SetString(in Guid guidKey, [MarshalAs(UnmanagedType.LPWStr)] string wszValue);
            new int SetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize);
            new int SetUnknown(in Guid guidKey, [MarshalAs(UnmanagedType.IUnknown)] object pUnknown);
            new int LockStore();
            new int UnlockStore();
            new int GetCount(out uint pcItems);
            new int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);
            new int CopyAllItems(IMFAttributes pDest);
            int GetMajorType(out Guid pguidMajorType);
            int IsCompressedFormat(out bool pfCompressed);
            int IsEqual(IMFMediaType pIMediaType, out uint pdwFlags);
            int GetRepresentation(in Guid guidRepresentation, out IntPtr ppvRepresentation);
            int FreeRepresentation(in Guid guidRepresentation, IntPtr pvRepresentation);
        }

        [ComImport, Guid("045FA593-8799-42b8-BC8D-8968C6453507"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFMediaBuffer
        {
            int Lock(out IntPtr ppbBuffer, out uint pcbMaxLength, out uint pcbCurrentLength);
            int Unlock();
            int GetCurrentLength(out uint pcbCurrentLength);
            int SetCurrentLength(uint cbCurrentLength);
            int GetMaxLength(out uint pcbMaxLength);
        }

        [ComImport, Guid("c40a00f2-b93a-4d80-ae8c-5a1c634f58e4"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFSample : IMFAttributes
        {
            new int GetItem(in Guid guidKey, IntPtr pValue);
            new int GetItemType(in Guid guidKey, out int pType);
            new int CompareItem(in Guid guidKey, IntPtr Value, out bool pbResult);
            new int Compare(IMFAttributes pTheirs, int MatchType, out bool pbResult);
            new int GetUINT32(in Guid guidKey, out uint punValue);
            new int GetUINT64(in Guid guidKey, out ulong punValue);
            new int GetDouble(in Guid guidKey, out double pfValue);
            new int GetGUID(in Guid guidKey, out Guid pguidValue);
            new int GetStringLength(in Guid guidKey, out uint pcchLength);
            new int GetString(in Guid guidKey, IntPtr pwszValue, uint cchBufSize, out uint pcchLength);
            new int GetAllocatedString(in Guid guidKey, out IntPtr ppwszValue, out uint pcchLength);
            new int GetBlobSize(in Guid guidKey, out uint pcbBlobSize);
            new int GetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize, out uint pcbBlobSize);
            new int GetAllocatedBlob(in Guid guidKey, out IntPtr ppBuf, out uint pcbSize);
            new int GetUnknown(in Guid guidKey, in Guid riid, out IntPtr ppv);
            new int SetItem(in Guid guidKey, IntPtr Value);
            new int DeleteItem(in Guid guidKey);
            new int DeleteAllItems();
            new int SetUINT32(in Guid guidKey, uint unValue);
            new int SetUINT64(in Guid guidKey, ulong unValue);
            new int SetDouble(in Guid guidKey, double fValue);
            new int SetGUID(in Guid guidKey, in Guid guidValue);
            new int SetString(in Guid guidKey, [MarshalAs(UnmanagedType.LPWStr)] string wszValue);
            new int SetBlob(in Guid guidKey, IntPtr pBuf, uint cbBufSize);
            new int SetUnknown(in Guid guidKey, [MarshalAs(UnmanagedType.IUnknown)] object pUnknown);
            new int LockStore();
            new int UnlockStore();
            new int GetCount(out uint pcItems);
            new int GetItemByIndex(uint unIndex, out Guid pguidKey, IntPtr pValue);
            new int CopyAllItems(IMFAttributes pDest);
            int GetSampleFlags(out uint pdwSampleFlags);
            int SetSampleFlags(uint dwSampleFlags);
            int GetSampleTime(out long phnsSampleTime);
            int SetSampleTime(long hnsSampleTime);
            int GetSampleDuration(out long phnsSampleDuration);
            int SetSampleDuration(long hnsSampleDuration);
            int GetBufferCount(out uint pdwBufferCount);
            int GetBufferByIndex(uint dwIndex, out IMFMediaBuffer ppBuffer);
            int ConvertToContiguousBuffer(out IMFMediaBuffer ppBuffer);
            int AddBuffer(IMFMediaBuffer pBuffer);
            int RemoveBufferByIndex(uint dwIndex);
            int RemoveAllBuffers();
            int GetTotalLength(out uint pcbTotalLength);
            int CopyToBuffer(IMFMediaBuffer pBuffer);
        }

        [ComImport, Guid("3137f1cd-fe5e-4805-a5d8-fb477448cb3d"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMFSinkWriter
        {
            int AddStream(IMFMediaType pTargetMediaType, out uint pdwStreamIndex);
            int SetInputMediaType(uint dwStreamIndex, IMFMediaType pInputMediaType, IntPtr pEncodingParameters);
            int BeginWriting();
            int WriteSample(uint dwStreamIndex, IMFSample pSample);
            int SendStreamTick(uint dwStreamIndex, long llTimestamp);
            int PlaceMarker(uint dwStreamIndex, IntPtr pvContext);
            int NotifyEndOfSegment(uint dwStreamIndex);
            int Flush(uint dwStreamIndex);
            int Finalize();
            int GetServiceForStream(uint dwStreamIndex, in Guid guidService, in Guid riid, out IntPtr ppvObject);
            int GetStatistics(uint dwStreamIndex, IntPtr pStats);
        }
    }
}
