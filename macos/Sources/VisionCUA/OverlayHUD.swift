import Foundation
import AppKit
import CoreGraphics
import CoreImage
import QuartzCore

// MARK: - Click-Through Non-Activating Transparent Panel

private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.level = .normal // Hardware-sandwiched directly above ONLY targetWindowID via order(.above, relativeTo:)!
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        // Invisible to ScreenCaptureKit by default so agent vision & settle stay 100% pure;
        // set VISION_CUA_CAPTURE_HUD=1 when recording marketing/demo videos with the HUD visible.
        let captureHUD = ProcessInfo.processInfo.environment["VISION_CUA_CAPTURE_HUD"] == "1"
        self.sharingType = captureHUD ? .readOnly : .none
        self.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

// MARK: - Authentic Google 4-Color Volumetric Light Palette

private enum GoogleLight {
    static let blue   = NSColor(calibratedRed: 0.259, green: 0.522, blue: 0.957, alpha: 1.0).cgColor // #4285F4
    static let red    = NSColor(calibratedRed: 0.918, green: 0.263, blue: 0.208, alpha: 1.0).cgColor // #EA4335
    static let yellow = NSColor(calibratedRed: 0.984, green: 0.737, blue: 0.020, alpha: 1.0).cgColor // #FBBC05
    static let green  = NSColor(calibratedRed: 0.204, green: 0.659, blue: 0.325, alpha: 1.0).cgColor // #34A853

    static let ringColors: [CGColor] = [blue, red, yellow, green, blue]
    static let ringLocations: [NSNumber] = [0.0, 0.25, 0.50, 0.75, 1.0]

    static let recordingColors: [CGColor] = [red, yellow, red, blue, red]
    static let recordingLocations: [NSNumber] = [0.0, 0.25, 0.50, 0.75, 1.0]

    static func makeGaussianBlur(radius: Double) -> CIFilter? {
        guard let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        f.setDefaults()
        f.setValue(radius, forKey: kCIInputRadiusKey)
        return f
    }
}

// MARK: - Crisp Native CoreGraphics Text Layer (Razor-Sharp on Both 1x 1440p & 2x Retina)

private final class CrispTextLayer: CALayer {
    var attributedText: NSAttributedString = NSAttributedString() {
        didSet { setNeedsDisplay() }
    }
    var alignment: NSTextAlignment = .left {
        didSet { setNeedsDisplay() }
    }

    override init() {
        super.init()
        self.isOpaque = false
        self.contentsScale = NSScreen.main?.backingScaleFactor ?? 1.0
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? CrispTextLayer {
            self.attributedText = other.attributedText
            self.alignment = other.alignment
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(in ctx: CGContext) {
        guard attributedText.length > 0, bounds.width > 1, bounds.height > 1 else { return }
        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)

        // Flip to standard AppKit drawing context for NSAttributedString
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let sz = attributedText.size()
        let drawX: CGFloat
        switch alignment {
        case .center:
            drawX = floor((bounds.width - sz.width) / 2.0)
        case .right:
            drawX = floor(bounds.width - sz.width)
        default:
            drawX = 0.0
        }
        let drawY = floor((bounds.height - sz.height) / 2.0)
        attributedText.draw(at: NSPoint(x: drawX, y: drawY))

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }
}

// MARK: - Strictly Inner-Window Volumetric Google Edge-Light View

private final class InnerWindowGlowView: NSView {
    // Master container masked to exact window rounded rect (and punched out by any occluding windows!)
    private let contentRoot = CALayer()
    private let occlusionMask = CAShapeLayer()

    // Stage 1: Wide inward ambient Google light wash
    private let ambientBlurWrapper = CALayer()
    private let ambientHost = CALayer()
    private let ambientGrad = CAGradientLayer()
    private let ambientMask = CAShapeLayer()

    // Stage 2: Rich mid-field inner optical glow
    private let midBlurWrapper = CALayer()
    private let midHost = CALayer()
    private let midGrad = CAGradientLayer()
    private let midMask = CAShapeLayer()

    // Stage 3: Luminous inner rim + soft white-hot edge filament
    private let coreBlurWrapper = CALayer()
    private let coreHost = CALayer()
    private let coreGrad = CAGradientLayer()
    private let coreMask = CAShapeLayer()
    private let filamentLayer = CAShapeLayer()

    // Enlarged frosted-glass top banner pill ("AGY is using <App>" / "AGY is controlling computer")
    private let pillLayer = CALayer()
    private let pillRimHost = CALayer()
    private let pillRimGrad = CAGradientLayer()
    private let pillRimMask = CAShapeLayer()
    private let pillGlowDot = CALayer()
    private let pillDotGrad = CAGradientLayer()
    private let bannerTextLayer = CrispTextLayer()

    private var isRecordingStyle = false
    private var lastAppName: String? = nil
    private var lastClientLabel: String = ""
    private var lastControllingComputer: Bool = false
    private var lastOccludersLocal: [CGRect] = []
    private var lastRenderedSize: CGSize = .zero
    private var hasRendered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer?.masksToBounds = true
        setupLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configureConic(_ g: CAGradientLayer, colors: [CGColor], locations: [NSNumber]) {
        g.type = .conic
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1.0, y: 0.5)
        g.colors = colors
        g.locations = locations
    }

    private func setupLayers() {
        guard let root = self.layer else { return }

        // Master root clips ALL light strictly inside the target window's rounded frame!
        contentRoot.masksToBounds = true
        contentRoot.cornerRadius = 11.0
        occlusionMask.fillRule = .evenOdd
        contentRoot.mask = occlusionMask
        root.addSublayer(contentRoot)

        // Stage 1: Wide inward ambient light pouring from edges inward (44pt stroke blurred 26pt -> ~22pt inward wash!)
        configureConic(ambientGrad, colors: GoogleLight.ringColors, locations: GoogleLight.ringLocations)
        ambientMask.fillColor = nil
        ambientMask.strokeColor = NSColor.white.cgColor
        ambientMask.lineWidth = 44.0
        ambientHost.mask = ambientMask
        ambientHost.addSublayer(ambientGrad)
        ambientHost.opacity = 0.62
        ambientBlurWrapper.addSublayer(ambientHost)
        if let blur = GoogleLight.makeGaussianBlur(radius: 24.0) {
            ambientBlurWrapper.filters = [blur]
        }
        contentRoot.addSublayer(ambientBlurWrapper)

        // Stage 2: Mid-field rich saturated inner optical aura (16pt stroke blurred 9pt)
        configureConic(midGrad, colors: GoogleLight.ringColors, locations: GoogleLight.ringLocations)
        midMask.fillColor = nil
        midMask.strokeColor = NSColor.white.cgColor
        midMask.lineWidth = 16.0
        midHost.mask = midMask
        midHost.addSublayer(midGrad)
        midHost.opacity = 0.85
        midBlurWrapper.addSublayer(midHost)
        if let blur = GoogleLight.makeGaussianBlur(radius: 9.0) {
            midBlurWrapper.filters = [blur]
        }
        contentRoot.addSublayer(midBlurWrapper)

        // Stage 3: Luminous inner rim (4.5pt soft-blurred) + subtle white-hot filament right along the inner bezel
        configureConic(coreGrad, colors: GoogleLight.ringColors, locations: GoogleLight.ringLocations)
        coreMask.fillColor = nil
        coreMask.strokeColor = NSColor.white.cgColor
        coreMask.lineWidth = 4.6
        coreHost.mask = coreMask
        coreHost.addSublayer(coreGrad)
        coreHost.opacity = 0.96
        coreBlurWrapper.addSublayer(coreHost)
        if let blur = GoogleLight.makeGaussianBlur(radius: 1.5) {
            coreBlurWrapper.filters = [blur]
        }
        contentRoot.addSublayer(coreBlurWrapper)

        filamentLayer.fillColor = nil
        filamentLayer.strokeColor = NSColor(calibratedWhite: 1.0, alpha: 0.62).cgColor
        filamentLayer.lineWidth = 1.4
        if let blur = GoogleLight.makeGaussianBlur(radius: 0.8) {
            filamentLayer.filters = [blur]
        }
        contentRoot.addSublayer(filamentLayer)

        // Enlarged frosted-glass header pill right at top-center of window
        pillLayer.backgroundColor = NSColor(calibratedRed: 0.045, green: 0.055, blue: 0.095, alpha: 0.92).cgColor
        pillLayer.cornerRadius = 17.0
        pillLayer.shadowColor = NSColor.black.cgColor
        pillLayer.shadowOpacity = 0.52
        pillLayer.shadowRadius = 12
        pillLayer.shadowOffset = CGSize(width: 0, height: -2.5)
        contentRoot.addSublayer(pillLayer)

        configureConic(pillRimGrad, colors: GoogleLight.ringColors, locations: GoogleLight.ringLocations)
        pillRimMask.fillColor = nil
        pillRimMask.strokeColor = NSColor.white.cgColor
        pillRimMask.lineWidth = 1.45
        pillRimHost.mask = pillRimMask
        pillRimHost.addSublayer(pillRimGrad)
        pillLayer.addSublayer(pillRimHost)

        configureConic(pillDotGrad, colors: GoogleLight.ringColors, locations: GoogleLight.ringLocations)
        pillGlowDot.masksToBounds = true
        pillGlowDot.addSublayer(pillDotGrad)
        pillLayer.addSublayer(pillGlowDot)

        bannerTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 1.0
        bannerTextLayer.alignment = .left
        pillLayer.addSublayer(bannerTextLayer)

        startAnimations()
    }

