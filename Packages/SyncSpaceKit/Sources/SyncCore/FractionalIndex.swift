import Foundation

/// Fractional indexing: string keys that always leave room *between* two neighbours.
///
/// Reordering a card means writing one new key to one record: no renumbering of siblings, so two
/// people reordering different cards never conflict and a drag is a single tiny mutation.
/// Keys are base-62 fractions in ASCII order and never end in `"0"`.
/// Port of the algorithm in `backend/src/fractional.js` (both are tested against the same properties).
public enum FractionalIndex {
    public enum IndexError: Error, Equatable {
        case invalidKey(String)
        case outOfOrder(lower: String, upper: String)
    }

    private static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let base = 62
    private static let zero = UInt8(ascii: "0")

    /// A key strictly between `lower` and `upper`. `nil` means "no neighbour on that side".
    public static func between(_ lower: String?, _ upper: String?) throws -> String {
        try validate(lower)
        try validate(upper)
        if let lower, let upper, lower >= upper { throw IndexError.outOfOrder(lower: lower, upper: upper) }
        let result = midpoint(Array((lower ?? "").utf8), upper.map { Array($0.utf8) })
        return String(decoding: result, as: UTF8.self)
    }

    /// Keys for `count` items spread across an empty list (used when seeding or rebalancing).
    public static func initialKeys(count: Int) throws -> [String] {
        var keys: [String] = []
        var previous: String?
        for _ in 0..<count {
            let key = try between(previous, nil)
            keys.append(key)
            previous = key
        }
        return keys
    }

    private static func validate(_ key: String?) throws {
        guard let key else { return }
        let bytes = Array(key.utf8)
        if bytes.isEmpty || bytes.last == zero || bytes.contains(where: { !digits.contains($0) }) {
            throw IndexError.invalidKey(key)
        }
    }

    private static func digitValue(_ byte: UInt8) -> Int {
        digits.firstIndex(of: byte) ?? 0
    }

    private static func midpoint(_ a: [UInt8], _ b: [UInt8]?) -> [UInt8] {
        if let b {
            // Strip the shared prefix, then solve for the remainder.
            var n = 0
            while n < b.count && (n < a.count ? a[n] : zero) == b[n] { n += 1 }
            if n > 0 {
                return Array(b[..<n]) + midpoint(Array(a.dropFirst(n)), Array(b.dropFirst(n)))
            }
        }
        let digitA = a.first.map(digitValue) ?? 0
        let digitB = b?.first.map(digitValue) ?? base
        if digitB - digitA > 1 {
            return [digits[(digitA + digitB + 1) / 2]]
        }
        if let b, b.count > 1 {
            return [b[0]]
        }
        return [digits[digitA]] + midpoint(Array(a.dropFirst()), nil)
    }
}
