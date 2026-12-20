import Foundation
import CoreGraphics

// MARK: - Constants

let SKYDIVE_MAGIC_USER_DATA: Int64 = 0x534B5944 // "SKYD"
let SKYDIVE_VERSION = "1.0.0"

// MARK: - Geometry & UI Models

struct RectBox: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    var centerX: Double { x + w * 0.5 }
    var centerY: Double { y + h * 0.5 }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = (x * 10).rounded() / 10
        self.y = (y * 10).rounded() / 10
        self.w = (w * 10).rounded() / 10
        self.h = (h * 10).rounded() / 10
    }

    init(_ rect: CGRect) {
        self.init(x: Double(rect.origin.x), y: Double(rect.origin.y), w: Double(rect.size.width), h: Double(rect.size.height))
    }
}

struct UIElementNode: Codable, Equatable {
    var id: String
    var role: String
    var title: String
    var value: String?
    var placeholder: String?
    var enabled: Bool
    var focused: Bool
    var bounds: RectBox
    var actions: [String]

    func signature() -> String {
        "\(role)|\(title)|\(value ?? "")|\(enabled)|\(focused)|\(Int(bounds.x)),\(Int(bounds.y)),\(Int(bounds.w)),\(Int(bounds.h))"
    }
}

struct UIDelta: Codable {
    var appName: String
    var bundleId: String
    var windowTitle: String
    var totalElements: Int
    var isFullSnapshot: Bool
    var added: [UIElementNode]
    var changed: [UIElementNode]
    var removedIds: [String]
    var scanMs: Double
}

// MARK: - Stream & Frame Models

struct FrameDeltaInfo: Codable {
    var streamActive: Bool
    var captureBackend: String
    var fps: Double
    var frameSeq: UInt64
    var frameAgeMs: Double
    var changedRatio: Double
    var changedBBox: RectBox?
    var screenWidth: Double
    var screenHeight: Double
}

struct CapturedFramePayload: Codable {
    var jpegBase64: String?
    var savedPath: String?
    var width: Int
    var height: Int
    var logicalWidth: Double
    var logicalHeight: Double
    var cropBox: RectBox?
    var bytes: Int
    var encodeMs: Double
    var somCount: Int
}

// MARK: - Action Batch Models

struct ActionStep: Codable {
    var op: String
    var element_id: String?
    var query: String?
    var role: String?
    var x: Double?
    var y: Double?
    var to_x: Double?
    var to_y: Double?
    var to_element_id: String?
    var text: String?
    var key: String?
    var keys: [String]?
    var dx: Double?
    var dy: Double?
    var app: String?
    var url: String?
    var timeout_ms: Int?
    var settle_ms: Int?
    var duration_ms: Int?
    var expect_text: String?
    var expect_absent: Bool?
    var clear_first: Bool?
    var paste: Bool?
    var label: String?
}

struct ActionStepResult: Codable {
    var index: Int
    var op: String
    var ok: Bool
    var target: String?
    var x: Double?
    var y: Double?
    var elapsedMs: Double
    var note: String?
}

struct DestructiveGateInfo: Codable {
    var stepIndex: Int
    var op: String
    var reason: String
    var targetLabel: String
}

// MARK: - Annotation Models

struct OverlayAnnotation: Codable {
    var id: String?
    var kind: String // box | circle | arrow | label | spotlight
    var element_id: String?
    var x: Double?
    var y: Double?
    var w: Double?
    var h: Double?
    var from_x: Double?
    var from_y: Double?
    var to_x: Double?
    var to_y: Double?
    var text: String?
    var color: String?
    var step_number: Int?
    var ttl_ms: Int?
}

// MARK: - Config & Metrics

struct DaemonConfig: Codable {
    var fps: Int = 20
    var maxWidth: Int = 1280
    var jpegQuality: Double = 0.72
    var hudVisible: Bool = true
    var cursorVisible: Bool = true
    var mouseTakeoverPx: Double = 14.0
    var doubleEscMs: Int = 900
}

struct SessionMetrics: Codable {
    var totalActions: Int = 0
    var totalBatches: Int = 0
    var totalObservations: Int = 0
    var totalSkydiveMs: Double = 0
    var legacyBaselineMs: Double = 0
    var avgActionMs: Double {
        totalActions > 0 ? (totalSkydiveMs / Double(totalActions)) : 0
    }
    var effectiveSpeedupX: Double {
        totalSkydiveMs > 1.0 ? min(99.9, legacyBaselineMs / totalSkydiveMs) : 0
    }
}

// MARK: - Dynamic JSON IPC Envelope

struct IPCRequest: Codable {
    var id: String?
    var method: String
    var params: [String: AnyCodable]?
}

struct IPCResponse: Codable {
    var id: String?
    var ok: Bool
    var result: AnyCodable?
    var error: String?
    var elapsedMs: Double?
}

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = NSNull()
        } else if let b = try? container.decode(Bool.self) {
            value = b
        } else if let i = try? container.decode(Int.self) {
            value = i
        } else if let d = try? container.decode(Double.self) {
            value = d
        } else if let s = try? container.decode(String.self) {
            value = s
        } else if let arr = try? container.decode([AnyCodable].self) {
            value = arr.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case is NSNull:
            try container.encodeNil()
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                try container.encode(num.boolValue)
            } else if CFNumberIsFloatType(num) {
                let d = num.doubleValue
                try container.encode((d.isNaN || d.isInfinite) ? 0.0 : d)
            } else {
                try container.encode(num.int64Value)
            }
        case let s as String:
            try container.encode(s)
        case let arr as [Any]:
            try container.encode(arr.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        case let enc as Encodable:
            try enc.encode(to: encoder)
        default:
            try container.encode(String(describing: value))
        }
    }

    var stringValue: String? { value as? String }
    var intValue: Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        return nil
    }
    var doubleValue: Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        return nil
    }
    var boolValue: Bool? { value as? Bool }
}

func nowMs() -> Double {
    CFAbsoluteTimeGetCurrent() * 1000.0
}

func encodableToDict<T: Encodable>(_ obj: T) -> Any {
    guard let data = try? JSONEncoder().encode(obj),
          let json = try? JSONSerialization.jsonObject(with: data) else {
        return [String: Any]()
    }
    return json
}