    private func startAnimations() {
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = -Double.pi * 2.0
        spin.duration = 4.0
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        ambientGrad.add(spin, forKey: "googleFlow")
        midGrad.add(spin, forKey: "googleFlow")
        coreGrad.add(spin, forKey: "googleFlow")

        let rimSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        rimSpin.fromValue = 0.0
        rimSpin.toValue = Double.pi * 2.0
        rimSpin.duration = 3.6
        rimSpin.repeatCount = .infinity
        rimSpin.isRemovedOnCompletion = false
        pillRimGrad.add(rimSpin, forKey: "pillRimFlow")

        let dotSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        dotSpin.fromValue = 0.0
        dotSpin.toValue = -Double.pi * 2.0
        dotSpin.duration = 1.8
        dotSpin.repeatCount = .infinity
        dotSpin.isRemovedOnCompletion = false
        pillDotGrad.add(dotSpin, forKey: "dotFlow")

        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.48
        breathe.toValue = 0.82
        breathe.duration = 2.0
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.isRemovedOnCompletion = false
        ambientHost.add(breathe, forKey: "lightBreathe")
    }

    private static func buildGeminiSparkleMask(size: CGFloat) -> CAShapeLayer {
        let cx = size / 2.0, cy = size / 2.0, r = size * 0.46, c = r * 0.15
        let path = CGMutablePath()
        path.move(to: CGPoint(x: cx, y: cy + r))
        path.addCurve(to: CGPoint(x: cx + r, y: cy), control1: CGPoint(x: cx + c, y: cy + c * 2.1), control2: CGPoint(x: cx + c * 2.1, y: cy + c))
        path.addCurve(to: CGPoint(x: cx, y: cy - r), control1: CGPoint(x: cx + c * 2.1, y: cy - c), control2: CGPoint(x: cx + c, y: cy - c * 2.1))
        path.addCurve(to: CGPoint(x: cx - r, y: cy), control1: CGPoint(x: cx - c, y: cy - c * 2.1), control2: CGPoint(x: cx - c * 2.1, y: cy - c))
        path.addCurve(to: CGPoint(x: cx, y: cy + r), control1: CGPoint(x: cx - c * 2.1, y: cy + c), control2: CGPoint(x: cx - c, y: cy + c * 2.1))
        path.closeSubpath()
        let mask = CAShapeLayer()
        mask.path = path
        return mask
    }

    func update(appName: String?, controllingComputer: Bool, recording: Bool, occludersLocalAppKit: [CGRect]) {
        let clientLabel = ClientIdentity.displayName
        if hasRendered
            && appName == lastAppName
            && clientLabel == lastClientLabel
            && controllingComputer == lastControllingComputer
            && recording == isRecordingStyle
            && occludersLocalAppKit == lastOccludersLocal
            && abs(bounds.width - lastRenderedSize.width) < 0.5
            && abs(bounds.height - lastRenderedSize.height) < 0.5 {
            return
        }
        hasRendered = true
        lastRenderedSize = bounds.size
        lastAppName = appName
        lastClientLabel = clientLabel
        lastControllingComputer = controllingComputer
        lastOccludersLocal = occludersLocalAppKit

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if recording != isRecordingStyle {
            isRecordingStyle = recording
            let cols = recording ? GoogleLight.recordingColors : GoogleLight.ringColors
            let locs = recording ? GoogleLight.recordingLocations : GoogleLight.ringLocations
            ambientGrad.colors = cols; ambientGrad.locations = locs
            midGrad.colors = cols; midGrad.locations = locs
            coreGrad.colors = cols; coreGrad.locations = locs
            pillRimGrad.colors = cols; pillRimGrad.locations = locs
            pillDotGrad.colors = cols; pillDotGrad.locations = locs
        }

        // Clean, airy native typography: "<Client> is using <App>" or "<Client> is controlling computer"
        let semiFont = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        let regFont = NSFont.systemFont(ofSize: 13.0, weight: .regular)
        let whiteAttr: [NSAttributedString.Key: Any] = [.font: semiFont, .foregroundColor: NSColor.white, .kern: 0.15]
        let mutedAttr: [NSAttributedString.Key: Any] = [.font: regFont, .foregroundColor: NSColor(calibratedRed: 0.74, green: 0.80, blue: 0.90, alpha: 0.95), .kern: 0.1]

        let attrStr = NSMutableAttributedString()
        attrStr.append(NSAttributedString(string: clientLabel, attributes: whiteAttr))
        let cleanApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if controllingComputer || cleanApp.isEmpty || cleanApp.lowercased() == "screen" {
            attrStr.append(NSAttributedString(string: recording ? " is recording " : " is ", attributes: mutedAttr))
            attrStr.append(NSAttributedString(string: recording ? "computer" : "controlling computer", attributes: whiteAttr))
        } else {
            attrStr.append(NSAttributedString(string: recording ? " is recording " : " is using ", attributes: mutedAttr))
            attrStr.append(NSAttributedString(string: cleanApp, attributes: whiteAttr))
        }
        bannerTextLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        bannerTextLayer.attributedText = attrStr

        let textSize = attrStr.size()
        let textW = ceil(textSize.width)
        let pillH: CGFloat = 34.0
        let pillW = ceil(textW + 48.0)

        let w = bounds.width
        let h = bounds.height
        let radius: CGFloat = min(11.0, min(w, h) * 0.12)

        contentRoot.frame = bounds
        contentRoot.cornerRadius = radius

        // Build even-odd visibility mask: outer window rounded rect MINUS any overlapping windows above it!
        let visPath = CGMutablePath()
        visPath.addRoundedRect(in: bounds, cornerWidth: radius, cornerHeight: radius)
        for occ in occludersLocalAppKit {
            visPath.addRect(occ)
        }
        occlusionMask.frame = bounds
        occlusionMask.path = visPath

        // Inner bezel stroke right along the window edge (clipped strictly inward by contentRoot!)
        let edgePath = CGPath(roundedRect: bounds.insetBy(dx: 1.0, dy: 1.0), cornerWidth: radius, cornerHeight: radius, transform: nil)
        let filamentPath = CGPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerWidth: max(1, radius - 0.5), cornerHeight: max(1, radius - 0.5), transform: nil)

        for layer in [ambientBlurWrapper, midBlurWrapper, coreBlurWrapper, ambientHost, midHost, coreHost, ambientMask, midMask, coreMask, filamentLayer] {
            layer.frame = bounds
        }
        ambientMask.path = edgePath
        midMask.path = edgePath
        coreMask.path = edgePath
        filamentLayer.path = filamentPath

        let diag = hypot(w, h) * 1.15
        let gradBounds = CGRect(x: 0, y: 0, width: diag, height: diag)
        let center = CGPoint(x: w / 2, y: h / 2)
        for g in [ambientGrad, midGrad, coreGrad] {
            g.bounds = gradBounds
            g.position = center
        }

        // Top-center Dynamic-Island banner pill snapped to integer pixels
        let topInset: CGFloat = (h > 120) ? 10.0 : 6.0
        let px = floor((w - pillW) / 2.0)
        let py = floor(max(6.0, h - topInset - pillH))
        pillLayer.frame = CGRect(x: px, y: py, width: pillW, height: pillH)
        pillLayer.cornerRadius = pillH / 2.0

