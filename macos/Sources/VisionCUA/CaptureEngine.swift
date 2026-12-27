import Foundation
import CoreGraphics
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import AppKit

// MARK: - Lightweight Luma Fingerprint for <1ms Settle & Diff

struct FrameFingerprint {
    static let gridW = 160
    static let gridH = 100
    let bytes: [UInt8] // gridW * gridH grayscale luma values

    static func from(image: CGImage) -> FrameFingerprint {
        let w = gridW
        let h = gridH
        var data = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        data.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return FrameFingerprint(bytes: data)
    }

    func diff(against other: FrameFingerprint, lumaThreshold: Int = 14) -> (pct: Double, bboxNorm: [Int]?) {
        let count = bytes.count
        guard count == other.bytes.count, count == Self.gridW * Self.gridH else {
            return (100.0, [0, 0, 1000, 1000])
        }
        var changed = 0
        var minX = Self.gridW
        var minY = Self.gridH
        var maxX = -1
        var maxY = -1

        for y in 0..<Self.gridH {
            let rowOff = y * Self.gridW
            for x in 0..<Self.gridW {
                let idx = rowOff + x
                let d = abs(Int(bytes[idx]) - Int(other.bytes[idx]))
                if d > lumaThreshold {
                    changed += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        let pct = (Double(changed) / Double(count)) * 100.0
        // Even a single changed fingerprint cell (>14 luma delta) is a real localized change
        // (e.g. one digit in a numeric field = ~0.01-0.04%), so never drop its bbox.
        guard changed >= 1, maxX >= minX, maxY >= minY else {
            return (pct, nil)
        }

        // CGContext top/bottom orientation: memory row 0 is top of image in CGContext bitmap
        let x1 = Int((Double(minX) / Double(Self.gridW) * 1000.0).rounded(.down))
        let y1 = Int((Double(minY) / Double(Self.gridH) * 1000.0).rounded(.down))
        let x2 = Int((Double(maxX + 1) / Double(Self.gridW) * 1000.0).rounded(.up))
        let y2 = Int((Double(maxY + 1) / Double(Self.gridH) * 1000.0).rounded(.up))
        return (pct, [max(0, x1), max(0, y1), min(1000, x2), min(1000, y2)])
    }
}

// MARK: - Hardware H.264 + AAC Micro-Video Recorder

final class MicroVideoRecorder {
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private let outputURL: URL
    private let targetWidth: Int
    private let targetHeight: Int
    private let lock = NSLock()
    private var started = false
    private var finished = false
    private var startTime: CMTime = .invalid
    private var lastPTS: CMTime = .invalid
    private var frameCount = 0

    init(outputURL: URL, sourceWidth: Int, sourceHeight: Int, captureAudio: Bool, maxDim: Int = 1280) throws {
        self.outputURL = outputURL
        try? FileManager.default.removeItem(at: outputURL)

        let scale = min(1.0, Double(maxDim) / Double(max(sourceWidth, sourceHeight, 1)))
        // H.264 requires even width/height >= 16
        let w = max(16, (Int((Double(sourceWidth) * scale).rounded()) / 2) * 2)
        let h = max(16, (Int((Double(sourceHeight) * scale).rounded()) / 2) * 2)
        self.targetWidth = w
        self.targetHeight = h

        self.writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_500_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ]
        self.videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        self.videoInput.expectsMediaDataInRealTime = true

        let srcAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h
        ]
        self.adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: srcAttrs
        )
        if writer.canAdd(videoInput) {
            writer.add(videoInput)
        }

        if captureAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
                AVEncoderBitRateKey: 128_000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                self.audioInput = aInput
            } else {
                self.audioInput = nil
            }
        } else {
            self.audioInput = nil
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "VisionCUA", code: 500, userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter failed to start"])
        }
    }

    func appendCGImage(_ image: CGImage, ptsSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, writer.status == .writing else { return }

        let pts = CMTime(seconds: ptsSeconds, preferredTimescale: 600)
        if !started {
            writer.startSession(atSourceTime: pts)
            startTime = pts
            started = true
        }
        if lastPTS.isValid && pts <= lastPTS {
            return
        }
        guard videoInput.isReadyForMoreMediaData else { return }
        guard let pool = adaptor.pixelBufferPool else { return }

        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else { return }

        let ciImg = CIImage(cgImage: image)
        let sx = CGFloat(targetWidth) / max(ciImg.extent.width, 1)
        let sy = CGFloat(targetHeight) / max(ciImg.extent.height, 1)
        let scaled = ciImg.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        ciContext.render(scaled, to: pb, bounds: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), colorSpace: CGColorSpaceCreateDeviceRGB())

        if adaptor.append(pb, withPresentationTime: pts) {
            lastPTS = pts
            frameCount += 1
        }
    }

    func appendAudioSample(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, started, let aInput = audioInput, writer.status == .writing, aInput.isReadyForMoreMediaData else {
            return
        }
        aInput.append(sampleBuffer)
    }

    func finish() async -> (url: URL, frameCount: Int)? {
        let shouldFinish: Bool = lock.withLock {
            if finished { return false }
            finished = true
            return started && frameCount > 0
        }

        guard shouldFinish else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            return nil
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                cont.resume()
            }
        }
        if writer.status == .completed {
            return (outputURL, frameCount)
        }
        return nil
    }
}

// MARK: - Non-Blocking Timeout Helper for ScreenCaptureKit XPC Calls

private final class TimeoutBox<T>: @unchecked Sendable {
    let lock = NSLock()
    var cont: CheckedContinuation<T, Error>?

