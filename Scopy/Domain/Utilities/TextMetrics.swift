import Foundation

public enum TextMetrics {
    /// Displayed word count: each CJK character counts once; Latin letters and digits count per word, not per letter.
    public static func displayWordUnitCount(for text: String) -> Int {
        displayWordUnitCountAndLineCount(for: text).wordUnitCount
    }

    /// Returns a compact summary for UI display while scanning the string only once.
    ///
    /// Each newline scalar counts separately, including both halves of CRLF,
    /// matching `text.components(separatedBy: .newlines).count`.
    public static func displayWordUnitCountAndLineCount(for text: String) -> (wordUnitCount: Int, lineCount: Int) {
        var wordUnitCount = 0
        var inWord = false
        var newlineSeparators = 0

        for scalar in text.unicodeScalars {
            // Letters and digits exhaust Alphabetic and Numeric_Type in ASCII.
            // Reserve Unicode property lookups for the remaining non-ASCII scalars.
            switch scalar.value {
            case 48...57, 65...90, 97...122:
                inWord = true
                continue
            case 0x27, 0x2019: // Straight and curly apostrophes preserve the current word.
                continue
            case 0x0A...0x0D, 0x85, 0x2028, 0x2029:
                newlineSeparators += 1
            case 0...0x7F:
                break
            default:
                if isCJKWordUnit(scalar) {
                    wordUnitCount += inWord ? 2 : 1
                    inWord = false
                    continue
                }
                let properties = scalar.properties
                if properties.isAlphabetic || properties.numericType != nil {
                    inWord = true
                    continue
                }
                if inWord, properties.generalCategory == .nonspacingMark { continue }
            }

            if inWord {
                wordUnitCount += 1
                inWord = false
            }
        }

        if inWord {
            wordUnitCount += 1
        }

        return (wordUnitCount, newlineSeparators + 1)
    }

    private static func isCJKWordUnit(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        // Han
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2A6DF,
             0x2A700...0x2B73F,
             0x2B740...0x2B81F,
             0x2B820...0x2CEAF,
             0x2F800...0x2FA1F:
            return true
        // Hiragana, Katakana
        case 0x3040...0x309F,
             0x30A0...0x30FF,
             0x31F0...0x31FF:
            return true
        // Hangul (Jamo + Syllables)
        case 0x1100...0x11FF,
             0x3130...0x318F,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }
}