        pillRimHost.frame = CGRect(x: 0, y: 0, width: pillW, height: pillH)
        let pillDiag = hypot(pillW, pillH) + 12.0
        pillRimGrad.bounds = CGRect(x: 0, y: 0, width: pillDiag, height: pillDiag)
        pillRimGrad.position = CGPoint(x: pillW / 2.0, y: pillH / 2.0)
        pillRimMask.path = CGPath(roundedRect: CGRect(x: 0.8, y: 0.8, width: pillW - 1.6, height: pillH - 1.6), cornerWidth: pillH / 2.0 - 0.8, cornerHeight: pillH / 2.0 - 0.8, transform: nil)

        let iconSize: CGFloat = recording ? 10.0 : 14.0
        pillGlowDot.frame = CGRect(x: 13.0, y: floor((pillH - iconSize) / 2.0), width: iconSize, height: iconSize)
        pillGlowDot.cornerRadius = recording ? iconSize / 2.0 : 0.0
        pillGlowDot.mask = recording ? nil : Self.buildGeminiSparkleMask(size: iconSize)
        pillDotGrad.frame = CGRect(x: -4, y: -4, width: iconSize + 8, height: iconSize + 8)

        bannerTextLayer.frame = CGRect(x: 33.0, y: 0.0, width: textW + 8.0, height: pillH)

        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        update(appName: lastAppName, controllingComputer: lastControllingComputer, recording: isRecordingStyle, occludersLocalAppKit: lastOccludersLocal)
    }
}

// MARK: - Virtual Cursor with Google Light Orb + Enlarged Status Bubble + Click Ripples

private final class VirtualCursorView: NSView {
    static let canvasSize: CGFloat = 520.0
    static let tipOffset = CGPoint(x: canvasSize / 2, y: canvasSize / 2)