    func resume(with result: Result<T, Error>) {
        let pending: CheckedContinuation<T, Error>? = lock.withLock {
            let c = cont
            cont = nil
            return c
        }
        pending?.resume(with: result)
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

/// Runs an async ScreenCaptureKit XPC call with a hard wall-clock timeout that returns immediately
/// even if Apple's `replayd` XPC connection stalls or drops its completion handler.
private func runWithTimeout<T>(
    seconds: Double,
    label: String,
    _ work: @escaping () async throws -> T
) async throws -> T {
    let box = TimeoutBox<T>()
    let workBox = UncheckedBox(value: work)
    return try await withCheckedThrowingContinuation { cont in
        box.lock.withLock { box.cont = cont }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
            box.resume(with: .failure(NSError(
                domain: "VisionCUA",
                code: -408,
                userInfo: [NSLocalizedDescriptionKey: "\(label) timed out after \(String(format: "%.1f", seconds))s"]
            )))
        }
        Task.detached(priority: .userInitiated) {
            do {
                let val = try await workBox.value()
                box.resume(with: .success(val))
            } catch {
                box.resume(with: .failure(error))
            }
        }
    }
}

// MARK: - Hot Stream Holder (per active capture target)

private final class HotStreamSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let target: CaptureTarget
    let filter: SCContentFilter
    var config: SCStreamConfiguration
    var stream: SCStream!
    let captureAudio: Bool
    let displayFrame: CGRect?
    let usesAppComposite: Bool
    var lastBounds: CGRect
    var cachedAppName: String?
    var cachedTitle: String?
    let streamQueue = DispatchQueue(label: "visioncua.scstream", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private let lock = NSLock()
    private var latestImage: CGImage?
    private var latestFingerprint: FrameFingerprint?
    private var latestFrameSeq: UInt64 = 0
    private var latestTimestamp: CFAbsoluteTime = 0
    private var lastUsedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var activeRecorder: MicroVideoRecorder?
    private var recorderStartWall: CFAbsoluteTime = 0
    private var stopped = false
    private var startCont: CheckedContinuation<Void, Error>?
    private var earlyStopError: Error?

    init(
        target: CaptureTarget,
        filter: SCContentFilter,
        config: SCStreamConfiguration,
        bounds: CGRect,
        appName: String?,
        title: String?,
        captureAudio: Bool,
        displayFrame: CGRect? = nil,
        usesAppComposite: Bool = false
    ) throws {
        self.target = target
        self.filter = filter
        self.config = config
        self.lastBounds = bounds
        self.cachedAppName = appName
        self.cachedTitle = title
        self.captureAudio = captureAudio
        self.displayFrame = displayFrame
        self.usesAppComposite = usesAppComposite
        super.init()
        self.stream = SCStream(filter: filter, configuration: config, delegate: self)
        try self.stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        if captureAudio {
            try? self.stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: streamQueue)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let pending: CheckedContinuation<Void, Error>? = lock.withLock {
            earlyStopError = error
            stopped = true
            let c = startCont
            startCont = nil
            return c
        }
        pending?.resume(throwing: error)
    }

    func updateConfigIfChanged(bounds: CGRect, newConfig: SCStreamConfiguration) async {
        let resized = abs(bounds.width - lastBounds.width) > 1.5 || abs(bounds.height - lastBounds.height) > 1.5
        let moved = usesAppComposite && (abs(bounds.minX - lastBounds.minX) > 1.5 || abs(bounds.minY - lastBounds.minY) > 1.5)
        lastBounds = bounds
        if resized || moved {
            self.config = newConfig
            let s = self.stream!
            let cfg = newConfig
            _ = try? await runWithTimeout(seconds: 1.2, label: "SCStream.updateConfiguration") {
                try await s.updateConfiguration(cfg)
            }
        }
    }

    func start() async throws {
        // Race SCStream.startCapture against didStopWithError and a 2.0s safety timeout
        // so Apple's SCStream -3805 callback-drop bug can never hang the server.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let alreadyErr: Error? = lock.withLock {
                if let e = earlyStopError { return e }
                startCont = cont
                return nil
            }
            if let e = alreadyErr {
                cont.resume(throwing: e)
                return
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                let pending: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    let c = self.startCont
                    self.startCont = nil
                    return c
                }
                pending?.resume(throwing: NSError(
                    domain: "VisionCUA",
                    code: -3805,
                    userInfo: [NSLocalizedDescriptionKey: "SCStream.startCapture timed out"]
                ))
            }

            stream.startCapture { [weak self] err in
                guard let self = self else { return }
                let pending: CheckedContinuation<Void, Error>? = self.lock.withLock {
                    let c = self.startCont
                    self.startCont = nil
                    return c
                }
                if let err = err {
                    pending?.resume(throwing: err)
                } else {
                    pending?.resume()
                }
            }
        }
    }

    func stop() async {
        let alreadyStopped: Bool = lock.withLock {
            if stopped { return true }
            stopped = true
            activeRecorder = nil
            return false
        }
        if alreadyStopped { return }
        guard let s = self.stream else { return }
        try? s.removeStreamOutput(self, type: .screen)
        if captureAudio {
            try? s.removeStreamOutput(self, type: .audio)
        }
        _ = try? await runWithTimeout(seconds: 3.0, label: "SCStream.stopCapture") {
            try await s.stopCapture()
        }
        self.stream = nil
    }

    var isActive: Bool {
        lock.withLock { !stopped }
    }

    func touch() {
        lock.lock()
        lastUsedAt = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    func idleSeconds() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return CFAbsoluteTimeGetCurrent() - lastUsedAt
    }

    func attachRecorder(_ recorder: MicroVideoRecorder?, startWall: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        lock.lock()
        activeRecorder = recorder
        recorderStartWall = startWall
        let seedImg = latestImage
        lock.unlock()
        if let rec = recorder, let img = seedImg {
            rec.appendCGImage(img, ptsSeconds: 0.0)
        }
    }

    func snapshot() -> (image: CGImage?, fp: FrameFingerprint?, seq: UInt64, ts: CFAbsoluteTime) {
        lock.lock()
        defer { lock.unlock() }
        lastUsedAt = CFAbsoluteTimeGetCurrent()
        return (latestImage, latestFingerprint, latestFrameSeq, latestTimestamp)
    }

    func seedExternalImage(_ img: CGImage) {
        let fp = FrameFingerprint.from(image: img)
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        latestImage = img
        latestFingerprint = fp
        latestFrameSeq &+= 1
        latestTimestamp = now
        let rec = activeRecorder
        let startWall = recorderStartWall
        lock.unlock()
        if let rec = rec {
            rec.appendCGImage(img, ptsSeconds: max(0.0, now - startWall))
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            lock.lock()
            let rec = activeRecorder
            lock.unlock()
            rec?.appendAudioSample(sampleBuffer)
            return
        }

        guard type == .screen, sampleBuffer.isValid else { return }

        // Only process complete frames (skip idle/blank status frames)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first,
           let rawStatus = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: rawStatus),
           status != .complete {
            return
        }

        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImg = CIImage(cvPixelBuffer: pb)
        guard let cgImg = ciContext.createCGImage(ciImg, from: ciImg.extent) else { return }
        let fp = FrameFingerprint.from(image: cgImg)
        let now = CFAbsoluteTimeGetCurrent()

        lock.lock()
        latestImage = cgImg
        latestFingerprint = fp
        latestFrameSeq &+= 1
        latestTimestamp = now
        let rec = activeRecorder
        let startWall = recorderStartWall
        lock.unlock()

        if let rec = rec {
            rec.appendCGImage(cgImg, ptsSeconds: max(0.0, now - startWall))
        }
    }
}

