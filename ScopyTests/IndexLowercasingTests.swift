import XCTest
@testable import ScopyKit

final class IndexLowercasingTests: XCTestCase {
    /// The indexes and their queries must agree on lowercase, so every scalar has to match the library.
    func testEveryScalarLowercasesAsTheLibraryDoes() {
        var text = ""
        var growing: [Unicode.Scalar] = []
        for value in UInt32(0)...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            if scalar.properties.lowercaseMapping.utf8.count > UTF8.width(scalar) {
                growing.append(scalar)
            } else {
                text.unicodeScalars.append(scalar)
            }
        }
        XCTAssertTrue(text.lowercasedForIndex().utf8.elementsEqual(text.lowercased().utf8))
        XCTAssertFalse(growing.isEmpty)
        for scalar in growing {
            let text = "A\(scalar)中"
            XCTAssertTrue(text.lowercasedForIndex().utf8.elementsEqual(text.lowercased().utf8), "U+\(String(scalar.value, radix: 16))")
        }
    }

    func testMixedTextLowercasesAsTheLibraryDoes() {
        for text in ["", "ABC def", "剪贴板 History，ＡＢＣ 😀 ÉCOLE E\u{301} ΑΣ ДОМ \u{212A}", "İstanbul 中文 ABC"] {
            XCTAssertTrue(text.lowercasedForIndex().utf8.elementsEqual(text.lowercased().utf8), text)
        }
    }
}