    private let auraWrapper = CALayer()
    private let auraGrad = CAGradientLayer()
    private let rippleContainer = CALayer()
    private let cursorContainer = CALayer()
    private let badgeLayer = CALayer()
    private let badgeRimHost = CALayer()
    private let badgeRimGrad = CAGradientLayer()
    private let badgeRimMask = CAShapeLayer()
    private let badgeStarGrad = CAGradientLayer()
    private let badgeText = CrispTextLayer()
    private let toastLayer = CALayer()
    private let toastText = CrispTextLayer()
    private var customCursorImage: CGImage?
    private var lastStatusString: String = ""
    private var lastStatusClientLabel: String = ""
    private var lastStatusRecording: Bool = false
    private var hasRenderedStatus: Bool = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerUsesCoreImageFilters = true
        layer?.masksToBounds = false
        loadCustomCursorIfPresent()
        setupLayers()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func loadCustomCursorIfPresent() {
        let path = NSString(string: "~/.gemini/config/plugins/vision-cua/cursor.png").expandingTildeInPath
        if let img = NSImage(contentsOfFile: path),
           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            self.customCursorImage = cg
        }
    }

    private func setupLayers() {
        guard let root = self.layer else { return }
        let tip = Self.tipOffset
        let scale = NSScreen.main?.backingScaleFactor ?? 1.0

        // Maps SVG coordinates (Y-down, hotspot at 6.2, 4.6) into AppKit/CALayer (Y-up, hotspot at tip)
        func svgPt(_ sx: CGFloat, _ sy: CGFloat) -> CGPoint {
            CGPoint(x: tip.x + (sx - 6.2), y: tip.y - (sy - 4.6))
        }

        // Sleek Figma/Gemini aerodynamic swept-wing dart path (zero stretched stem!)
        func buildDartPath() -> CGMutablePath {
            let path = CGMutablePath()
            path.move(to: svgPt(6.2, 4.6))
            path.addCurve(to: svgPt(8.2, 2.6), control1: svgPt(5.5, 3.2), control2: svgPt(6.8, 1.9))
            path.addLine(to: svgPt(26.8, 11.9))
            path.addCurve(to: svgPt(26.4, 15.2), control1: svgPt(28.3, 12.6), control2: svgPt(28.0, 14.8))
            path.addLine(to: svgPt(18.0, 17.3))
            path.addCurve(to: svgPt(16.6, 18.7), control1: svgPt(17.3, 17.5), control2: svgPt(16.8, 18.0))
            path.addLine(to: svgPt(14.1, 26.9))
            path.addCurve(to: svgPt(10.7, 27.2), control1: svgPt(13.6, 28.5), control2: svgPt(11.4, 28.7))
            path.closeSubpath()
            return path
        }

        // Soft glowing Google 4-color prismatic underglow directly beneath dart
        let orbSize: CGFloat = 46.0
        let orbMask = CAShapeLayer()
        orbMask.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: orbSize, height: orbSize), transform: nil)

        auraGrad.type = .conic
        auraGrad.startPoint = CGPoint(x: 0.5, y: 0.5)
        auraGrad.endPoint = CGPoint(x: 1.0, y: 0.5)
        auraGrad.colors = GoogleLight.ringColors
        auraGrad.locations = GoogleLight.ringLocations
        auraGrad.bounds = CGRect(x: 0, y: 0, width: orbSize * 1.5, height: orbSize * 1.5)
        auraGrad.position = CGPoint(x: orbSize / 2, y: orbSize / 2)

        let orbHost = CALayer()
        orbHost.frame = CGRect(x: tip.x + 8 - orbSize / 2, y: tip.y - 10 - orbSize / 2, width: orbSize, height: orbSize)
        orbHost.mask = orbMask
        orbHost.addSublayer(auraGrad)
        orbHost.opacity = 0.62

        auraWrapper.frame = bounds
        auraWrapper.masksToBounds = false
        auraWrapper.addSublayer(orbHost)
        if let blur = GoogleLight.makeGaussianBlur(radius: 11.0) {
            auraWrapper.filters = [blur]
        }
        root.addSublayer(auraWrapper)

        let orbSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        orbSpin.fromValue = 0.0
        orbSpin.toValue = -Double.pi * 2.0
        orbSpin.duration = 2.6
        orbSpin.repeatCount = .infinity
        orbSpin.isRemovedOnCompletion = false
        auraGrad.add(orbSpin, forKey: "orbSpin")

        rippleContainer.frame = bounds
        rippleContainer.masksToBounds = false
        root.addSublayer(rippleContainer)

        cursorContainer.frame = bounds
        root.addSublayer(cursorContainer)

        if let customCG = customCursorImage {
            let imgLayer = CALayer()
            imgLayer.contents = customCG
            imgLayer.contentsGravity = .resizeAspect
            imgLayer.frame = CGRect(x: tip.x, y: tip.y - 34, width: 34, height: 34)
            cursorContainer.addSublayer(imgLayer)
        } else {
            let dartPath = buildDartPath()

            // 1. Crisp white outer stroke + deep drop shadow
            let pointer = CAShapeLayer()
            pointer.path = dartPath
            pointer.fillColor = NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.12, alpha: 0.98).cgColor
            pointer.strokeColor = NSColor(calibratedWhite: 1.0, alpha: 0.98).cgColor
            pointer.lineWidth = 1.65
            pointer.lineJoin = .round
            pointer.shadowColor = NSColor.black.cgColor
            pointer.shadowOpacity = 0.58
            pointer.shadowRadius = 4.2
            pointer.shadowOffset = CGSize(width: 0, height: -1.8)
            cursorContainer.addSublayer(pointer)

            // 2. Subtle dark-glass diagonal gradient inside the dart silhouette
            let bodyGrad = CAGradientLayer()
            bodyGrad.frame = CGRect(x: tip.x - 4, y: tip.y - 28, width: 30, height: 30)
            bodyGrad.colors = [
                NSColor(calibratedRed: 0.14, green: 0.17, blue: 0.25, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.11, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.06, alpha: 1.0).cgColor
            ]
            bodyGrad.startPoint = CGPoint(x: 0.1, y: 0.95)
            bodyGrad.endPoint = CGPoint(x: 0.9, y: 0.05)
            let bodyMask = CAShapeLayer()
            var bodyTx = CGAffineTransform(translationX: -(tip.x - 4), y: -(tip.y - 28))
            bodyMask.path = dartPath.copy(using: &bodyTx)
            bodyGrad.mask = bodyMask
            cursorContainer.addSublayer(bodyGrad)

            // 3. Subtle specular sheen facet on upper-right wing
            let facetPath = CGMutablePath()
            facetPath.move(to: svgPt(8.0, 4.2))
            facetPath.addLine(to: svgPt(24.6, 12.5))
            facetPath.addLine(to: svgPt(16.8, 14.8))
            facetPath.closeSubpath()

            let facetGrad = CAGradientLayer()
            facetGrad.frame = CGRect(x: tip.x, y: tip.y - 16, width: 22, height: 18)
            facetGrad.colors = [
                NSColor(calibratedWhite: 1.0, alpha: 0.30).cgColor,
                NSColor(calibratedWhite: 1.0, alpha: 0.0).cgColor
            ]
            facetGrad.startPoint = CGPoint(x: 0.0, y: 1.0)
            facetGrad.endPoint = CGPoint(x: 0.9, y: 0.1)
            let facetMask = CAShapeLayer()
            var facetTx = CGAffineTransform(translationX: -tip.x, y: -(tip.y - 16))
            facetMask.path = facetPath.copy(using: &facetTx)
            facetGrad.mask = facetMask
            cursorContainer.addSublayer(facetGrad)

            // 4. Live animated rotating Google 4-color inner prismatic hairline
            let innerPath = CGMutablePath()
            innerPath.move(to: svgPt(8.1, 5.1))
            innerPath.addLine(to: svgPt(24.4, 13.2))
            innerPath.addLine(to: svgPt(17.2, 15.1))
            innerPath.addCurve(to: svgPt(14.6, 17.7), control1: svgPt(15.9, 15.4), control2: svgPt(14.9, 16.4))
            innerPath.addLine(to: svgPt(12.6, 24.2))
            innerPath.closeSubpath()

            let rimBox = CGRect(x: tip.x - 2, y: tip.y - 26, width: 28, height: 28)
            let rimHost = CALayer()
            rimHost.frame = rimBox
            let rimGrad = CAGradientLayer()
            rimGrad.type = .conic
            rimGrad.startPoint = CGPoint(x: 0.5, y: 0.5)
            rimGrad.endPoint = CGPoint(x: 1.0, y: 0.5)
            rimGrad.colors = GoogleLight.ringColors
            rimGrad.locations = GoogleLight.ringLocations
            rimGrad.bounds = CGRect(x: 0, y: 0, width: 46, height: 46)
            rimGrad.position = CGPoint(x: rimBox.width / 2, y: rimBox.height / 2)
            rimHost.addSublayer(rimGrad)

            let rimMask = CAShapeLayer()
            var rimTx = CGAffineTransform(translationX: -rimBox.minX, y: -rimBox.minY)
            rimMask.path = innerPath.copy(using: &rimTx)
            rimMask.fillColor = nil
            rimMask.strokeColor = NSColor.white.cgColor
            rimMask.lineWidth = 1.05
            rimMask.lineJoin = .round
            rimHost.mask = rimMask
            rimHost.opacity = 0.92
            cursorContainer.addSublayer(rimHost)

            let rimSpin = CABasicAnimation(keyPath: "transform.rotation.z")
            rimSpin.fromValue = 0.0
            rimSpin.toValue = Double.pi * 2.0
            rimSpin.duration = 3.2
            rimSpin.repeatCount = .infinity
            rimSpin.isRemovedOnCompletion = false
            rimGrad.add(rimSpin, forKey: "rimSpin")
        }

        // Crisp, pixel-aligned frosted-glass status bubble right beside the dart ("✦ <Client> · clicking")
        let pillH: CGFloat = 28.0
        badgeLayer.cornerRadius = pillH / 2.0
        badgeLayer.backgroundColor = NSColor(calibratedRed: 0.045, green: 0.055, blue: 0.095, alpha: 0.94).cgColor
        badgeLayer.shadowColor = NSColor.black.cgColor
        badgeLayer.shadowOpacity = 0.56
        badgeLayer.shadowRadius = 7.0
        badgeLayer.shadowOffset = CGSize(width: 0, height: -2.0)

        badgeRimGrad.type = .conic
        badgeRimGrad.startPoint = CGPoint(x: 0.5, y: 0.5)
        badgeRimGrad.endPoint = CGPoint(x: 1.0, y: 0.5)
        badgeRimGrad.colors = GoogleLight.ringColors
        badgeRimGrad.locations = GoogleLight.ringLocations
        badgeRimMask.fillColor = nil
        badgeRimMask.strokeColor = NSColor.white.cgColor
        badgeRimMask.lineWidth = 1.35
        badgeRimHost.mask = badgeRimMask
        badgeRimHost.addSublayer(badgeRimGrad)
        badgeLayer.addSublayer(badgeRimHost)

        let pillSpin = CABasicAnimation(keyPath: "transform.rotation.z")
        pillSpin.fromValue = 0.0
        pillSpin.toValue = Double.pi * 2.0
        pillSpin.duration = 3.4
        pillSpin.repeatCount = .infinity
        pillSpin.isRemovedOnCompletion = false
        badgeRimGrad.add(pillSpin, forKey: "pillSpin")

        // Crisp vector 4-point Gemini sparkle inside the enlarged cursor bubble
        let starPath = CGMutablePath()
        let cx: CGFloat = 13.5, cy: CGFloat = pillH / 2.0, r: CGFloat = 5.4, c: CGFloat = 0.82
        starPath.move(to: CGPoint(x: cx, y: cy + r))
        starPath.addCurve(to: CGPoint(x: cx + r, y: cy), control1: CGPoint(x: cx + c, y: cy + c * 2.1), control2: CGPoint(x: cx + c * 2.1, y: cy + c))
        starPath.addCurve(to: CGPoint(x: cx, y: cy - r), control1: CGPoint(x: cx + c * 2.1, y: cy - c), control2: CGPoint(x: cx + c, y: cy - c * 2.1))
        starPath.addCurve(to: CGPoint(x: cx - r, y: cy), control1: CGPoint(x: cx - c, y: cy - c * 2.1), control2: CGPoint(x: cx - c * 2.1, y: cy - c))
        starPath.addCurve(to: CGPoint(x: cx, y: cy + r), control1: CGPoint(x: cx - c * 2.1, y: cy + c), control2: CGPoint(x: cx - c, y: cy + c * 2.1))
        starPath.closeSubpath()

        badgeStarGrad.frame = CGRect(x: 0, y: 0, width: 26, height: pillH)
        badgeStarGrad.colors = [GoogleLight.blue, GoogleLight.red, GoogleLight.yellow, GoogleLight.green]
        badgeStarGrad.startPoint = CGPoint(x: 0.25, y: 0.85)
        badgeStarGrad.endPoint = CGPoint(x: 0.85, y: 0.15)
        let starMask = CAShapeLayer()
        starMask.path = starPath
        badgeStarGrad.mask = starMask
        badgeLayer.addSublayer(badgeStarGrad)

        badgeText.contentsScale = scale
        badgeText.alignment = .left
        badgeLayer.addSublayer(badgeText)
        cursorContainer.addSublayer(badgeLayer)

        updateStatus("thinking…", recording: false)

        toastLayer.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.10, alpha: 0.94).cgColor
        toastLayer.cornerRadius = 11.0
        toastLayer.borderWidth = 1.0
        toastLayer.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.28).cgColor
        toastLayer.shadowColor = NSColor.black.cgColor
        toastLayer.shadowOpacity = 0.5
        toastLayer.shadowRadius = 8
        toastLayer.shadowOffset = CGSize(width: 0, height: -2)
        toastLayer.opacity = 0.0
        root.addSublayer(toastLayer)

        toastText.contentsScale = scale
        toastText.alignment = .center
        toastLayer.addSublayer(toastText)
    }

    func updateStatus(_ status: String, recording: Bool) {
        let tip = Self.tipOffset
        let clean = String(status.trimmingCharacters(in: .whitespacesAndNewlines).prefix(30))
        let clientLabel = ClientIdentity.displayName
        if hasRenderedStatus && clean == lastStatusString && clientLabel == lastStatusClientLabel && recording == lastStatusRecording {
            return
        }
        let recChanged = !hasRenderedStatus || (recording != lastStatusRecording)
        hasRenderedStatus = true
        lastStatusString = clean
        lastStatusClientLabel = clientLabel
        lastStatusRecording = recording

        // Crisp regular/medium weights + tabular digits so 1x 1440p displays stay razor-sharp with zero bold smear
        let agyFont = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        let stFont = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular)
        let agyAttr: [NSAttributedString.Key: Any] = [.font: agyFont, .foregroundColor: NSColor.white, .kern: 0.2]
        let sepAttr: [NSAttributedString.Key: Any] = [.font: stFont, .foregroundColor: NSColor(calibratedRed: 0.56, green: 0.64, blue: 0.78, alpha: 0.85)]
        let stAttr: [NSAttributedString.Key: Any] = [.font: stFont, .foregroundColor: NSColor(calibratedRed: 0.91, green: 0.94, blue: 1.0, alpha: 0.97), .kern: 0.1]

        let attr = NSMutableAttributedString(string: clientLabel, attributes: agyAttr)
        if !clean.isEmpty {
            attr.append(NSAttributedString(string: " · ", attributes: sepAttr))
            attr.append(NSAttributedString(string: clean, attributes: stAttr))
        }

        let textSize = attr.size()
        let textW = ceil(textSize.width)
        let pillH: CGFloat = 28.0
        let pillW = ceil(max(68.0, min(250.0, textW + 40.0)))

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if recChanged {
            let cols = recording ? GoogleLight.recordingColors : GoogleLight.ringColors
            let locs = recording ? GoogleLight.recordingLocations : GoogleLight.ringLocations
            badgeRimGrad.colors = cols
            badgeRimGrad.locations = locs
        }

        badgeLayer.frame = CGRect(x: floor(tip.x + 15.0), y: floor(tip.y - 46.0), width: pillW, height: pillH)
        badgeRimHost.frame = CGRect(x: 0, y: 0, width: pillW, height: pillH)
        let diag = hypot(pillW, pillH) + 10.0
        badgeRimGrad.bounds = CGRect(x: 0, y: 0, width: diag, height: diag)
        badgeRimGrad.position = CGPoint(x: pillW / 2.0, y: pillH / 2.0)
        badgeRimMask.path = CGPath(roundedRect: CGRect(x: 0.7, y: 0.7, width: pillW - 1.4, height: pillH - 1.4), cornerWidth: pillH / 2.0 - 0.7, cornerHeight: pillH / 2.0 - 0.7, transform: nil)

        badgeText.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        badgeText.attributedText = attr
        badgeText.frame = CGRect(x: 25.0, y: 0.0, width: pillW - 33.0, height: pillH)

        CATransaction.commit()
    }

    func pulseClick(color: CGColor, rings: Int = 1) {
        let tip = Self.tipOffset

        let press = CAKeyframeAnimation(keyPath: "transform.scale")
        press.values = [1.0, 0.84, 1.06, 1.0]
        press.keyTimes = [0.0, 0.25, 0.65, 1.0]
        press.duration = 0.22
        cursorContainer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        cursorContainer.position = tip
        cursorContainer.add(press, forKey: "cursorPress")

        spawnLightFlash(at: tip, color: color)
        for i in 0..<max(1, min(rings, 3)) {
            let delay = Double(i) * 0.11
            spawnRipple(at: tip, color: color, delay: delay, maxScale: 3.0 + CGFloat(i) * 0.45)
        }
    }

    private func spawnLightFlash(at center: CGPoint, color: CGColor) {
        let flashHost = CALayer()
        flashHost.frame = bounds
        flashHost.masksToBounds = false
        if let blur = GoogleLight.makeGaussianBlur(radius: 12.0) {
            flashHost.filters = [blur]
        }
        let r: CGFloat = 22.0
        let orb = CAShapeLayer()
        orb.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
        orb.position = center
        orb.path = CGPath(ellipseIn: orb.bounds, transform: nil)
        orb.fillColor = color
        orb.opacity = 0.0
        flashHost.addSublayer(orb)
        rippleContainer.addSublayer(flashHost)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.3
        scale.toValue = 2.0

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 0.90, 0.0]
        fade.keyTimes = [0.0, 0.18, 1.0]

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.42
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        orb.add(group, forKey: "flash")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.48) { [weak flashHost] in
            flashHost?.removeFromSuperlayer()
        }
    }

    private func spawnRipple(at center: CGPoint, color: CGColor, delay: Double, maxScale: CGFloat) {
        let r: CGFloat = 14.0
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
        ring.position = center
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = nil
        ring.strokeColor = color
        ring.lineWidth = 2.8
        ring.opacity = 0.0
        if let blur = GoogleLight.makeGaussianBlur(radius: 1.6) {
            ring.filters = [blur]
        }
        rippleContainer.addSublayer(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.25
        scale.toValue = maxScale

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 0.95, 0.38, 0.0]
        fade.keyTimes = [0.0, 0.14, 0.65, 1.0]

        let lineW = CABasicAnimation(keyPath: "lineWidth")
        lineW.fromValue = 3.2
        lineW.toValue = 0.6

        let group = CAAnimationGroup()
        group.animations = [scale, fade, lineW]
        group.duration = 0.48
        group.beginTime = CACurrentMediaTime() + delay
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        ring.add(group, forKey: "ripple")

        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.54) { [weak ring] in
            ring?.removeFromSuperlayer()
        }
    }

    func showToast(_ text: String, borderColor: CGColor = GoogleLight.blue) {
        let clean = String(text.prefix(28))
        let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedRed: 0.94, green: 0.96, blue: 1.0, alpha: 0.98),
            .kern: 0.15
        ]
        let attr = NSAttributedString(string: clean, attributes: attrs)
        let w = ceil(max(56.0, attr.size().width + 22.0))
        let h: CGFloat = 24.0
        let tip = Self.tipOffset

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toastLayer.borderColor = borderColor.copy(alpha: 0.78)
        toastLayer.frame = CGRect(x: floor(tip.x + 15.0), y: floor(tip.y - 78.0), width: w, height: h)
        toastText.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        toastText.attributedText = attr
        toastText.frame = CGRect(x: 0.0, y: 0.0, width: w, height: h)
        CATransaction.commit()

        let alreadyVisible = (toastLayer.animation(forKey: "toastFade") != nil)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = alreadyVisible ? [1.0, 1.0, 0.0] : [0.0, 1.0, 1.0, 0.0]
        fade.keyTimes = alreadyVisible ? [0.0, 0.78, 1.0] : [0.0, 0.08, 0.78, 1.0]
        fade.duration = 1.15
        fade.isRemovedOnCompletion = true
        toastLayer.removeAnimation(forKey: "toastFade")
        toastLayer.opacity = 0.0
        toastLayer.add(fade, forKey: "toastFade")
    }
}

