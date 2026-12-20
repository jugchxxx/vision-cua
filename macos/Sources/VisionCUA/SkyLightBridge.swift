import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import Darwin

/// Dynamic bridge to private SkyLight & AppServices symbols verified on macOS 27.x arm64.
/// Loaded via dlopen/dlsym so linking stays clean and never crashes if a symbol moves.
final class SkyLightBridge {
    static let shared = SkyLightBridge()

    private typealias SLEventPostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> CGError
    private typealias SetFrontOptsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SLSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias SLSOrderWindowFn = @convention(c) (Int32, UInt32, Int32, UInt32) -> CGError
    private typealias SLSGetWindowOwnerFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> CGError

    private let slEventPostToPid: SLEventPostToPidFn?
    private let axUIElementGetWindow: AXUIElementGetWindowFn?
    private let slpsPostEventRecordTo: SLPSPostEventRecordToFn?
    private let setFrontProcessWithOptions: SetFrontOptsFn?
    private let getProcessForPID: GetProcessForPIDFn?
    private let slsMainConnectionID: SLSMainConnectionIDFn?
    private let slsOrderWindow: SLSOrderWindowFn?
    private let slsGetWindowOwner: SLSGetWindowOwnerFn?

    var hasSkyLightPostToPid: Bool { slEventPostToPid != nil }
    var hasAXGetWindow: Bool { axUIElementGetWindow != nil }
    var hasSLPSPostEvent: Bool { slpsPostEventRecordTo != nil && getProcessForPID != nil }
    var hasSLSOrderWindow: Bool { slsMainConnectionID != nil && slsOrderWindow != nil }

    private init() {
        let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let appSvc = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
        let global = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT

        func resolve<T>(_ name: String, from handles: [UnsafeMutableRawPointer?]) -> T? {
            for h in handles {
                if let ptr = dlsym(h, name) {
                    return unsafeBitCast(ptr, to: T.self)
                }
            }
            return nil
        }

        self.slEventPostToPid = resolve("SLEventPostToPid", from: [sky, global])
        self.axUIElementGetWindow = resolve("_AXUIElementGetWindow", from: [appSvc, global])
        self.slpsPostEventRecordTo = resolve("SLPSPostEventRecordTo", from: [sky, global])
        self.setFrontProcessWithOptions = resolve("_SLPSSetFrontProcessWithOptions", from: [sky, global])
        self.getProcessForPID = resolve("GetProcessForPID", from: [appSvc, global])
        self.slsMainConnectionID = resolve("SLSMainConnectionID", from: [sky, global])
        self.slsOrderWindow = resolve("SLSOrderWindow", from: [sky, global])
        self.slsGetWindowOwner = resolve("SLSGetWindowOwner", from: [sky, global])
    }

    /// Returns the WindowServer owner connection ID for a given CGWindowID (required for field 52 on NSEvent-backed CGEvents).
    func windowOwnerConnectionID(for windowID: CGWindowID) -> Int32 {
        guard let connFn = slsMainConnectionID, let ownerFn = slsGetWindowOwner, windowID != 0 else {
            return 0
        }
        var ownerCid: Int32 = 0
        if ownerFn(connFn(), windowID, &ownerCid) == .success {
            return ownerCid
        }
        return 0
    }

    /// Places `windowID` directly 1 Z-layer above `relativeTo` without raising either window.
    @discardableResult
    func orderWindowAbove(windowID: CGWindowID, relativeTo targetWindowID: CGWindowID) -> Bool {
        guard let connFn = slsMainConnectionID, let orderFn = slsOrderWindow,
              windowID != 0, targetWindowID != 0 else {
            return false
        }
        return orderFn(connFn(), windowID, 1, targetWindowID) == .success
    }

    /// Posts a CGEvent directly to a target PID (never double-posts!).
    @discardableResult
    func postToPid(_ pid: pid_t, event: CGEvent) -> (ok: Bool, backend: String) {
        event.postToPid(pid)
        return (true, "skylight_pid")
    }