// MARK: - Lightweight Cached Capture Target (Zero Persistent SCStream -> 34ms shots & 0% idle CPU!)

private final class CachedTargetSession: @unchecked Sendable {
    let target: CaptureTarget
    let filter: SCContentFilter
    var config: SCStreamConfiguration
    let displayFrame: CGRect?
    let usesAppComposite: Bool
    var lastBounds: CGRect
    var cachedAppName: String?
    var cachedTitle: String?

    private let lock = NSLock()
    private var latestImage: CGImage?
    private var latestFingerprint: FrameFingerprint?
    private var latestTimestamp: CFAbsoluteTime = 0
    private var lastUsedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    init(
        target: CaptureTarget,
        filter: SCContentFilter,
        config: SCStreamConfiguration,
        bounds: CGRect,
        appName: String?,
        title: String?,
        displayFrame: CGRect?,
        usesAppComposite: Bool
    ) {
        self.target = target
        self.filter = filter
        self.config = config
        self.lastBounds = bounds
        self.cachedAppName = appName
        self.cachedTitle = title
        self.displayFrame = displayFrame
        self.usesAppComposite = usesAppComposite
    }

    func touch() {
        lock.withLock { lastUsedAt = CFAbsoluteTimeGetCurrent() }
    }

    func idleSeconds() -> Double {
        lock.withLock { CFAbsoluteTimeGetCurrent() - lastUsedAt }
    }

    func snapshot() -> (image: CGImage?, fp: FrameFingerprint?, ts: CFAbsoluteTime) {
        lock.withLock {
            lastUsedAt = CFAbsoluteTimeGetCurrent()
            return (latestImage, latestFingerprint, latestTimestamp)
        }
    }

    func store(image: CGImage, fp: FrameFingerprint) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock {
            latestImage = image
            latestFingerprint = fp
            latestTimestamp = now
            lastUsedAt = now
        }
    }
}

/// Active recording handle (either pure 15 FPS SCScreenshotManager frame pump or short-lived audio SCStream).
final class ActiveRecordingHandle: @unchecked Sendable {
    let recorder: MicroVideoRecorder
    let startWall: CFAbsoluteTime
    fileprivate var audioStream: HotStreamSession?
    private var pumpTask: Task<Void, Never>?
    private let lock = NSLock()
    private var stopped = false

    init(recorder: MicroVideoRecorder, startWall: CFAbsoluteTime) {
        self.recorder = recorder
        self.startWall = startWall
    }

    func setPumpTask(_ task: Task<Void, Never>) {
        lock.withLock { pumpTask = task }
    }

    func cancelPump() {
        let t: Task<Void, Never>? = lock.withLock {
            stopped = true
            let task = pumpTask
            pumpTask = nil
            return task
        }
        t?.cancel()
    }

    var isStopped: Bool {
        lock.withLock { stopped }
    }
}

// MARK: - Capture Engine

struct RenderedFrame {
    let viewport: ViewportState
    let base64: String
    let mimeType: String
    let filePath: String
    let captureMs: Int
}

final class CaptureEngine {
    static let shared = CaptureEngine()

    let cacheDir: URL
    private let lock = NSLock()
    private var targetSessions: [String: CachedTargetSession] = [:]
    private var activeRecordings: [ObjectIdentifier: ActiveRecordingHandle] = [:]
    private var viewports: [String: ViewportState] = [:]
    private var viewportOrder: [String] = []
    private var frameCounter: Int = 0
    private var clipCounter: Int = 0
    private let sessionPrefix: String = "p\(ProcessInfo.processInfo.processIdentifier)_"

