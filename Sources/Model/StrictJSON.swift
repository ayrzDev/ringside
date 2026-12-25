import Foundation

/// JSON read the same way on every platform. `JSONSerialization` alone takes a
/// byte order mark, UTF-16, the last of two equal keys, and `true` or `1.0`
/// where an integer belongs; a transfer file is refused for each.
enum StrictJSON {
    static let maxDepth = 32

    static func object(_ data: Data) -> [String: Any]? {
        guard isStrict([UInt8](data)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Nil for a boolean, a fraction, or a number outside -2^53...2^53. Compared
    /// as `NSNumber`s: through a double, 2^53+1 would pass for 2^53, and `abs`
    /// traps on `Int64.min`.
    static func integer(_ value: Any?) -> Int? {
        let limit: Int64 = 1 << 53
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.compare(NSNumber(value: limit)) != .orderedDescending,
              number.compare(NSNumber(value: -limit)) != .orderedAscending,
              number.doubleValue == number.doubleValue.rounded() else { return nil }
        return Int(number.int64Value)
    }

    /// A real RFC 3339 time, not only the shape of one: `utcSeconds` asks for
    /// exactly `YYYY-MM-DDTHH:MM:SSZ`.
    static func isTime(_ text: String, utcSeconds: Bool) -> Bool {
        let tail = utcSeconds ? "Z" : #"(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})"#
        let pattern = #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"# + tail + #"\z"#
        guard text.range(of: pattern, options: .regularExpression) != nil else { return false }
        let digits = text.split { !("0"..."9").contains($0) }.compactMap { Int($0) }
        let (year, month, day) = (digits[0], digits[1], digits[2])
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...12).contains(month), (1...days[month - 1]).contains(day),
              digits[3] <= 23, digits[4] <= 59, digits[5] <= 59 else { return false }
        guard !utcSeconds, !text.hasSuffix("Z") else { return true }
        return digits[digits.count - 2] <= 23 && digits[digits.count - 1] <= 59
    }

    /// What `JSONSerialization` lets through that must not be. Syntax proper is
    /// left to it.
    private static func isStrict(_ bytes: [UInt8]) -> Bool {
        guard !bytes.starts(with: [0xEF, 0xBB, 0xBF]), !bytes.contains(0),
              String(bytes: bytes, encoding: .utf8) != nil else { return false }
        /// One entry per open container: an object's keys so far, nil for an array.
        var open: [Set<[UInt16]>?] = []
        var index = 0

        func nextSignificant(_ from: Int) -> UInt8? {
            bytes.dropFirst(from).first { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }
        }

        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"): open.append([])
            case UInt8(ascii: "["): open.append(Set<[UInt16]>?.none)
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                if open.popLast() == nil { return false }
            case UInt8(ascii: ","):
                let next = nextSignificant(index + 1)
                if next == UInt8(ascii: "}") || next == UInt8(ascii: "]") { return false }
            case UInt8(ascii: "\""):
                var end = index + 1
                while end < bytes.count, bytes[end] != UInt8(ascii: "\"") {
                    end += bytes[end] == UInt8(ascii: "\\") ? 2 : 1
                }
                guard end < bytes.count else { return false }
                if nextSignificant(end + 1) == UInt8(ascii: ":"), !open.isEmpty, open[open.count - 1] != nil {
                    // Compared decoded, so an escaped spelling is no second key.
                    let body = bytes[(index + 1)..<end]
                    let key = body.contains(UInt8(ascii: "\\"))
                        ? (try? JSONSerialization.jsonObject(with: Data(bytes[index...end]),
                                                             options: .fragmentsAllowed)) as? String
                        : String(decoding: body, as: UTF8.self)
                    // Inserted in place: a copy per key is quadratic in them.
                    guard let key, open[open.count - 1]!.insert(Array(key.utf16)).inserted else { return false }
                }
                index = end
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                let start = index
                while index + 1 < bytes.count, "0123456789+-.eE".utf8.contains(bytes[index + 1]) {
                    index += 1
                    if ".eE".utf8.contains(bytes[index]) { return false }
                }
                if bytes[start...index].elementsEqual("-0".utf8) { return false }
            default: break
            }
            if open.count > maxDepth { return false }
            index += 1
        }
        return true
    }
}
