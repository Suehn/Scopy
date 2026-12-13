import importlib.util
import fcntl
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("scopy_e2e_run", Path(__file__).with_name("run.py"))
harness = importlib.util.module_from_spec(spec)
spec.loader.exec_module(harness)


class HarnessSafetyTests(unittest.TestCase):
    def test_history_identity_is_unique_per_row_not_per_inherited_control(self):
        first = "41A0C345-79B3-4901-B4E2-E2E859BD0862"
        second = "64FD2822-3253-49A0-A3D7-0CDAA37E7551"
        image_row = {"role": "AXRow", "children": [{"role": "AXCell", "children": [
            {"role": "AXButton", "id": "History.Item." + first, "description": "Optimize image"},
            {"role": "AXButton", "id": "History.Item." + first, "description": "8 KB"},
            {"role": "AXImage", "id": "History.Item.Thumbnail"}]}]}
        text_row = {"role": "AXRow", "children": [
            {"role": "AXButton", "id": "History.Item." + second}]}
        listing = {"role": "AXOutline", "id": "History.List", "children": [image_row, text_row]}
        observation = {"tree": {"children": [listing]}}
        self.assertEqual(harness.item_ids(observation), [first, second])
        listing["children"].reverse()
        self.assertEqual(harness.item_ids(observation), [second, first])
        listing["children"].append(image_row)
        with self.assertRaisesRegex(AssertionError, "duplicate history rows"):
            harness.item_ids(observation)
        listing["children"] = [{"role": "AXRow", "children": image_row["children"] + text_row["children"]}]
        with self.assertRaisesRegex(AssertionError, "multiple history identities"):
            harness.item_ids(observation)
        self.assertEqual(harness.item_ids({"tree": {"children": []}}), [])

    def test_ui_comparison_keeps_order_selection_and_geometry(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            left, right = root / "baseline", root / "candidate"
            report = {"observations": [{"name": "settled", "file": "ax.json"}]}
            for path, ids, age in ((left, ["a1", "a2"], 2), (right, ["b1", "b2"], 5)):
                path.mkdir()
                harness.save(path / "db-final.json", {"items": [
                    {"id": ids[0], "content_hash": "alpha"}, {"id": ids[1], "content_hash": "beta"}]})
                harness.save(path / "ax.json", {"tree": {"children": [
                    {"id": "History.Item." + ids[0], "role": "AXButton", "value": "selected",
                     "description": f"Alpha, {age} sec. ago", "position": [24, 120], "size": [431, 31]},
                    {"id": "History.Item." + ids[1], "role": "AXButton", "value": "unselected",
                     "description": f"Beta, {age} sec. ago", "position": [24, 163], "size": [431, 31]}]},
                    "windows": [{"kCGWindowNumber": 111 if path == left else 222, "kCGWindowLayer": 25,
                                 "kCGWindowBounds": {"X": 0, "Y": 37, "Width": 480, "Height": 640}}]})
            self.assertTrue(harness.compare_ui(left, right, report, report)["stable_ui_checkpoints_equal"])
            original = json.loads((right / "ax.json").read_text())
            for mutation in ("order", "selection", "geometry"):
                changed = json.loads(json.dumps(original))
                if mutation == "order":
                    changed["tree"]["children"].reverse()
                elif mutation == "selection":
                    changed["tree"]["children"][0]["value"] = "unselected"
                else:
                    changed["tree"]["children"][0]["size"][1] += 1
                harness.save(right / "ax.json", changed)
                with self.assertRaises(AssertionError):
                    harness.compare_ui(left, right, report, report)

    def test_seed_refuses_active_writer_and_copies_external_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            seed = root / "seed"
            seed.mkdir()
            lock_path = seed / ".scopy-writer.lock"
            lock_path.touch()
            with sqlite3.connect(seed / "clipboard.db") as connection:
                connection.execute("CREATE TABLE clipboard_items (storage_ref TEXT)")
                connection.execute("INSERT INTO clipboard_items VALUES ('content/one.bin')")
            for name in ("content/one.bin", "ingest/one.envelope.json", "thumbnails/one.png"):
                path = seed / name
                path.parent.mkdir(exist_ok=True)
                path.write_bytes(name.encode())
            with lock_path.open("rb") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(BlockingIOError):
                    harness.clone_seed(seed, root / "blocked")
            self.assertFalse((root / "blocked").exists())
            manifest = harness.clone_seed(seed, root / "copy")
            self.assertIn("content/one.bin", manifest)
            self.assertIn("ingest/one.envelope.json", manifest)
            self.assertEqual((root / "copy/thumbnails/one.png").read_bytes(), b"thumbnails/one.png")

    def test_seed_rejects_references_that_escape_the_copied_root(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            seed = root / "seed"
            seed.mkdir()
            (seed / ".scopy-writer.lock").touch()
            with sqlite3.connect(seed / "clipboard.db") as connection:
                connection.execute("CREATE TABLE clipboard_items (storage_ref TEXT)")
            for reference in (str(seed / "content/legacy.bin"), "../outside.bin"):
                with sqlite3.connect(seed / "clipboard.db") as connection:
                    connection.execute("DELETE FROM clipboard_items")
                    connection.execute("INSERT INTO clipboard_items VALUES (?)", (reference,))
                with self.assertRaises(AssertionError):
                    harness.clone_seed(seed, root / "copy")
                self.assertFalse((root / "copy").exists())

    def test_comparison_preserves_order_content_and_receipt_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            left, right = root / "baseline", root / "candidate"
            left.mkdir()
            right.mkdir()
            def snapshot(ids):
                return {"items": [
                    {"id": ids[0], "content_hash": "alpha", "created_at": 10, "last_used_at": 12, "use_count": 1},
                    {"id": ids[1], "content_hash": "beta", "created_at": 11, "last_used_at": 11, "use_count": 1}],
                    "receipts": [{"item_id": ids[0]}], "meta": [{"mutation_seq": 2}]}
            a, b = snapshot(["a1", "a2"]), snapshot(["b1", "b2"])
            harness.save(left / "db-final.json", a)
            harness.save(right / "db-final.json", b)
            self.assertTrue(harness.compare(left, right)["database_semantics_equal"])
            b["items"].reverse()
            harness.save(right / "db-final.json", b)
            with self.assertRaises(AssertionError):
                harness.compare(left, right)
            b = snapshot(["b1", "b2"])
            b["items"][0]["use_count"] = 2
            harness.save(right / "db-final.json", b)
            with self.assertRaises(AssertionError):
                harness.compare(left, right)
            b = snapshot(["b1", "b2"])
            b["receipts"][0]["item_id"] = "b2"
            harness.save(right / "db-final.json", b)
            with self.assertRaises(AssertionError):
                harness.compare(left, right)

    def test_wait_for_fails_fast_on_bridge_observation_bound(self):
        import subprocess
        calls = 0
        def overflowing_probe():
            nonlocal calls
            calls += 1
            raise subprocess.CalledProcessError(2, ["bridge", "ax", "123"])
        with self.assertRaises(harness.ObservationBoundExceeded):
            harness.wait_for(overflowing_probe, "bounded tree", timeout=10)
        self.assertEqual(calls, 1)

    def test_stage_app_bundle_reuses_sha_cache(self):
        import plistlib
        from unittest import mock
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Src.app"
            (source / "Contents/MacOS").mkdir(parents=True)
            (source / "Contents/MacOS/Scopy").write_bytes(b"fake-binary-bytes")
            (source / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "com.scopy.app",
                "CFBundleShortVersionString": "0.86.0",
                "CFBundleVersion": "767",
            }))
            cache = root / "cache"
            with mock.patch.object(harness, "run", return_value="") as run_mock:
                app1, orig_id1, _, _, hit1 = harness.stage_app_bundle(source, root / "a/Scopy.app", "com.scopy.e2e.abc", cache_dir=cache)
                app2, orig_id2, _, _, hit2 = harness.stage_app_bundle(source, root / "b/Scopy.app", "com.scopy.e2e.abc", cache_dir=cache)
            self.assertFalse(hit1)
            self.assertTrue(hit2)
            self.assertEqual(app1, app2)
            self.assertEqual(orig_id1, "com.scopy.app")
            self.assertEqual(orig_id2, "com.scopy.app")
            self.assertEqual(run_mock.call_count, 1)


if __name__ == "__main__":
    unittest.main()
