import Foundation

/// 保留字段顺序的 JSON。
///
/// 顺序在这里有用：模型按工具定义里的顺序填参数，坐标排在最前面，身体才能提前往那边滑。
/// `JSONEncoder` 不保证顺序，所以自己写一个很小的。
public indirect enum JSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([Field])

    public struct Field: Equatable, Sendable {
        public var key: String
        public var value: JSON
        public init(_ key: String, _ value: JSON) {
            self.key = key
            self.value = value
        }
    }

    // MARK: 取值

    public subscript(_ key: String) -> JSON? {
        guard case .object(let fields) = self else { return nil }
        return fields.first { $0.key == key }?.value
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var number: Double? { if case .number(let n) = self { return n }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSON]? { if case .array(let a) = self { return a }; return nil }

    public var int: Int? {
        guard let n = number, n.isFinite, abs(n) < 1e15 else { return nil }
        return Int(n)
    }

    // MARK: 写出去

    public var text: String {
        var out = ""
        write(to: &out)
        return out
    }

    private func write(to out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .number(let n):
            if !n.isFinite {
                out += "null"
            } else if n == n.rounded(), abs(n) < 1e15 {
                out += String(Int64(n))
            } else {
                out += String(n)
            }
        case .string(let s): JSON.quote(s, to: &out)
        case .array(let items):
            out += "["
            for (i, v) in items.enumerated() {
                if i > 0 { out += "," }
                v.write(to: &out)
            }
            out += "]"
        case .object(let fields):
            out += "{"
            for (i, f) in fields.enumerated() {
                if i > 0 { out += "," }
                JSON.quote(f.key, to: &out)
                out += ":"
                f.value.write(to: &out)
            }
            out += "}"
        }
    }

    private static func quote(_ s: String, to out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let c where c.value < 0x20:
                let hex = String(c.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(u)
            }
        }
        out += "\""
    }

    // MARK: 读进来

    /// 收到的消息只按名字取字段，顺序无所谓，用系统的解析器就行。
    public static func parse(_ data: Data) -> JSON? {
        guard let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return convert(any)
    }

    public static func parse(_ text: String) -> JSON? { parse(Data(text.utf8)) }

    private static func convert(_ any: Any) -> JSON {
        switch any {
        case let d as [String: Any]:
            return .object(d.keys.sorted().map { Field($0, convert(d[$0]!)) })
        case let a as [Any]:
            return .array(a.map(convert))
        case let s as String:
            return .string(s)
        case let n as NSNumber:
            return isBool(n) ? .bool(n.boolValue) : .number(n.doubleValue)
        default:
            return .null
        }
    }

    private static func isBool(_ n: NSNumber) -> Bool {
        // 布尔值在两个平台上的底层类型都是 "c" 或 "B"，数字不会是。
        let t = String(cString: n.objCType)
        return t == "c" || t == "B"
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral v: String) { self = .string(v) }
    public init(booleanLiteral v: Bool) { self = .bool(v) }
    public init(integerLiteral v: Int) { self = .number(Double(v)) }
    public init(floatLiteral v: Double) { self = .number(v) }
    public init(arrayLiteral v: JSON...) { self = .array(v) }
    public init(dictionaryLiteral v: (String, JSON)...) { self = .object(v.map { Field($0.0, $0.1) }) }
    public init(nilLiteral: ()) { self = .null }
}
