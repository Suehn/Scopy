#!/usr/bin/env python3
"""Unit tests for scripts/lint/structure.py."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lint"))
import structure


class StructureLintTests(unittest.TestCase):
    def test_detects_privacy_log_and_fortesting_outside_debug(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Scopy").mkdir()
            (root / "ScopyUISupport").mkdir()
            (root / "Scopy/Sample.swift").write_text(
                'import Foundation\n'
                'func bad(_ error: Error) {\n'
                '    ScopyLog.ui.error("Fail: \\(error.localizedDescription, privacy: .public)")\n'
                '    print("leak")\n'
                '}\n'
                'func leakedForTesting() {}\n'
                '#if DEBUG\n'
                'func okForTesting() {}\n'
                '#endif\n'
            )
            privacy = structure.check_privacy_logs(root)
            self.assertEqual(len(privacy), 2)
            ft = structure.check_fortesting_outside_debug(root)
            self.assertEqual(len(ft), 1)
            self.assertIn("leakedForTesting", ft[0]["detail"])

    def test_clipboard_tests_reject_shared_or_colliding_destinations(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ScopyTests").mkdir()
            (root / "ScopyTests/AppStateTests.swift").write_text(
                'let copied = NSPasteboard.general.string(forType: .string)\n'
                'state.copyStartupDiagnostics(to: .general)\n'
                'let service = ClipboardServiceFactory.create(monitorPasteboardName: nil)\n'
                'let first = NSPasteboard.withUniqueName()\n'
                'let second = makeTestPasteboard()\n'
                'state.copyStartupDiagnostics(to: stack.pasteboard)\n'
            )
            self.assertEqual(
                [f["path"] for f in structure.check_test_pasteboard(root)],
                [f"ScopyTests/AppStateTests.swift:{i}" for i in (1, 2, 3, 4)],
            )

    def test_detects_zero_assertion_test(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ScopyTests").mkdir()
            (root / "ScopyTests/SampleTests.swift").write_text(
                'import XCTest\n'
                'final class SampleTests: XCTestCase {\n'
                '    func testUnbalancedInput() {\n'
                '        XCTAssertNotNil(render("{"))\n'
                '    }\n'
                '    func testNoAssertions() {\n'
                '        monitor.startMonitoring() // should not crash\n'
                '        monitor.stopMonitoring()\n'
                '    }\n'
                '    func testWithAssertion() {\n'
                '        guard let bytes = image.tiffRepresentation else { return }\n'
                '        XCTAssertFalse(bytes.isEmpty)\n'
                '    }\n'
                '}\n'
            )
            findings = structure.check_zero_assertion_tests(root)
            self.assertEqual([f["rule"] for f in findings], ["zero-assertion-test", "silent-test-return"])
            self.assertIn("testNoAssertions", findings[0]["detail"])

    def test_module_partition_passes_on_repo(self):
        findings = structure.check_module_partition(structure.ROOT)
        self.assertEqual(findings, [])


if __name__ == "__main__":
    unittest.main()
