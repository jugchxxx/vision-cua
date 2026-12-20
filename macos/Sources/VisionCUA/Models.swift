import Foundation
import CoreGraphics

// MARK: - Generic JSON representation for lightweight zero-dep MCP

enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let arr): try container.encode(arr)
        case .object(let obj): try container.encode(obj)
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    func toCompactJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

// MARK: - Window & Capture Models

struct WindowInfo {
    let windowID: CGWindowID
    let pid: pid_t
    let appName: String
    let bundleID: String
    let title: String
    let bounds: CGRect       // Quartz top-left global logical points
    let boundsNorm: [Int]    // [x1, y1, x2, y2] in 0..1000 relative to primary display
    let isOnScreen: Bool
    let isFrontmost: Bool
    let layer: Int

    func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "window_id": .int(Int(windowID)),
            "pid": .int(Int(pid)),
            "app": .string(appName),
            "bundle_id": .string(bundleID),
            "title": .string(title),
            "bounds_px": .array([
                .int(Int(bounds.origin.x.rounded())),
                .int(Int(bounds.origin.y.rounded())),
                .int(Int(bounds.size.width.rounded())),
                .int(Int(bounds.size.height.rounded()))
            ]),
            "bounds_norm": .array(boundsNorm.map { .int($0) }),
            "on_screen": .bool(isOnScreen),
            "frontmost": .bool(isFrontmost)
        ]
        if layer != 0 {
            obj["layer"] = .int(layer)
        }
        return .object(obj)
    }
}

enum CaptureTarget: Equatable, Hashable {
    case display(CGDirectDisplayID)
    case window(windowID: CGWindowID, pid: pid_t, includePanels: Bool = true)

    var cacheKey: String {
        switch self {
        case .display(let d): return "display_\(d)"
        case .window(let w, _, let panels): return panels ? "window_\(w)_app" : "window_\(w)"
        }
    }
}

/// Stored per emitted frame so subsequent `act` calls using `0..1000` coords
/// automatically map through zoomed ROI crops back to global logical screen points.
struct ViewportState {
    let frameID: String
    let target: CaptureTarget
    let targetBounds: CGRect     // Logical screen rect of the display or window at capture time
    let cropNorm: CGRect         // Normalized [0..1] sub-rect within targetBounds (full = 0,0,1,1)
    let imageWidth: Int
    let imageHeight: Int
    let appName: String?
    let windowTitle: String?
    let createdAt: CFAbsoluteTime

    /// Converts normalized (0..1000, 0..1000) coordinates in this frame to global Quartz logical coordinates.
    func toGlobalPoint(normX: Double, normY: Double) -> CGPoint {
        let u = min(max(normX / 1000.0, 0.0), 1.0)
        let v = min(max(normY / 1000.0, 0.0), 1.0)
        let targetU = cropNorm.origin.x + u * cropNorm.size.width
        let targetV = cropNorm.origin.y + v * cropNorm.size.height
        let gx = targetBounds.origin.x + targetU * targetBounds.size.width
        let gy = targetBounds.origin.y + targetV * targetBounds.size.height
        return CGPoint(x: gx, y: gy)
    }

    /// Converts a global logical point back to normalized (0..1000) within this frame (for drawing markers).
    func toFrameNorm(globalPoint: CGPoint) -> (x: Double, y: Double) {
        guard targetBounds.width > 0, targetBounds.height > 0, cropNorm.width > 0, cropNorm.height > 0 else {
            return (500, 500)
        }
        let targetU = (globalPoint.x - targetBounds.origin.x) / targetBounds.width
        let targetV = (globalPoint.y - targetBounds.origin.y) / targetBounds.height
        let u = (targetU - cropNorm.origin.x) / cropNorm.width
        let v = (targetV - cropNorm.origin.y) / cropNorm.height
        return (u * 1000.0, v * 1000.0)
    }
}

struct AXHint {
    let role: String
    let title: String
    let normX: Int
    let normY: Int
    let boundsNorm: [Int] // [x1, y1, x2, y2]

    func toJSON() -> JSONValue {
        return .object([
            "role": .string(role),
            "label": .string(title),
            "at": .array([.int(normX), .int(normY)]),
            "box": .array(boundsNorm.map { .int($0) })
        ])
    }
}

struct DiffMetrics {
    let changed: Bool
    let changedPct: Double
    let changedBBox: [Int]? // [x1, y1, x2, y2] in 0..1000
    let settled: Bool
    let elapsedMs: Int
}