// MARK: - OverlayHUD Coordinator (Inner-Window + Exact Occlusion Cutout)

final class OverlayHUD {
    static let shared = OverlayHUD()

    private let enabled: Bool
    private var borderPanel: HUDPanel?
    private var borderView: InnerWindowGlowView?
    private var cursorPanel: HUDPanel?
    private var cursorView: VirtualCursorView?

    private var currentCursorAppKit: NSPoint?
    private var currentStatusText: String = "thinking…"
    private var currentRecording: Bool = false
    private var currentTargetWID: CGWindowID? = nil
    private var currentAppName: String? = nil
    private var currentControllingComputer: Bool = false
    private var currentBoundsQuartz: CGRect = .zero
    private var glideTimer: DispatchSourceTimer?
    private var zAnchorTimer: DispatchSourceTimer?
    private var workspaceObserver: NSObjectProtocol?
    private var fadeWorkItem: DispatchWorkItem?
    private var currentOccludersQuartz: [CGRect] = []
    private var sessionActive: Bool = false
    private var lastBorderLevel: Int? = nil
    private var lastBorderAnchorWID: CGWindowID? = nil
    private var lastCursorLevel: Int? = nil
    private var lastCursorAnchorWID: CGWindowID? = nil
    private let visLock = NSLock()
    private var _visibleAtomic: Bool = true

    private func resetAnchorCacheOnMainThread() {
        lastBorderLevel = nil
        lastBorderAnchorWID = nil
        lastCursorLevel = nil
        lastCursorAnchorWID = nil
    }

    var isTargetVisibleOnScreen: Bool {
        visLock.withLock { _visibleAtomic }
    }

    private init() {
        self.enabled = ProcessInfo.processInfo.environment["VISION_CUA_NO_OVERLAY"] != "1"
    }

