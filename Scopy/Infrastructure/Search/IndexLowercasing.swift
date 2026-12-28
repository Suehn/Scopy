import Foundation

extension String {
    /// `lowercased()`, byte for byte, for the whole-history index builds. The library maps scalar by
    /// scalar; most history text is ASCII or caseless CJK, whose bytes can be written directly.
    func lowercasedForIndex() -> String {
        var text = self
        let lowered: String? = text.withUTF8 { source in
            var grew = false
            let result = String(unsafeUninitializedCapacity: source.count) { target in
                var read = 0
                var written = 0
                while read < source.count {
                    let lead = source[read]
                    if lead < 0x80 {
                        target[written] = lead &- 65 < 26 ? lead | 0x20 : lead
                        read += 1
                        written += 1
                        continue
                    }
                    let width = lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4
                    var value = UInt32(lead) & (width == 2 ? 0x1F : width == 3 ? 0x0F : 0x07)
                    for offset in 1..<width {
                        value = value << 6 | UInt32(source[read + offset] & 0x3F)
                    }
                    if Self.isInCaselessBlock(value) {
                        for offset in 0..<width { target[written + offset] = source[read + offset] }
                        written += width
                    } else {
                        let mapped = Unicode.Scalar(value)!.properties.lowercaseMapping.utf8
                        // Three scalars (U+0130, U+023A, U+023E) lowercase to more bytes.
                        guard mapped.count <= width else {
                            grew = true
                            return 0
                        }
                        for byte in mapped {
                            target[written] = byte
                            written += 1
                        }
                    }
                    read += width
                }
                return written
            }
            return grew ? nil : result
        }
        return lowered ?? lowercased()
    }

    /// Blocks without a cased scalar: CJK and its punctuation, Hangul syllables, general
    /// punctuation, halfwidth forms and emoji.
    @inline(__always)
    private static func isInCaselessBlock(_ value: UInt32) -> Bool {
        switch value {
        case 0x2010...0x205E, 0x3000...0x9FFF, 0xAC00...0xD7FF, 0xFF00...0xFF20, 0xFF3B...0xFFFF, 0x1F000...0x1FAFF:
            return true
        default:
            return false
        }
    }
}