    /// Retrieves the CGWindowID backing an AXUIElement window.
    func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axUIElementGetWindow else { return nil }
        var wid: CGWindowID = 0
        if fn(element, &wid) == .success, wid != 0 {
            return wid
        }
        return nil
    }

    /// Current monotonic uptime in nanoseconds (required by macOS 15+/27 CGEvent validation).
    static func nowNanoseconds() -> CGEventTimestamp {
        return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    /// Stamps a CGEvent with target PID, windowID (51/91/92), and WindowServer owner connection ID (52).
    static func stampBackgroundEvent(_ event: CGEvent, pid: pid_t, windowID: CGWindowID?, ownerCid: Int32 = 0) {
        event.timestamp = nowNanoseconds()
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        if let wid = windowID, wid != 0 {
            if let f51 = CGEventField(rawValue: 51) {
                event.setIntegerValueField(f51, value: Int64(wid))
            }
            let cid = ownerCid != 0 ? ownerCid : SkyLightBridge.shared.windowOwnerConnectionID(for: wid)
            if cid != 0, let f52 = CGEventField(rawValue: 52) {
                event.setIntegerValueField(f52, value: Int64(cid))
            }
            if let f91 = CGEventField(rawValue: 91) {
                event.setIntegerValueField(f91, value: Int64(wid))
            }
            if let f92 = CGEventField(rawValue: 92) {
                event.setIntegerValueField(f92, value: Int64(wid))
            }
        }
    }

    private let keyLock = NSLock()
    private var lastKeyPid: pid_t = 0
    private var lastKeyWindowID: CGWindowID = 0
    private var lastKeyTime: CFAbsoluteTime = 0

    /// Makes a target window key for event delivery WITHOUT raising its Z-order or switching Spaces.
    /// - Skips completely when the target app is already frontmost (it is already key; posting synthetic
    ///   SLPS 0x01/0x02 records to a frontmost window triggers titlebar double-click Zoom!).
    /// - Throttles repeated calls for the same (pid, windowID) within 1.5s so rapid multi-step batches
    ///   never coalesce two 0x01/0x02 focus records into a <500ms titlebar double-click.
    @discardableResult
    func makeKeyWithoutRaise(pid: pid_t, windowID: CGWindowID) -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            return true
        }
        let now = CFAbsoluteTimeGetCurrent()
        keyLock.lock()
        let recentlyFocused = (lastKeyPid == pid && lastKeyWindowID == windowID && (now - lastKeyTime) < 1.5)
        if !recentlyFocused {
            lastKeyPid = pid
            lastKeyWindowID = windowID
            lastKeyTime = now
        }
        keyLock.unlock()
        if recentlyFocused {
            return true
        }

        guard let getPSN = getProcessForPID, let postRecord = slpsPostEventRecordTo else {
            return false
        }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        guard getPSN(pid, &psn) == noErr else { return false }

        if let setFront = setFrontProcessWithOptions {
            _ = setFront(&psn, windowID, 0x100) // kSLPSUserGenerated
        }

        var b1 = [UInt8](repeating: 0, count: 0xf8)
        var b2 = [UInt8](repeating: 0, count: 0xf8)
        b1[0x04] = 0xf8; b1[0x08] = 0x01; b1[0x3a] = 0x10
        b2[0x04] = 0xf8; b2[0x08] = 0x02; b2[0x3a] = 0x10
        var widLE = windowID.littleEndian
        withUnsafeBytes(of: &widLE) { raw in
            for i in 0..<4 {
                b1[0x3c + i] = raw[i]
                b2[0x3c + i] = raw[i]
            }
        }
        let e1 = postRecord(&psn, b1)
        let e2 = postRecord(&psn, b2)
        return e1 == .success || e2 == .success
    }
}