    /// Re-anchors the border & cursor panels with a zero-flicker 2-mode Z-order engine:
    /// 1) Unobstructed by other apps (`anchor.elevated == true`): elevates `borderPanel` (`level=4`) & `cursorPanel` (`5`/`102`)
    ///    so NO click, focus, or floating NSPanel inside the target app can EVER push the HUD behind the app!
    /// 2) Partially occluded by another app (`anchor.elevated == false`): drops to `targetLayer` (`0`) and verifies
    ///    actual WindowServer Z-index via `isWindowStrictlyAbove`, only re-ordering if the target actually slipped above HUD!
    private func anchorPanelsOnMainThread(force: Bool = false) {
        guard let bp = borderPanel else { return }
        if let wid = currentTargetWID, wid != 0 {
            let anchor = WindowManager.shared.hudAnchorInfo(for: wid, bounds: currentBoundsQuartz)
            if anchor.elevated {
                let borderNeedsOrder = force || !bp.isVisible
                    || lastBorderLevel != anchor.borderLayer
                    || lastBorderAnchorWID != 0
                if borderNeedsOrder {
                    bp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                    if bp.level.rawValue != anchor.borderLayer {
                        bp.level = NSWindow.Level(rawValue: anchor.borderLayer)
                    }
                    bp.orderFrontRegardless()
                    lastBorderLevel = anchor.borderLayer
                    lastBorderAnchorWID = 0
                }
                if let cp = cursorPanel, cp.isVisible {
                    let cursorNeedsOrder = force || borderNeedsOrder
                        || lastCursorLevel != anchor.cursorLayer
                        || lastCursorAnchorWID != 0
                    if cursorNeedsOrder {
                        cp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                        if cp.level.rawValue != anchor.cursorLayer {
                            cp.level = NSWindow.Level(rawValue: anchor.cursorLayer)
                        }
                        cp.orderFrontRegardless()
                        lastCursorLevel = anchor.cursorLayer
                        lastCursorAnchorWID = 0
                    }
                }
            } else {
                let actuallyAbove = bp.isVisible
                    && WindowManager.shared.isWindowStrictlyAbove(topWID: bp.windowNumber, bottomWID: anchor.borderAnchorWID)
                let borderNeedsOrder = force || !bp.isVisible || !actuallyAbove
                    || lastBorderLevel != anchor.borderLayer
                    || lastBorderAnchorWID != anchor.borderAnchorWID
                if borderNeedsOrder {
                    bp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                    if bp.level.rawValue != anchor.borderLayer {
                        bp.level = NSWindow.Level(rawValue: anchor.borderLayer)
                    }
                    bp.order(.above, relativeTo: Int(anchor.borderAnchorWID))
                    lastBorderLevel = anchor.borderLayer
                    lastBorderAnchorWID = anchor.borderAnchorWID
                }
                if let cp = cursorPanel, cp.isVisible {
                    let cursorAbove = WindowManager.shared.isWindowStrictlyAbove(topWID: cp.windowNumber, bottomWID: CGWindowID(bp.windowNumber))
                    let cursorNeedsOrder = force || borderNeedsOrder || !cursorAbove
                        || lastCursorLevel != anchor.cursorLayer
                        || lastCursorAnchorWID != anchor.cursorAnchorWID
                    if cursorNeedsOrder {
                        cp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                        if cp.level.rawValue != anchor.cursorLayer {
                            cp.level = NSWindow.Level(rawValue: anchor.cursorLayer)
                        }
                        cp.order(.above, relativeTo: bp.windowNumber)
                        lastCursorLevel = anchor.cursorLayer
                        lastCursorAnchorWID = anchor.cursorAnchorWID
                    }
                }
            }
        } else {
            let borderNeedsOrder = force || !bp.isVisible || lastBorderLevel != NSWindow.Level.floating.rawValue || lastBorderAnchorWID != 0
            if borderNeedsOrder {
                bp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                if bp.level != .floating { bp.level = .floating }
                bp.orderFrontRegardless()
                lastBorderLevel = NSWindow.Level.floating.rawValue
                lastBorderAnchorWID = 0
            }
            if let cp = cursorPanel, cp.isVisible {
                let targetLvl = NSWindow.Level.floating.rawValue + 1
                if force || borderNeedsOrder || lastCursorLevel != targetLvl || lastCursorAnchorWID != 0 {
                    cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                    if cp.level.rawValue != targetLvl { cp.level = NSWindow.Level(rawValue: targetLvl) }
                    cp.orderFrontRegardless()
                    lastCursorLevel = targetLvl
                    lastCursorAnchorWID = 0
                }
            }
        }
    }

