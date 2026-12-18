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
        guard changed >= 3, maxX >= minX, maxY >= minY else {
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

// MARK: - Hot Stream Holder (per active capture target)

private final class HotStreamSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let target: CaptureTarget
    let filter: SCContentFilter
    var config: SCStreamConfiguration
    var stream: SCStream!
    let captureAudio: Bool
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

    init(target: CaptureTarget, filter: SCContentFilter, config: SCStreamConfiguration, bounds: CGRect, appName: String?, title: String?, captureAudio: Bool) throws {
        self.target = target
        self.filter = filter
        self.config = config
        self.lastBounds = bounds
        self.cachedAppName = appName
        self.cachedTitle = title
        self.captureAudio = captureAudio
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

    func updateConfigIfResized(bounds: CGRect, newConfig: SCStreamConfiguration) async {
        let resized = abs(bounds.width - lastBounds.width) > 1.5 || abs(bounds.height - lastBounds.height) > 1.5
        lastBounds = bounds
        if resized {
            self.config = newConfig
            try? await stream.updateConfiguration(newConfig)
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
        try? await stream.stopCapture()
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
    private var hotSessions: [String: HotStreamSession] = [:]
    private var viewports: [String: ViewportState] = [:]
    private var viewportOrder: [String] = []
    private var frameCounter: Int = 0
    private var clipCounter: Int = 0
    private let sessionPrefix: String = "p\(ProcessInfo.processInfo.processIdentifier)_"

    private init() {
        self.cacheDir = URL(fileURLWithPath: "/tmp/vision-cua", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // Periodic cleanup of idle SCStreams so GPU stays at 0% when unused
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            Task { await self?.reapIdleStreams() }
        }
        timer.resume()
        self.reaperTimer = timer
    }

    private var reaperTimer: DispatchSourceTimer?

    private func reapIdleStreams() async {
        let stale: [String: HotStreamSession] = lock.withLock {
            let found = hotSessions.filter { $0.value.idleSeconds() > 45.0 }
            for (k, _) in found {
                hotSessions.removeValue(forKey: k)
            }
            return found
        }

        for (_, session) in stale {
            await session.stop()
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
    private func resolveFilter(target: CaptureTarget) async throws -> (filter: SCContentFilter, bounds: CGRect, appName: String?, title: String?) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)

        switch target {
        case .display(let displayID):
            let display = content.displays.first { $0.displayID == displayID } ?? content.displays.first
            guard let scDisplay = display else {
                throw NSError(domain: "VisionCUA", code: 404, userInfo: [NSLocalizedDescriptionKey: "No captureable display found"])
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let ownOverlayWins = content.windows.filter { $0.owningApplication?.processID == myPID }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: ownOverlayWins)
            return (filter, scDisplay.frame, "Screen", nil)

        case .window(let wid, _):
            guard let scWin = content.windows.first(where: { $0.windowID == wid }) else {
                throw NSError(domain: "VisionCUA", code: 404, userInfo: [NSLocalizedDescriptionKey: "Window \(wid) not found in ScreenCaptureKit"])
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            return (filter, scWin.frame, scWin.owningApplication?.applicationName, scWin.title)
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

    private func makeStreamConfig(bounds: CGRect, isDisplay: Bool, captureAudio: Bool) -> SCStreamConfiguration {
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
        if !isDisplay {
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

    /// Gets or creates a hot SCStream for the target (fast-path skips SCShareableContent on cache hit!).
    private func ensureHotStream(target: CaptureTarget, captureAudio: Bool = false) async throws -> (session: HotStreamSession, bounds: CGRect, appName: String?, title: String?) {
        let key = target.cacheKey + (captureAudio ? "_aud" : "")
        let isDisplay: Bool
        if case .display = target { isDisplay = true } else { isDisplay = false }
        trace("ensureHotStream key=\(key)")

        let existing: HotStreamSession? = lock.withLock { hotSessions[key] }
        if let existing = existing {
            existing.touch()
            // Refresh live bounds in ~0.3ms via Quartz instead of 65ms SCShareableContent
            var liveBounds = existing.lastBounds
            var liveApp = existing.cachedAppName
            var liveTitle = existing.cachedTitle
            if case .window(let wid, _) = target, let win = WindowManager.shared.findWindow(windowID: wid, app: nil) {
                liveBounds = win.bounds
                liveApp = win.appName
                liveTitle = win.title
                existing.cachedAppName = liveApp
                existing.cachedTitle = liveTitle
                let newCfg = makeStreamConfig(bounds: liveBounds, isDisplay: false, captureAudio: captureAudio)
                await existing.updateConfigIfResized(bounds: liveBounds, newConfig: newCfg)
            }
            trace("ensureHotStream cache hit!")
            return (existing, liveBounds, liveApp, liveTitle)
        }

        trace("calling resolveFilter...")
        let resolved = try await resolveFilter(target: target)
        trace("resolveFilter done bounds=\(resolved.bounds)")

        // Stop any conflicting non-audio/audio stream for the same target
        let altKey = target.cacheKey + (captureAudio ? "" : "_aud")
        let alt: HotStreamSession? = lock.withLock { hotSessions.removeValue(forKey: altKey) }
        if let alt = alt {
            await alt.stop()
        }

        let cfg = makeStreamConfig(bounds: resolved.bounds, isDisplay: isDisplay, captureAudio: captureAudio)
        trace("cfg=\(cfg.width)x\(cfg.height) ignoreShadows=\(cfg.ignoreShadowsSingleWindow)")
        let session = try HotStreamSession(
            target: target,
            filter: resolved.filter,
            config: cfg,
            bounds: resolved.bounds,
            appName: resolved.appName,
            title: resolved.title,
            captureAudio: captureAudio
        )
        trace("starting SCStream...")
        do {
            try await session.start()
            trace("SCStream started!")
            lock.withLock {
                hotSessions[key] = session
            }
        } catch {
            // Graceful fallback: keep session uncached so SCScreenshotManager still serves frames cleanly!
            trace("SCStream start failed (\(error.localizedDescription)); using SCScreenshotManager fallback")
        }

        return (session, resolved.bounds, resolved.appName, resolved.title)
    }

    /// Grabs a fresh CGImage from the hot stream (or fast SCScreenshotManager readback if static/cold).
    func grabRawImage(target: CaptureTarget, forceFresh: Bool = false) async throws -> (image: CGImage, fp: FrameFingerprint, bounds: CGRect, appName: String?, title: String?) {
        let (session, bounds, appName, title) = try await ensureHotStream(target: target, captureAudio: false)
        let snap = session.snapshot()

        if !forceFresh, let img = snap.image, let fp = snap.fp, (CFAbsoluteTimeGetCurrent() - snap.ts) < 0.25 {
            return (img, fp, bounds, appName, title)
        }

        // Wait briefly for SCStream's next frame if just started and active
        if snap.image == nil && session.isActive {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.18
            while CFAbsoluteTimeGetCurrent() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
                let s = session.snapshot()
                if let img = s.image, let fp = s.fp {
                    return (img, fp, bounds, appName, title)
                }
            }
        }

        // Force compositor readback via SCScreenshotManager (works even on completely static occluded windows!)
        let freshImg = try await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config)
        session.seedExternalImage(freshImg)
        let freshFP = FrameFingerprint.from(image: freshImg)
        return (freshImg, freshFP, bounds, appName, title)
    }

    /// Starts an optional background MicroVideoRecorder attached to the target's hot SCStream.
    func startRecording(target: CaptureTarget, audio: Bool = false) async throws -> (recorder: MicroVideoRecorder, sessionKey: String, startWall: CFAbsoluteTime) {
        let (session, bounds, _, _) = try await ensureHotStream(target: target, captureAudio: audio)
        // Seed at least one frame so width/height & first frame are guaranteed
        let snap = session.snapshot()
        let seedImg: CGImage
        if let existing = snap.image {
            seedImg = existing
        } else {
            seedImg = try await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config)
            session.seedExternalImage(seedImg)
        }

        let clipID = nextClipID()
        let url = cacheDir.appendingPathComponent("\(clipID).mp4")
        let rec = try MicroVideoRecorder(
            outputURL: url,
            sourceWidth: seedImg.width,
            sourceHeight: seedImg.height,
            captureAudio: audio
        )
        let startWall = CFAbsoluteTimeGetCurrent()
        session.attachRecorder(rec, startWall: startWall)
        let key = target.cacheKey + (audio ? "_aud" : "")
        _ = bounds
        return (rec, key, startWall)
    }

    func stopRecording(recorder: MicroVideoRecorder, target: CaptureTarget, audio: Bool = false, startWall: CFAbsoluteTime) async -> (url: URL, frameCount: Int)? {
        let key = target.cacheKey + (audio ? "_aud" : "")
        let session: HotStreamSession? = lock.withLock { hotSessions[key] }

        // Ensure a closing frame is written even if the window was static
        if let session = session {
            if let fresh = try? await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config) {
                recorder.appendCGImage(fresh, ptsSeconds: max(0.05, CFAbsoluteTimeGetCurrent() - startWall))
            }
            session.attachRecorder(nil)
        }
        return await recorder.finish()
    }

    /// Smart visual settle: watches live frames until UI reacts and stabilizes (or times out).
    func waitForSettle(
        target: CaptureTarget,
        beforeFP: FrameFingerprint,
        timeoutMs: Int = 1200,
        stableMs: Int = 105,
        abortCheck: () -> Bool
    ) async throws -> (image: CGImage, metrics: DiffMetrics, bounds: CGRect, appName: String?, title: String?) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let timeoutSec = max(0.12, Double(timeoutMs) / 1000.0)
        let reactDeadline = t0 + min(0.38, timeoutSec)
        let hardDeadline = t0 + timeoutSec
        let stableSec = Double(max(50, stableMs)) / 1000.0

        let (session, bounds, appName, title) = try await ensureHotStream(target: target, captureAudio: false)

        let initSnap = session.snapshot()
        var lastSeenSeq = initSnap.seq
        var prevFP = initSnap.fp ?? beforeFP
        var bestImg = initSnap.image
        var bestDiff = (pct: 0.0, bboxNorm: [Int]?.none)
        var sawChange = false
        var stableSince: CFAbsoluteTime? = nil
        var lastForcedCheck = t0

        // Check immediately whether frames arriving DURING the batch already changed the UI!
        if let initFP = initSnap.fp {
            let immediateDiff = beforeFP.diff(against: initFP)
            if immediateDiff.pct > 0.15 {
                sawChange = true
                bestDiff = immediateDiff
                stableSince = t0
            }
        }

        while CFAbsoluteTimeGetCurrent() < hardDeadline {
            if abortCheck() { break }
            try? await Task.sleep(nanoseconds: 22_000_000)

            let now = CFAbsoluteTimeGetCurrent()
            let snap = session.snapshot()
            var currentImg: CGImage? = nil
            var currentFP: FrameFingerprint? = nil

            if snap.seq != lastSeenSeq, let img = snap.image, let fp = snap.fp {
                lastSeenSeq = snap.seq
                currentImg = img
                currentFP = fp
            } else if !sawChange && (now - lastForcedCheck) >= 0.11 {
                // Safety compositor readback only while waiting for initial reaction
                lastForcedCheck = now
                if let img = try? await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config) {
                    session.seedExternalImage(img)
                    lastSeenSeq = session.snapshot().seq
                    currentImg = img
                    currentFP = FrameFingerprint.from(image: img)
                }
            }

            if let img = currentImg, let fp = currentFP {
                bestImg = img
                let fromBefore = beforeFP.diff(against: fp)
                let fromPrev = prevFP.diff(against: fp)
                prevFP = fp

                if fromBefore.pct > 0.15 {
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
            } else if sawChange {
                // No new stream frame means the window stopped repainting -> stable!
                if stableSince == nil { stableSince = now }
            }

            if sawChange, let s = stableSince, (now - s) >= stableSec {
                break
            }
            if !sawChange && now >= reactDeadline {
                // One final forced readback before declaring unchanged
                if let img = try? await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config) {
                    session.seedExternalImage(img)
                    let fp = FrameFingerprint.from(image: img)
                    let d = beforeFP.diff(against: fp)
                    bestImg = img
                    if d.pct > 0.15 {
                        sawChange = true
                        bestDiff = d
                        stableSince = CFAbsoluteTimeGetCurrent()
                        continue
                    }
                }
                break
            }
        }

        let finalImg: CGImage
        if let img = bestImg {
            finalImg = img
        } else {
            finalImg = try await SCScreenshotManager.captureImage(contentFilter: session.filter, configuration: session.config)
            session.seedExternalImage(finalImg)
        }

        let finalFP = FrameFingerprint.from(image: finalImg)
        let finalDiff = beforeFP.diff(against: finalFP)
        let isChanged = sawChange || finalDiff.pct > 0.12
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
        captureMs: Int = 0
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

        let fid = nextFrameID()
        let fileURL = cacheDir.appendingPathComponent("\(fid).\(ext)")
        try? (data as Data).write(to: fileURL)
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