    private init() {
        // Use OS-managed per-user private temp directory (macOS /var/folders/.../T/vision-cua)
        // with strict owner-only 0700 permissions instead of world-readable /tmp.
        let baseTmp = FileManager.default.temporaryDirectory
        self.cacheDir = baseTmp.appendingPathComponent("vision-cua", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: cacheDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)

        // Evict stale cached SCContentFilters after 60s of inactivity (0% CPU, keeps memory tiny)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in
            self?.reapIdleTargets()
        }
        timer.resume()
        self.reaperTimer = timer
    }

    /// Removes all temporary frames and clips created by this MCP process on clean shutdown.
    func cleanupSessionFiles() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for f in files where f.lastPathComponent.hasPrefix(sessionPrefix) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    private var reaperTimer: DispatchSourceTimer?

    private func reapIdleTargets() {
        let now = CFAbsoluteTimeGetCurrent()
        let orphanedRecs: [ActiveRecordingHandle] = lock.withLock {
            let staleKeys = targetSessions.filter { $0.value.idleSeconds() > 60.0 }.map { $0.key }
            for k in staleKeys {
                targetSessions.removeValue(forKey: k)
            }
            // Also reap any orphaned recordings older than 90s so an abandoned SCStream never pins replayd!
            let staleRecs = activeRecordings.filter { (now - $0.value.startWall) > 90.0 }
            for (k, _) in staleRecs {
                activeRecordings.removeValue(forKey: k)
            }
            return Array(staleRecs.values)
        }
        if !orphanedRecs.isEmpty {
            Task.detached(priority: .utility) {
                for r in orphanedRecs {
                    r.cancelPump()
                    if let s = r.audioStream {
                        s.attachRecorder(nil)
                        await s.stop()
                        r.audioStream = nil
                    }
                    _ = await r.recorder.finish()
                }
            }
        }
    }

    /// Immediately releases all cached capture targets and any active recording stream (called on `done: true`).
    func stopAllStreams() async {
        let recs: [ActiveRecordingHandle] = lock.withLock {
            targetSessions.removeAll()
            let list = Array(activeRecordings.values)
            activeRecordings.removeAll()
            return list
        }
        for r in recs {
            r.cancelPump()
            if let s = r.audioStream {
                s.attachRecorder(nil)
                await s.stop()
            }
        }
    }

    private func evictTarget(forKey key: String) {
        lock.withLock {
            _ = targetSessions.removeValue(forKey: key)
        }
    }

    private func safeCaptureImage(filter: SCContentFilter, config: SCStreamConfiguration, timeout: Double = 2.8) async throws -> CGImage {
        return try await runWithTimeout(seconds: timeout, label: "SCScreenshotManager.captureImage") {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
    }

    func viewport(for frameID: String) -> ViewportState? {
        lock.lock()
        defer { lock.unlock() }
        return viewports[frameID]
    }

    private func nextFrameID() -> String {
        lock.lock()
        defer { lock.unlock() }
        frameCounter += 1
        return "\(sessionPrefix)f\(frameCounter)"
    }

    private func nextClipID() -> String {
        lock.lock()
        defer { lock.unlock() }
        clipCounter += 1
        return "\(sessionPrefix)clip_\(clipCounter)"
    }

    private func saveViewport(_ vp: ViewportState) {
        lock.lock()
        defer { lock.unlock() }
        viewports[vp.frameID] = vp
        viewportOrder.append(vp.frameID)
        while viewportOrder.count > 40 {
            let old = viewportOrder.removeFirst()
            viewports.removeValue(forKey: old)
        }
    }

    /// Resolves SCContentFilter + logical bounds for a display or specific background window.
    /// When `includePanels == true` on an on-screen `layer == 0` window that fits on one display, uses an app-scoped
    /// GPU composite filter (`SCContentFilter(display:including:[scApp],exceptingWindows:[])` + `sourceRect`) so
    /// floating NSPanels, Fairlight plugin UIs, popovers, and context menus appear cleanly WITHOUT overlapping apps!
    private func resolveFilter(target: CaptureTarget) async throws -> (
        filter: SCContentFilter,
        bounds: CGRect,
        appName: String?,
        title: String?,
        displayFrame: CGRect?,
        usesAppComposite: Bool
    ) {
        let content = try await runWithTimeout(seconds: 2.8, label: "SCShareableContent") {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }

        switch target {
        case .display(let displayID):
            let display = content.displays.first { $0.displayID == displayID } ?? content.displays.first
            guard let scDisplay = display else {
                throw NSError(domain: "VisionCUA", code: 404, userInfo: [NSLocalizedDescriptionKey: "No captureable display found"])
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let ownOverlayWins = content.windows.filter { $0.owningApplication?.processID == myPID }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: ownOverlayWins)
            return (filter, scDisplay.frame, "Screen", nil, scDisplay.frame, false)

        case .window(let wid, let pid, let includePanels):
            guard let scWin = content.windows.first(where: { $0.windowID == wid }) else {
                throw NSError(domain: "VisionCUA", code: 404, userInfo: [NSLocalizedDescriptionKey: "Window \(wid) not found in ScreenCaptureKit"])
            }
            let winFrame = scWin.frame
            if includePanels,
               scWin.isOnScreen,
               scWin.windowLayer >= 0 && scWin.windowLayer <= 10,
               let scApp = content.applications.first(where: { $0.processID == pid }) {
                var bestDisp: SCDisplay? = nil
                var bestArea: CGFloat = 0
                for d in content.displays {
                    let inter = d.frame.intersection(winFrame)
                    if !inter.isNull && !inter.isEmpty {
                        let area = inter.width * inter.height
                        if area > bestArea {
                            bestArea = area
                            bestDisp = d
                        }
                    }
                }
                let winArea = max(winFrame.width * winFrame.height, 1.0)
                if let disp = bestDisp, (bestArea / winArea) >= 0.96 {
                    let filter = SCContentFilter(display: disp, including: [scApp], exceptingWindows: [])
                    return (filter, winFrame, scWin.owningApplication?.applicationName, scWin.title, disp.frame, true)
                }
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            return (filter, winFrame, scWin.owningApplication?.applicationName, scWin.title, nil, false)
        }
    }

    private func backingScale(for bounds: CGRect) -> CGFloat {
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        var count: UInt32 = 0
        let centerRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        if CGGetDisplaysWithRect(centerRect, 1, &displayID, &count) == .success && count > 0 {
            if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
                let s = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
                if s >= 1.0 && s <= 3.0 {
                    return s
                }
            }
        }
        return NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func makeStreamConfig(
        bounds: CGRect,
        isDisplay: Bool,
        displayFrame: CGRect? = nil,
        usesAppComposite: Bool = false,
        captureAudio: Bool
    ) -> SCStreamConfiguration {
        let scale = backingScale(for: bounds)
        let rawW = max(64.0, bounds.width * scale)
        let rawH = max(64.0, bounds.height * scale)
        // Cap native capture long edge at 3456 to avoid excessive memory on 5K/6K displays
        let capScale = min(1.0, 3456.0 / max(rawW, rawH))

        let cfg = SCStreamConfiguration()
        cfg.width = max(64, Int((rawW * capScale).rounded()))
        cfg.height = max(64, Int((rawH * capScale).rounded()))
        cfg.scalesToFit = true
        cfg.showsCursor = isDisplay
        if usesAppComposite, let df = displayFrame {
            // Crop display-scoped app composite precisely to the target window's display-relative rect
            let sx = max(0.0, bounds.minX - df.minX)
            let sy = max(0.0, bounds.minY - df.minY)
            let sw = max(1.0, min(bounds.width, df.width - sx))
            let sh = max(1.0, min(bounds.height, df.height - sy))
            cfg.sourceRect = CGRect(x: sx, y: sy, width: sw, height: sh)
        } else if !isDisplay {
            // Strip macOS drop-shadow padding so 0..1000 maps pixel-exact to window bounds
            cfg.ignoreShadowsSingleWindow = true
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        cfg.queueDepth = 3
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.capturesAudio = captureAudio
        if captureAudio {
            cfg.sampleRate = 48000
            cfg.channelCount = 2
        }
        return cfg
    }

    private static let traceEnabled = ProcessInfo.processInfo.environment["VISION_CUA_TRACE"] == "1"
    private func trace(_ msg: String) {
        if Self.traceEnabled { fputs("[CaptureEngine] \(msg)\n", stderr); fflush(stderr) }
    }

    /// Gets or resolves a cached `SCContentFilter` + `SCStreamConfiguration` without spawning any persistent `SCStream`.
    /// Cache hits skip `SCShareableContent` completely (~0.3ms Quartz bounds check + ~34ms `SCScreenshotManager` readback, 0% idle CPU!).
    private func ensureTargetSession(target: CaptureTarget) async throws -> (session: CachedTargetSession, bounds: CGRect, appName: String?, title: String?) {
        let key = target.cacheKey
        let isDisplay: Bool
        if case .display = target { isDisplay = true } else { isDisplay = false }
        trace("ensureTargetSession key=\(key)")

        let existing: CachedTargetSession? = lock.withLock { targetSessions[key] }
        if let existing = existing {
            existing.touch()
            var liveBounds = existing.lastBounds
            var liveApp = existing.cachedAppName
            var liveTitle = existing.cachedTitle
            var needsRecreate = false
            if case .window(let wid, _, _) = target {
                if let win = WindowManager.shared.findWindow(windowID: wid, app: nil) {
                    liveBounds = win.bounds
                    liveApp = win.appName
                    liveTitle = win.title
                    existing.cachedAppName = liveApp
                    existing.cachedTitle = liveTitle
                    if existing.usesAppComposite {
                        if !win.isOnScreen {
                            needsRecreate = true
                        } else if let df = existing.displayFrame {
                            let inter = df.intersection(liveBounds)
                            let winArea = max(liveBounds.width * liveBounds.height, 1.0)
                            if inter.isNull || (inter.width * inter.height) / winArea < 0.96 {
                                needsRecreate = true
                            }
                        }
                    }
                    if !needsRecreate {
                        let resized = abs(liveBounds.width - existing.lastBounds.width) > 1.5
                            || abs(liveBounds.height - existing.lastBounds.height) > 1.5
                        let moved = existing.usesAppComposite && (
                            abs(liveBounds.minX - existing.lastBounds.minX) > 1.5
                                || abs(liveBounds.minY - existing.lastBounds.minY) > 1.5
                        )
                        existing.lastBounds = liveBounds
                        if resized || moved {
                            existing.config = makeStreamConfig(
                                bounds: liveBounds,
                                isDisplay: false,
                                displayFrame: existing.displayFrame,
                                usesAppComposite: existing.usesAppComposite,
                                captureAudio: false
                            )
                        }
                    }
                } else {
                    needsRecreate = true
                }
            }
            if needsRecreate {
                trace("ensureTargetSession recreating due to window move/offscreen")
                evictTarget(forKey: key)
            } else {
                trace("ensureTargetSession cache hit!")
                return (existing, liveBounds, liveApp, liveTitle)
            }
        }

        trace("calling resolveFilter...")
        let resolved = try await resolveFilter(target: target)
        trace("resolveFilter done bounds=\(resolved.bounds) appComposite=\(resolved.usesAppComposite)")

        let cfg = makeStreamConfig(
            bounds: resolved.bounds,
            isDisplay: isDisplay,
            displayFrame: resolved.displayFrame,
            usesAppComposite: resolved.usesAppComposite,
            captureAudio: false
        )
        let session = CachedTargetSession(
            target: target,
            filter: resolved.filter,
            config: cfg,
            bounds: resolved.bounds,
            appName: resolved.appName,
            title: resolved.title,
            displayFrame: resolved.displayFrame,
            usesAppComposite: resolved.usesAppComposite
        )
        lock.withLock {
            targetSessions[key] = session
        }
        return (session, resolved.bounds, resolved.appName, resolved.title)
    }

    /// Grabs a fresh CGImage in ~34ms via pure `SCScreenshotManager.captureImage` (no persistent SCStream, 0% idle CPU, auto-retry on stale filter).
    func grabRawImage(target: CaptureTarget, forceFresh: Bool = false) async throws -> (image: CGImage, fp: FrameFingerprint, bounds: CGRect, appName: String?, title: String?) {
        let (session, bounds, appName, title) = try await ensureTargetSession(target: target)
        let snap = session.snapshot()

        if !forceFresh, let img = snap.image, let fp = snap.fp, (CFAbsoluteTimeGetCurrent() - snap.ts) < 0.25 {
            return (img, fp, bounds, appName, title)
        }

        do {
            let freshImg = try await safeCaptureImage(filter: session.filter, config: session.config, timeout: 2.8)
            let freshFP = FrameFingerprint.from(image: freshImg)
            session.store(image: freshImg, fp: freshFP)
            return (freshImg, freshFP, bounds, appName, title)
        } catch {
            trace("safeCaptureImage failed (\(error.localizedDescription)); evicting filter and retrying once")
            evictTarget(forKey: target.cacheKey)
            let (retrySession, retryBounds, retryApp, retryTitle) = try await ensureTargetSession(target: target)
            let retryImg = try await safeCaptureImage(filter: retrySession.filter, config: retrySession.config, timeout: 2.8)
            let retryFP = FrameFingerprint.from(image: retryImg)
            retrySession.store(image: retryImg, fp: retryFP)
            return (retryImg, retryFP, retryBounds, retryApp, retryTitle)
        }
    }

    /// Starts micro-video recording. Uses a pure 15 FPS `SCScreenshotManager` pump when `audio == false` (never triggers
    /// macOS `SCStream` -3805 bugs!), and spins up a short-lived `SCStream` ONLY when `audio == true` (with silent fallback).
    func startRecording(target: CaptureTarget, audio: Bool = false) async throws -> ActiveRecordingHandle {
        let (session, bounds, appName, title) = try await ensureTargetSession(target: target)
        let seedImg = try await safeCaptureImage(filter: session.filter, config: session.config, timeout: 2.8)
        session.store(image: seedImg, fp: FrameFingerprint.from(image: seedImg))

        let clipID = nextClipID()
        let url = cacheDir.appendingPathComponent("\(clipID).mp4")
        let rec = try MicroVideoRecorder(
            outputURL: url,
            sourceWidth: seedImg.width,
            sourceHeight: seedImg.height,
            captureAudio: audio
        )
        let startWall = CFAbsoluteTimeGetCurrent()
        rec.appendCGImage(seedImg, ptsSeconds: 0.0)
        let handle = ActiveRecordingHandle(recorder: rec, startWall: startWall)

        var startedAudioStream = false
        if audio {
            let isDisplay: Bool
            if case .display = target { isDisplay = true } else { isDisplay = false }
            let audCfg = makeStreamConfig(
                bounds: bounds,
                isDisplay: isDisplay,
                displayFrame: session.displayFrame,
                usesAppComposite: session.usesAppComposite,
                captureAudio: true
            )
            if let hot = try? HotStreamSession(
                target: target,
                filter: session.filter,
                config: audCfg,
                bounds: bounds,
                appName: appName,
                title: title,
                captureAudio: true,
                displayFrame: session.displayFrame,
                usesAppComposite: session.usesAppComposite
            ) {
                do {
                    try await hot.start()
                    hot.attachRecorder(rec, startWall: startWall)
                    handle.audioStream = hot
                    startedAudioStream = true
                } catch {
                    await hot.stop()
                    trace("Audio SCStream failed (\(error.localizedDescription)); falling back to video-only screenshot pump")
                }
            }
        }

        if !startedAudioStream {
            let filter = session.filter
            let cfg = session.config
            let pump = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self = self else { return }
                while !Task.isCancelled && !handle.isStopped {
                    try? await Task.sleep(nanoseconds: 55_000_000)
                    if Task.isCancelled || handle.isStopped { break }
                    if let img = try? await self.safeCaptureImage(filter: filter, config: cfg, timeout: 1.0) {
                        rec.appendCGImage(img, ptsSeconds: max(0.02, CFAbsoluteTimeGetCurrent() - startWall))
                    }
                }
            }
            handle.setPumpTask(pump)
        }

        lock.withLock {
            activeRecordings[ObjectIdentifier(handle)] = handle
        }
        return handle
    }

    func stopRecording(handle: ActiveRecordingHandle, target: CaptureTarget) async -> (url: URL, frameCount: Int)? {
        lock.withLock {
            _ = activeRecordings.removeValue(forKey: ObjectIdentifier(handle))
        }
        handle.cancelPump()
        if let hot = handle.audioStream {
            hot.attachRecorder(nil)
            await hot.stop()
            handle.audioStream = nil
        }

        // Write a closing frame so short/static clips always capture the final UI state
        if let session: CachedTargetSession = lock.withLock({ targetSessions[target.cacheKey] }) {
            if let fresh = try? await safeCaptureImage(filter: session.filter, config: session.config, timeout: 1.2) {
                handle.recorder.appendCGImage(fresh, ptsSeconds: max(0.05, CFAbsoluteTimeGetCurrent() - handle.startWall))
            }
        }
        return await handle.recorder.finish()
    }

    /// Smart visual settle: polls pure ~34ms `SCScreenshotManager` frames until UI reacts and stabilizes (or times out).
    func waitForSettle(
        target: CaptureTarget,
        beforeFP: FrameFingerprint,
        timeoutMs: Int = 1200,
        stableMs: Int = 105,
        abortCheck: () -> Bool
    ) async throws -> (image: CGImage, metrics: DiffMetrics, bounds: CGRect, appName: String?, title: String?) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let timeoutSec = max(0.12, Double(timeoutMs) / 1000.0)
        let reactDeadline = t0 + min(0.42, timeoutSec)
        let hardDeadline = t0 + timeoutSec
        let stableSec = Double(max(50, stableMs)) / 1000.0

        let (session, bounds, appName, title) = try await ensureTargetSession(target: target)

        var prevFP = beforeFP
        var bestImg: CGImage? = nil
        var bestDiff = (pct: 0.0, bboxNorm: [Int]?.none)
        var sawChange = false
        var stableSince: CFAbsoluteTime? = nil

        while CFAbsoluteTimeGetCurrent() < hardDeadline {
            if abortCheck() { break }

            if let img = try? await safeCaptureImage(filter: session.filter, config: session.config, timeout: 1.5) {
                let fp = FrameFingerprint.from(image: img)
                session.store(image: img, fp: fp)
                bestImg = img

                let now = CFAbsoluteTimeGetCurrent()
                let fromBefore = beforeFP.diff(against: fp)
                let fromPrev = prevFP.diff(against: fp)
                prevFP = fp

                if fromBefore.pct > 0.005 {
                    sawChange = true
                    bestDiff = fromBefore
                    if fromPrev.pct < 0.25 {
                        if stableSince == nil { stableSince = now }
                    } else {
                        stableSince = nil
                    }
                } else if sawChange {
                    if fromPrev.pct < 0.25 {
                        if stableSince == nil { stableSince = now }
                    } else {
                        stableSince = nil
                    }
                }

                if sawChange, let s = stableSince, (now - s) >= stableSec {
                    break
                }
                if !sawChange && now >= reactDeadline {
                    break
                }
            } else {
                if CFAbsoluteTimeGetCurrent() >= reactDeadline { break }
            }

            try? await Task.sleep(nanoseconds: 35_000_000)
        }

        let finalImg: CGImage
        if let img = bestImg {
            finalImg = img
        } else {
            finalImg = try await safeCaptureImage(filter: session.filter, config: session.config, timeout: 2.8)
            session.store(image: finalImg, fp: FrameFingerprint.from(image: finalImg))
        }

        let finalFP = FrameFingerprint.from(image: finalImg)
        let finalDiff = beforeFP.diff(against: finalFP)
        // 0.005% = one fingerprint cell (160x100 grid): catches single-digit edits in numeric fields too.
        let isChanged = sawChange || finalDiff.pct > 0.005
        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())

        let metrics = DiffMetrics(
            changed: isChanged,
            changedPct: (finalDiff.pct * 100.0).rounded() / 100.0,
            changedBBox: finalDiff.bboxNorm ?? bestDiff.bboxNorm,
            settled: (stableSince != nil) || !isChanged,
            elapsedMs: elapsedMs
        )
        return (finalImg, metrics, bounds, appName, title)
    }

    /// Crops (1:1 Retina for zoom), resizes, draws optional grid / click markers, encodes JPEG/PNG, and saves ViewportState.
    func renderFrame(
        rawImage: CGImage,
        target: CaptureTarget,
        bounds: CGRect,
        appName: String?,
        title: String?,
        zoomNorm: [Double]? = nil,
        maxDim: Int = 1440,
        drawGrid: Bool = false,
        drawRuler: Bool = false,
        markers: [(xNorm: Double, yNorm: Double, label: String)] = [],
        usePNG: Bool = false,
        captureMs: Int = 0,
        persist: Bool = true
    ) throws -> RenderedFrame {
        var cropRectNorm = CGRect(x: 0, y: 0, width: 1, height: 1)
        var workingImg = rawImage

        if let z = zoomNorm, z.count == 4 {
            let x1 = min(max(z[0] / 1000.0, 0.0), 0.99)
            let y1 = min(max(z[1] / 1000.0, 0.0), 0.99)
            let x2 = min(max(z[2] / 1000.0, x1 + 0.01), 1.0)
            let y2 = min(max(z[3] / 1000.0, y1 + 0.01), 1.0)
            cropRectNorm = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)

            let pxRect = CGRect(
                x: (x1 * Double(rawImage.width)).rounded(.down),
                y: (y1 * Double(rawImage.height)).rounded(.down),
                width: max(8, ((x2 - x1) * Double(rawImage.width)).rounded()),
                height: max(8, ((y2 - y1) * Double(rawImage.height)).rounded())
            )
            if let cropped = rawImage.cropping(to: pxRect) {
                workingImg = cropped
            }
        }

        // Preserve 1:1 Retina pixels for zooms up to 1600px, downscale full frames to maxDim
        let cap = (zoomNorm != nil) ? max(maxDim, 1600) : maxDim
        let srcW = Double(workingImg.width)
        let srcH = Double(workingImg.height)
        let scale = min(1.0, Double(cap) / max(srcW, srcH, 1.0))
        let outW = max(16, Int((srcW * scale).rounded()))
        let outH = max(16, Int((srcH * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            throw NSError(domain: "VisionCUA", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
        }

        ctx.interpolationQuality = .high
        ctx.draw(workingImg, in: CGRect(x: 0, y: 0, width: outW, height: outH))

        if drawGrid {
            drawCoordinateGrid(in: ctx, width: outW, height: outH)
        } else if drawRuler {
            drawEdgeRuler(in: ctx, width: outW, height: outH)
        }
        if !markers.isEmpty {
            drawClickMarkers(in: ctx, width: outW, height: outH, markers: markers)
        }

        guard let finalImg = ctx.makeImage() else {
            throw NSError(domain: "VisionCUA", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to make CGImage"])
        }

        let fid = nextFrameID()
        if !persist {
            // OCR-only / probe captures: register coordinate space without writing any JPEG/PNG to disk.
            let vp = ViewportState(
                frameID: fid,
                target: target,
                targetBounds: bounds,
                cropNorm: cropRectNorm,
                imageWidth: outW,
                imageHeight: outH,
                appName: appName,
                windowTitle: title,
                createdAt: CFAbsoluteTimeGetCurrent()
            )
            saveViewport(vp)
            return RenderedFrame(
                viewport: vp,
                base64: "",
                mimeType: "",
                filePath: "",
                captureMs: captureMs
            )
        }

        let wantPNG = usePNG || (zoomNorm != nil)
        let utType: UTType = wantPNG ? .png : .jpeg
        let mimeType = wantPNG ? "image/png" : "image/jpeg"
        let ext = wantPNG ? "png" : "jpg"

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, utType.identifier as CFString, 1, nil) else {
            throw NSError(domain: "VisionCUA", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImageDestination"])
        }
        let props: CFDictionary = wantPNG
            ? [:] as CFDictionary
            : [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary
        CGImageDestinationAddImage(dest, finalImg, props)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "VisionCUA", code: 500, userInfo: [NSLocalizedDescriptionKey: "Failed to encode image"])
        }

        let fileURL = cacheDir.appendingPathComponent("\(fid).\(ext)")
        try? (data as Data).write(to: fileURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        pruneCacheFiles()

        let vp = ViewportState(
            frameID: fid,
            target: target,
            targetBounds: bounds,
            cropNorm: cropRectNorm,
            imageWidth: outW,
            imageHeight: outH,
            appName: appName,
            windowTitle: title,
            createdAt: CFAbsoluteTimeGetCurrent()
        )
        saveViewport(vp)

        return RenderedFrame(
            viewport: vp,
            base64: (data as Data).base64EncodedString(),
            mimeType: mimeType,
            filePath: fileURL.path,
            captureMs: captureMs
        )
    }

    private func drawCoordinateGrid(in ctx: CGContext, width: Int, height: Int) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        ctx.saveGState()
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.setStrokeColor(CGColor(red: 0.0, green: 0.85, blue: 1.0, alpha: 0.45))

        for step in stride(from: 100, through: 900, by: 100) {
            let frac = CGFloat(step) / 1000.0
            let x = frac * w
            let y = (1.0 - frac) * h // CGContext Y=0 is bottom

            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: h))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: w, y: y))
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Draw crisp numeric labels using NSGraphicsContext
        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor.white,
            .backgroundColor: NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 0.65)
        ]
        for step in stride(from: 100, through: 900, by: 100) {
            let label = NSAttributedString(string: "\(step)", attributes: attrs)
            let frac = CGFloat(step) / 1000.0
            label.draw(at: CGPoint(x: frac * w + 2, y: h - 16))
            label.draw(at: CGPoint(x: 3, y: (1.0 - frac) * h - 7))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Minimal edge-only 0..1000 coordinate ruler along top and left margins (never covers center UI).
    private func drawEdgeRuler(in ctx: CGContext, width: Int, height: Int) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        ctx.saveGState()
        for step in stride(from: 50, through: 950, by: 50) {
            let isMajor = (step % 100 == 0)
            let tickLen: CGFloat = isMajor ? 10.0 : 5.0
            let frac = CGFloat(step) / 1000.0
            let x = frac * w
            let y = (1.0 - frac) * h

            // Dark halo tick
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.72))
            ctx.setLineWidth(isMajor ? 2.6 : 1.8)
            ctx.move(to: CGPoint(x: x, y: h))
            ctx.addLine(to: CGPoint(x: x, y: h - tickLen))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: tickLen, y: y))
            ctx.strokePath()

            // Bright cyan tick
            ctx.setStrokeColor(CGColor(red: 0.25, green: 0.85, blue: 1.0, alpha: isMajor ? 0.92 : 0.65))
            ctx.setLineWidth(isMajor ? 1.2 : 0.9)
            ctx.move(to: CGPoint(x: x, y: h))
            ctx.addLine(to: CGPoint(x: x, y: h - tickLen))
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: tickLen, y: y))
            ctx.strokePath()
        }
        ctx.restoreGState()

        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.current = nsCtx
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: .bold),
            .foregroundColor: NSColor(calibratedRed: 0.85, green: 0.96, blue: 1.0, alpha: 0.95),
            .backgroundColor: NSColor(calibratedRed: 0.04, green: 0.06, blue: 0.10, alpha: 0.72)
        ]
        for step in stride(from: 100, through: 900, by: 100) {
            let label = NSAttributedString(string: "\(step)", attributes: attrs)
            let frac = CGFloat(step) / 1000.0
            label.draw(at: CGPoint(x: frac * w + 2, y: h - 13))
            label.draw(at: CGPoint(x: 3, y: (1.0 - frac) * h - 6))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawClickMarkers(in ctx: CGContext, width: Int, height: Int, markers: [(xNorm: Double, yNorm: Double, label: String)]) {
        let w = CGFloat(width)
        let h = CGFloat(height)
        ctx.saveGState()
        for m in markers {
            let x = CGFloat(min(max(m.xNorm / 1000.0, 0), 1)) * w
            let y = CGFloat(1.0 - min(max(m.yNorm / 1000.0, 0), 1)) * h

            // Dark halo
            ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.85))
            ctx.setLineWidth(4.5)
            ctx.strokeEllipse(in: CGRect(x: x - 11, y: y - 11, width: 22, height: 22))

            // Bright magenta ring + crosshair
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.15, blue: 0.55, alpha: 0.95))
            ctx.setLineWidth(2.2)
            ctx.strokeEllipse(in: CGRect(x: x - 11, y: y - 11, width: 22, height: 22))

            ctx.move(to: CGPoint(x: x - 16, y: y))
            ctx.addLine(to: CGPoint(x: x + 16, y: y))
            ctx.move(to: CGPoint(x: x, y: y - 16))
            ctx.addLine(to: CGPoint(x: x, y: y + 16))
            ctx.strokePath()

            // Center dot
            ctx.setFillColor(CGColor(red: 1.0, green: 0.15, blue: 0.55, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5))
        }
        ctx.restoreGState()
    }

    private func pruneCacheFiles() {
        DispatchQueue.global(qos: .background).async { [cacheDir] in
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: cacheDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ), files.count > 75 else { return }

            let sorted = files.sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
            for f in sorted.prefix(files.count - 55) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}