    private func startZAnchorTrackingOnMainThread() {
        if workspaceObserver == nil {
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.syncAttachedWindowOnMainThread(forceReorder: true)
            }
        }
        guard zAnchorTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(140), repeating: .milliseconds(160))
        timer.setEventHandler { [weak self] in
            self?.syncAttachedWindowOnMainThread(forceReorder: false)
        }
        zAnchorTimer = timer
        timer.resume()
    }

    private func stopZAnchorTrackingOnMainThread() {
        zAnchorTimer?.cancel()
        zAnchorTimer = nil
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
    }

    /// Live-syncs window geometry, visibility, and hardware Z-order while HUD session is active.
    /// Automatically hides when another app completely covers `wid` (0 bleed) and wakes back up the instant
    /// the user switches back to the target app!
    private func syncAttachedWindowOnMainThread(forceReorder: Bool = false) {
        guard sessionActive else {
            stopZAnchorTrackingOnMainThread()
            return
        }
        guard let wid = currentTargetWID, wid != 0 else { return }

        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let entry = list.first else {
            visLock.withLock { _visibleAtomic = false }
            borderPanel?.orderOut(nil)
            cursorPanel?.orderOut(nil)
            resetAnchorCacheOnMainThread()
            sessionActive = false
            stopZAnchorTrackingOnMainThread()
            return
        }

        let onScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
        if !onScreen {
            visLock.withLock { _visibleAtomic = false }
            borderPanel?.orderOut(nil)
            cursorPanel?.orderOut(nil)
            resetAnchorCacheOnMainThread()
            return
        }

        if let bd = entry[kCGWindowBounds as String] as? [String: Any],
           let liveRect = CGRect(dictionaryRepresentation: bd as CFDictionary),
           liveRect.width >= 40, liveRect.height >= 40 {
            if abs(liveRect.minX - currentBoundsQuartz.minX) > 0.5
                || abs(liveRect.minY - currentBoundsQuartz.minY) > 0.5
                || abs(liveRect.width - currentBoundsQuartz.width) > 0.5
                || abs(liveRect.height - currentBoundsQuartz.height) > 0.5 {
                currentBoundsQuartz = liveRect
                let appRect = Self.quartzRectToAppKit(liveRect)
                borderPanel?.setFrame(appRect, display: false)
                borderView?.frame = NSRect(origin: .zero, size: appRect.size)
                borderView?.update(
                    appName: currentAppName,
                    controllingComputer: currentControllingComputer,
                    recording: currentRecording,
                    occludersLocalAppKit: []
                )
            }
        }

        let vis = WindowManager.shared.visibleFraction(windowID: wid, bounds: currentBoundsQuartz)
        let isVis = vis >= 0.05
        visLock.withLock { _visibleAtomic = isVis }
        currentOccludersQuartz = WindowManager.shared.occludingRects(above: wid, within: currentBoundsQuartz)

        if !isVis {
            if borderPanel?.isVisible == true {
                borderPanel?.orderOut(nil)
                cursorPanel?.orderOut(nil)
                resetAnchorCacheOnMainThread()
            }
            return
        }

        // Wake HUD back up smoothly if user switched back to the target app during an active session!
        let (panel, view) = ensureBorderPanel(quartzBounds: currentBoundsQuartz)
        view.update(
            appName: currentAppName,
            controllingComputer: currentControllingComputer,
            recording: currentRecording,
            occludersLocalAppKit: []
        )
        let wasHidden = !panel.isVisible
        if wasHidden {
            panel.alphaValue = 1.0
            if let cp = cursorPanel { cp.alphaValue = 1.0 }
        }
        anchorPanelsOnMainThread(force: forceReorder || wasHidden)
        if wasHidden, let cp = cursorPanel, let curPt = currentCursorAppKit {
            cp.setFrameOrigin(Self.snappedCursorOrigin(for: curPt))
            orderCursorPanelOnMainThread(cp)
        }
    }

    static func bootstrapAppKitOnMainThread() {
        let setup = {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
        }
        if Thread.isMainThread {
            setup()
        } else {
            DispatchQueue.main.sync(execute: setup)
        }
    }

    private static func primaryHeight() -> CGFloat {
        return CGDisplayBounds(CGMainDisplayID()).height
    }

    private static func quartzRectToAppKit(_ r: CGRect) -> NSRect {
        let h = primaryHeight()
        return NSRect(x: r.origin.x, y: h - (r.origin.y + r.size.height), width: r.size.width, height: r.size.height)
    }

    private static func quartzPointToAppKit(_ p: CGPoint) -> NSPoint {
        return NSPoint(x: p.x, y: primaryHeight() - p.y)
    }

    /// Converts global Quartz occluder rects into local AppKit view coordinates inside `targetQuartzBounds`.
    private static func occludersInLocalAppKit(_ occluders: [CGRect], targetQuartzBounds tb: CGRect) -> [CGRect] {
        return occluders.map { occ in
            let lx = occ.minX - tb.minX
            let ly = tb.maxY - occ.maxY // AppKit Y=0 is bottom of target window
            return CGRect(x: lx, y: ly, width: occ.width, height: occ.height)
        }
    }

    private func isPointOccluded(_ quartzPt: CGPoint) -> Bool {
        return currentOccludersQuartz.contains { $0.contains(quartzPt) }
    }

    private func ensureBorderPanel(quartzBounds: CGRect) -> (HUDPanel, InnerWindowGlowView) {
        // EXACT window frame — zero outward padding so macOS NEVER clamps or shifts it!
        let appRect = Self.quartzRectToAppKit(quartzBounds)
        if let p = borderPanel, let v = borderView {
            let f = p.frame
            if abs(f.minX - appRect.minX) > 0.5 || abs(f.minY - appRect.minY) > 0.5
                || abs(f.width - appRect.width) > 0.5 || abs(f.height - appRect.height) > 0.5 {
                p.setFrame(appRect, display: false)
                v.frame = NSRect(origin: .zero, size: appRect.size)
            }
            return (p, v)
        }
        let p = HUDPanel(frame: appRect)
        let v = InnerWindowGlowView(frame: NSRect(origin: .zero, size: appRect.size))
        p.contentView = v
        p.alphaValue = 0.0
        borderPanel = p
        borderView = v
        return (p, v)
    }

    private static func snappedCursorOrigin(for appKitPt: NSPoint) -> NSPoint {
        let half = VirtualCursorView.canvasSize / 2.0
        return NSPoint(x: (appKitPt.x - half).rounded(), y: (appKitPt.y - half).rounded())
    }

    private func ensureCursorPanel(at appKitPt: NSPoint) -> (HUDPanel, VirtualCursorView) {
        let sz = VirtualCursorView.canvasSize
        let origin = Self.snappedCursorOrigin(for: appKitPt)
        if let p = cursorPanel, let v = cursorView {
            return (p, v)
        }
        let p = HUDPanel(frame: NSRect(origin: origin, size: NSSize(width: sz, height: sz)))
        let v = VirtualCursorView(frame: NSRect(origin: .zero, size: NSSize(width: sz, height: sz)))
        v.updateStatus(currentStatusText, recording: currentRecording)
        p.contentView = v
        p.alphaValue = 0.0
        cursorPanel = p
        cursorView = v
        currentCursorAppKit = appKitPt
        return (p, v)
    }

    func showWindowGlow(
        quartzBounds: CGRect,
        status: String,
        appName: String? = nil,
        controllingComputer: Bool = false,
        recording: Bool = false,
        targetWindowID: CGWindowID? = nil
    ) {
        guard enabled else { return }

        var occluders: [CGRect] = []
        if let wid = targetWindowID, wid != 0 {
            let vis = WindowManager.shared.visibleFraction(windowID: wid, bounds: quartzBounds)
            if vis < 0.05 {
                visLock.withLock { _visibleAtomic = false }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.sessionActive = true
                    self.currentTargetWID = wid
                    self.currentAppName = appName
                    self.currentControllingComputer = controllingComputer
                    self.currentBoundsQuartz = quartzBounds
                    self.currentOccludersQuartz = [quartzBounds]
                    self.currentStatusText = status
                    self.currentRecording = recording
                    self.cancelFadeOut()
                    self.borderPanel?.orderOut(nil)
                    self.cursorPanel?.orderOut(nil)
                    self.resetAnchorCacheOnMainThread()
                    // Keep Z-anchor observer active briefly so switching back wakes HUD, with a hard safety fade-out!
                    self.startZAnchorTrackingOnMainThread()
                    self.scheduleFadeOutOnMainThread(after: 120.0)
                }
                return
            }
            occluders = WindowManager.shared.occludingRects(above: wid, within: quartzBounds)
        }
        visLock.withLock { _visibleAtomic = true }
        let localOcc: [CGRect] = (targetWindowID != nil && targetWindowID != 0)
            ? []
            : Self.occludersInLocalAppKit(occluders, targetQuartzBounds: quartzBounds)

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.sessionActive = true
            self.currentTargetWID = targetWindowID
            self.currentAppName = appName
            self.currentControllingComputer = controllingComputer
            self.currentBoundsQuartz = quartzBounds
            self.currentOccludersQuartz = occluders
            self.currentStatusText = status
            self.currentRecording = recording
            self.cancelFadeOut()
            let (panel, view) = self.ensureBorderPanel(quartzBounds: quartzBounds)
            view.update(appName: appName, controllingComputer: controllingComputer, recording: recording, occludersLocalAppKit: localOcc)
            self.cursorView?.updateStatus(status, recording: recording)
            self.anchorPanelsOnMainThread()
            if targetWindowID != nil && targetWindowID != 0 {
                self.startZAnchorTrackingOnMainThread()
            } else {
                self.stopZAnchorTrackingOnMainThread()
            }
            // Safety fallback so a thrown error in the caller can never leave zAnchorTimer running forever
            self.scheduleFadeOutOnMainThread(after: 120.0)
            if let cp = self.cursorPanel, cp.isVisible {
                if cp.alphaValue < 0.99 {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.16
                        cp.animator().alphaValue = 1.0
                    }
                }
            }
            if panel.alphaValue < 0.99 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    panel.animator().alphaValue = 1.0
                }
            }
        }
    }

    /// Zero-flicker status-only update for steps inside a multi-step `act` batch.
    /// Updates only the cursor status pill without re-framing, redrawing, or re-ordering the border panel!
    func updateStepStatus(_ status: String, recording: Bool? = nil) {
        guard enabled, isTargetVisibleOnScreen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.cancelFadeOut()
            self.currentStatusText = status
            if let r = recording { self.currentRecording = r }
            self.cursorView?.updateStatus(status, recording: self.currentRecording)
        }
    }

    /// Extends the active HUD fade-out timer (keeps the app smoothly glowing while the agent calls `windows` or thinks).
    func keepSessionAlive(seconds: Double = 120.0) {
        guard enabled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.sessionActive else { return }
            self.scheduleFadeOut(after: seconds)
        }
    }

    /// Ensures the vector AGY cursor stays continuously visible during an active session (never blinks away between steps).
    /// If already inside `quartzBounds`, leaves it parked where it last acted; otherwise parks cleanly inside the window.
    func ensureCursorVisible(in quartzBounds: CGRect) {
        guard enabled, isTargetVisibleOnScreen else { return }
        let appBounds = Self.quartzRectToAppKit(quartzBounds)
        let defaultPt = CGPoint(x: quartzBounds.minX + quartzBounds.width * 0.50, y: quartzBounds.minY + quartzBounds.height * 0.42)
        let defaultAppKit = Self.quartzPointToAppKit(defaultPt)

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.cancelFadeOut()
            if let cur = self.currentCursorAppKit, appBounds.insetBy(dx: 16, dy: 16).contains(cur) {
                let qCur = CGPoint(x: cur.x, y: Self.primaryHeight() - cur.y)
                if !self.isPointOccluded(qCur) {
                    let (panel, _) = self.ensureCursorPanel(at: cur)
                    self.orderCursorPanelOnMainThread(panel)
                    if panel.alphaValue < 0.99 {
                        NSAnimationContext.runAnimationGroup { ctx in
                            ctx.duration = 0.16
                            panel.animator().alphaValue = 1.0
                        }
                    }
                    return
                }
            }
            if self.isPointOccluded(defaultPt) { return }
            let (panel, _) = self.ensureCursorPanel(at: defaultAppKit)
            self.currentCursorAppKit = defaultAppKit
            panel.setFrameOrigin(Self.snappedCursorOrigin(for: defaultAppKit))
            self.orderCursorPanelOnMainThread(panel)
            if panel.alphaValue < 0.99 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    panel.animator().alphaValue = 1.0
                }
            }
        }
    }

    private func orderCursorPanelOnMainThread(_ cp: HUDPanel) {
        if let wid = currentTargetWID, wid != 0 {
            let anchor = WindowManager.shared.hudAnchorInfo(for: wid, bounds: currentBoundsQuartz)
            if anchor.elevated {
                let needsOrder = !cp.isVisible
                    || lastCursorLevel != anchor.cursorLayer
                    || lastCursorAnchorWID != 0
                if needsOrder {
                    cp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                    if cp.level.rawValue != anchor.cursorLayer {
                        cp.level = NSWindow.Level(rawValue: anchor.cursorLayer)
                    }
                    cp.orderFrontRegardless()
                    lastCursorLevel = anchor.cursorLayer
                    lastCursorAnchorWID = 0
                }
            } else {
                let aboveBorder = (borderPanel?.isVisible == true)
                    ? WindowManager.shared.isWindowStrictlyAbove(topWID: cp.windowNumber, bottomWID: CGWindowID(borderPanel!.windowNumber))
                    : WindowManager.shared.isWindowStrictlyAbove(topWID: cp.windowNumber, bottomWID: anchor.cursorAnchorWID)
                let needsOrder = !cp.isVisible || !aboveBorder
                    || lastCursorLevel != anchor.cursorLayer
                    || lastCursorAnchorWID != anchor.cursorAnchorWID
                if needsOrder {
                    cp.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
                    if cp.level.rawValue != anchor.cursorLayer {
                        cp.level = NSWindow.Level(rawValue: anchor.cursorLayer)
                    }
                    if let bp = borderPanel, bp.isVisible {
                        cp.order(.above, relativeTo: bp.windowNumber)
                    } else {
                        cp.order(.above, relativeTo: Int(anchor.cursorAnchorWID))
                    }
                    lastCursorLevel = anchor.cursorLayer
                    lastCursorAnchorWID = anchor.cursorAnchorWID
                }
            }
        } else {
            let targetLvl = NSWindow.Level.floating.rawValue + 1
            if !cp.isVisible || lastCursorLevel != targetLvl || lastCursorAnchorWID != 0 {
                cp.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                if cp.level.rawValue != targetLvl { cp.level = NSWindow.Level(rawValue: targetLvl) }
                cp.orderFrontRegardless()
                lastCursorLevel = targetLvl
                lastCursorAnchorWID = 0
            }
        }
    }

    func moveCursorInstant(to quartzPoint: CGPoint) {
        guard enabled, isTargetVisibleOnScreen else { return }
        let targetAppKit = Self.quartzPointToAppKit(quartzPoint)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isPointOccluded(quartzPoint) {
                self.cursorPanel?.orderOut(nil)
                return
            }
            self.cancelFadeOut()
            self.glideTimer?.cancel()
            self.glideTimer = nil
            let (panel, _) = self.ensureCursorPanel(at: targetAppKit)
            self.currentCursorAppKit = targetAppKit
            panel.setFrameOrigin(Self.snappedCursorOrigin(for: targetAppKit))
            self.orderCursorPanelOnMainThread(panel)
            panel.alphaValue = 1.0
        }
    }

    func glideCursor(to quartzPoint: CGPoint, duration: Double = 0.16) {
        guard enabled, isTargetVisibleOnScreen else { return }
        let targetAppKit = Self.quartzPointToAppKit(quartzPoint)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isPointOccluded(quartzPoint) {
                self.cursorPanel?.orderOut(nil)
                return
            }
            self.cancelFadeOut()
            let (panel, _) = self.ensureCursorPanel(at: targetAppKit)
            self.orderCursorPanelOnMainThread(panel)
            if panel.alphaValue < 0.99 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    panel.animator().alphaValue = 1.0
                }
            }

            let startPt = self.currentCursorAppKit ?? targetAppKit
            let dist = hypot(targetAppKit.x - startPt.x, targetAppKit.y - startPt.y)

            self.glideTimer?.cancel()
            self.glideTimer = nil

            if dist < 4.0 || duration <= 0.02 {
                self.currentCursorAppKit = targetAppKit
                panel.setFrameOrigin(Self.snappedCursorOrigin(for: targetAppKit))
                return
            }

            let startTime = CFAbsoluteTimeGetCurrent()
            let dur = max(0.06, min(duration, 0.35))
            let midX = (startPt.x + targetAppKit.x) / 2.0
            let midY = (startPt.y + targetAppKit.y) / 2.0 + min(24.0, dist * 0.08)
            let ctrl = NSPoint(x: midX, y: midY)

            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(8))
            timer.setEventHandler { [weak self, weak panel] in
                guard let self = self, let panel = panel else { return }
                let rawT = min(1.0, (CFAbsoluteTimeGetCurrent() - startTime) / dur)
                let t = 1.0 - pow(1.0 - rawT, 3.0)
                let inv = 1.0 - t
                let x = inv * inv * startPt.x + 2 * inv * t * ctrl.x + t * t * targetAppKit.x
                let y = inv * inv * startPt.y + 2 * inv * t * ctrl.y + t * t * targetAppKit.y
                let pt = NSPoint(x: x, y: y)
                self.currentCursorAppKit = pt
                panel.setFrameOrigin(Self.snappedCursorOrigin(for: pt))
                if rawT >= 1.0 {
                    self.glideTimer?.cancel()
                    self.glideTimer = nil
                }
            }
            self.glideTimer = timer
            timer.resume()
        }
    }

    func pulseClick(at quartzPoint: CGPoint, button: String = "left", count: Int = 1) {
        guard enabled, isTargetVisibleOnScreen else { return }
        let targetAppKit = Self.quartzPointToAppKit(quartzPoint)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isPointOccluded(quartzPoint) { return }
            self.cancelFadeOut()
            let (panel, view) = self.ensureCursorPanel(at: targetAppKit)
            self.glideTimer?.cancel()
            self.glideTimer = nil
            self.currentCursorAppKit = targetAppKit
            panel.setFrameOrigin(Self.snappedCursorOrigin(for: targetAppKit))
            self.orderCursorPanelOnMainThread(panel)
            panel.alphaValue = 1.0

            let color: CGColor
            switch button.lowercased() {
            case "right": color = GoogleLight.red
            case "middle": color = GoogleLight.yellow
            default: color = GoogleLight.blue
            }
            view.pulseClick(color: color, rings: max(1, count))
        }
    }

    func showActionToast(at quartzPoint: CGPoint?, text: String, style: String = "key") {
        guard enabled, isTargetVisibleOnScreen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let q = quartzPoint, self.isPointOccluded(q) { return }
            self.cancelFadeOut()
            let pt = quartzPoint.map(Self.quartzPointToAppKit)
                ?? self.currentCursorAppKit
                ?? NSPoint(x: Self.primaryHeight() / 2, y: Self.primaryHeight() / 2)
            let (panel, view) = self.ensureCursorPanel(at: pt)
            self.orderCursorPanelOnMainThread(panel)
            panel.alphaValue = 1.0
            let col: CGColor = (style == "abort") ? GoogleLight.red : (style == "type" ? GoogleLight.green : GoogleLight.yellow)
            view.showToast(text, borderColor: col)
        }
    }

    func pulseAborted(reason: String = "double_esc") {
        guard enabled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let isMouse = (reason == "mouse_move")
            let statusLabel = isMouse ? "aborted (mouse)" : "aborted (Esc×2)"
            let toastLabel = isMouse ? "✋ Mouse Takeover" : "✕ Aborted"
            self.currentStatusText = statusLabel
            self.currentRecording = true
            self.cursorView?.updateStatus(statusLabel, recording: true)
            self.cursorView?.showToast(toastLabel, borderColor: GoogleLight.red)
            self.scheduleFadeOut(after: 0.65)
        }
    }

    private func cancelFadeOut() {
        fadeWorkItem?.cancel()
        fadeWorkItem = nil
    }

    func scheduleFadeOut(after seconds: Double = 1.6) {
        guard enabled else { return }
        DispatchQueue.main.async { [weak self] in
            self?.scheduleFadeOutOnMainThread(after: seconds)
        }
    }

    private func scheduleFadeOutOnMainThread(after seconds: Double) {
        self.cancelFadeOut()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.42
                self.borderPanel?.animator().alphaValue = 0.0
                self.cursorPanel?.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                guard let self = self else { return }
                if (self.borderPanel?.alphaValue ?? 0) < 0.05 {
                    self.sessionActive = false
                    self.borderPanel?.orderOut(nil)
                    self.stopZAnchorTrackingOnMainThread()
                    self.resetAnchorCacheOnMainThread()
                }
                if (self.cursorPanel?.alphaValue ?? 0) < 0.05 {
                    self.cursorPanel?.orderOut(nil)
                    self.lastCursorLevel = nil
                    self.lastCursorAnchorWID = nil
                }
            })
        }
        self.fadeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func hideImmediately() {
        DispatchQueue.main.async { [weak self] in
            self?.sessionActive = false
            self?.cancelFadeOut()
            self?.stopZAnchorTrackingOnMainThread()
            self?.glideTimer?.cancel()
            self?.glideTimer = nil
            self?.borderPanel?.orderOut(nil)
            self?.cursorPanel?.orderOut(nil)
            self?.resetAnchorCacheOnMainThread()
        }
    }
}
