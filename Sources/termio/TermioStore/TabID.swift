import Foundation

/// The printed form of a tab's id: a TypeID (github.com/jetify-com/typeid),
/// `tab_` plus the row UUID's 128 bits in lowercase Crockford base32. The UUID
/// itself never changes; only how a person or an agent sees it does. termiod's
/// Rust CLI prints the same form, so the two must agree on every vector in
/// `TabIDTests`.
enum TabID {
    static let prefix = "tab_"

    /// 26 characters carry 130 bits; the 128-bit value is left-padded with two
    /// zero bits, which is why a valid first character is never above `7`.
    static let suffixLength = 26

    private static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    private static let values: [Character: UInt8] = Dictionary(
        uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, UInt8($0.offset)) })

    static func encode(_ id: UUID) -> String {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        // Bit `p` of the padded 130-bit number, most significant first.
        func bit(_ position: Int) -> UInt8 {
            let index = position - 2
            guard index >= 0 else { return 0 }
            return (bytes[index / 8] >> (7 - UInt8(index % 8))) & 1
        }
        var suffix = ""
        suffix.reserveCapacity(suffixLength)
        for character in 0 ..< suffixLength {
            var value: UInt8 = 0
            for offset in 0 ..< 5 {
                value = (value << 1) | bit(character * 5 + offset)
            }
            suffix.append(alphabet[Int(value)])
        }
        return prefix + suffix
    }

    /// The UUID a full `tab_…` id names, or nil for anything else: a missing
    /// prefix, a wrong length, a character outside the alphabet, or a first
    /// character above `7` (a value wider than 128 bits). Case is ignored.
    static func decode(_ string: String) -> UUID? {
        let lowered = string.lowercased()
        guard lowered.hasPrefix(prefix) else { return nil }
        let characters = Array(lowered.dropFirst(prefix.count))
        guard characters.count == suffixLength else { return nil }
        var digits: [UInt8] = []
        digits.reserveCapacity(suffixLength)
        for character in characters {
            guard let value = values[character] else { return nil }
            digits.append(value)
        }
        guard digits[0] <= 7 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        for position in 2 ..< suffixLength * 5 {
            let digit = digits[position / 5]
            let bit = (digit >> (4 - UInt8(position % 5))) & 1
            let index = position - 2
            bytes[index / 8] |= bit << (7 - UInt8(index % 8))
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
