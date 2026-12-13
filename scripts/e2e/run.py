#!/usr/bin/env python3
"""Drive sequential production Scopy bundles with private state and asserted observations."""
from __future__ import annotations

import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import subprocess
import time
import traceback
import uuid

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / "scripts/e2e/build"


def run(*args, **kwargs):
    kwargs.setdefault("timeout", 30)
    return subprocess.check_output([str(arg) for arg in args], text=True, **kwargs).strip()


def bridge(*args, **kwargs):
    return json.loads(run(TOOLS / "bridge", *args, **kwargs))


def save(path: Path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def digest(path: Path):
    h = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def tree_files(root: Path):
    result = {}
    for path in sorted(root.rglob("*")):
        if path.is_file() and not path.is_symlink():
            try:
                result[str(path.relative_to(root))] = {"size": path.stat().st_size, "sha256": digest(path)}
            except FileNotFoundError:
                result[str(path.relative_to(root))] = {"vanished_during_observation": True}
    return result


class ObservationTimeout(AssertionError):
    """A required postcondition was not observed; this alone is not a product regression."""


class ObservationBoundExceeded(RuntimeError):
    """The Accessibility tree exceeded bridge.swift's structural bound (exit 2); fail fast."""


def stage_app_bundle(source_app: Path, destination: Path, domain: str, cache_dir: Path | None = None):
    """Stage an isolated copy of source_app with domain identity, caching by (binary SHA, domain)."""
    original_hash = digest(source_app / "Contents/MacOS/Scopy")
    info_template = plistlib.loads((source_app / "Contents/Info.plist").read_bytes())
    original_id = info_template["CFBundleIdentifier"]
    if cache_dir is not None:
        cache_key = hashlib.sha256(f"{original_hash}:{domain}".encode()).hexdigest()[:24]
        cached_app = cache_dir / f"Scopy-{cache_key}.app"
        marker = cache_dir / f"Scopy-{cache_key}.ready"
        if cached_app.is_dir() and marker.is_file():
            info = plistlib.loads((cached_app / "Contents/Info.plist").read_bytes())
            return cached_app, original_id, original_hash, info, True
        cache_dir.mkdir(parents=True, exist_ok=True)
        tmp_app = cache_dir / f".staging-{uuid.uuid4().hex}.app"
        shutil.copytree(source_app, tmp_app, symlinks=True)
        info_path = tmp_app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info.update(CFBundleIdentifier=domain, SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
        info_path.write_bytes(plistlib.dumps(info))
        run("/usr/bin/codesign", "--force", "--sign", "-", tmp_app, stderr=subprocess.DEVNULL)
        if cached_app.exists():
            shutil.rmtree(tmp_app)
        else:
            tmp_app.rename(cached_app)
            marker.write_text(original_hash + "\n")
        return cached_app, original_id, original_hash, info, False
    shutil.copytree(source_app, destination, symlinks=True)
    info_path = destination / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    info.update(CFBundleIdentifier=domain, SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
    info_path.write_bytes(plistlib.dumps(info))
    run("/usr/bin/codesign", "--force", "--sign", "-", destination, stderr=subprocess.DEVNULL)
    return destination, original_id, original_hash, info, False


def wait_for(probe, description, timeout=20):
    deadline = time.monotonic() + timeout
    error = None
    while time.monotonic() < deadline:
        try:
            result = probe()
            if result:
                return result
        except subprocess.CalledProcessError as caught:
            if caught.returncode == 2:
                raise ObservationBoundExceeded(f"Fatal bridge observation bound exceeded while waiting for {description}") from caught
            error = str(caught)
        except (sqlite3.Error, subprocess.TimeoutExpired, FileNotFoundError) as caught:
            error = str(caught)
        time.sleep(0.05)
    raise ObservationTimeout(f"Timed out: {description}; last error: {error}")


def walk(node):
    yield node
    for child in node.get("children", []):
        yield from walk(child)


def find(observation, identifier, role=None):
    return next((node for node in walk(observation["tree"]) if node.get("id") == identifier
                 and (role is None or node.get("role") == role)), None)


def item_ids(observation):
    history_list = find(observation, "History.List", "AXOutline")
    if history_list is None:
        return []
    result = []
    for row in history_list.get("children", []):
        if row.get("role") != "AXRow":
            continue
        identities = set()
        for node in walk(row):
            identifier = node.get("id", "")
            if identifier.startswith("History.Item."):
                value = identifier.removeprefix("History.Item.")
                try:
                    uuid.UUID(value)
                except ValueError:
                    continue
                identities.add(value)
        # SwiftUI may propagate a row's identifier to its auxiliary buttons.
        # Repetition within one AXRow is not a second displayed history row.
        assert len(identities) <= 1, "One Accessibility row exposed multiple history identities"
        if identities:
            result.append(identities.pop())
    assert len(result) == len(set(result)), "Accessibility exposed duplicate history rows"
    return result


def rows(database):
    with sqlite3.connect(f"file:{database}?mode=ro", uri=True) as connection:
        connection.row_factory = sqlite3.Row
        return [dict(row) for row in connection.execute(
            "SELECT * FROM clipboard_items ORDER BY is_pinned DESC,last_used_at DESC,id ASC")]


def db_snapshot(database):
    data = rows(database)
    for row in data:
        raw = row.pop("raw_data", None)
        row["raw_data_bytes"] = len(raw) if raw is not None else None
        row["raw_data_sha256"] = hashlib.sha256(raw).hexdigest() if raw is not None else None
        text = row.pop("plain_text", None)
        row["plain_text_bytes"] = len(text.encode()) if text is not None else None
        row["plain_text_sha256"] = hashlib.sha256(text.encode()).hexdigest() if text is not None else None
        row["plain_text_prefix"] = text[:160] if text is not None else None
    with sqlite3.connect(f"file:{database}?mode=ro", uri=True) as connection:
        connection.row_factory = sqlite3.Row
        receipts = [dict(row) for row in connection.execute("SELECT * FROM ingest_receipts ORDER BY committed_at,ingest_id")]
        meta = [dict(row) for row in connection.execute("SELECT * FROM scopy_meta")]
        integrity = connection.execute("PRAGMA integrity_check").fetchall()
        assert [tuple(row) for row in integrity] == [("ok",)], integrity
    return {"items": data, "receipts": receipts, "meta": meta}


def clone_seed(source: Path, destination: Path):
    """Copy the whole offline root under Scopy's own exclusive writer lock."""
    assert source.is_dir() and (source / ".scopy-writer.lock").is_file(), "Seed must be a stopped Scopy storage root"
    assert not any(p.is_symlink() for p in source.rglob("*")), "Seed may not link to user payloads"
    with (source / ".scopy-writer.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        shutil.copytree(source, destination)
    try:
        # Read the copy: even a read-only SQLite connection can create a missing SHM sidecar.
        with sqlite3.connect(f"file:{destination / 'clipboard.db'}?mode=ro", uri=True) as connection:
            for (reference,) in connection.execute("SELECT storage_ref FROM clipboard_items WHERE storage_ref IS NOT NULL"):
                owned = Path(reference)
                assert not owned.is_absolute(), "Seed has absolute storage_ref values; prepare a self-contained root with relative references"
                assert (destination / owned).resolve().is_relative_to(destination.resolve()), "Seed storage_ref escapes its owned root"
    except Exception:
        shutil.rmtree(destination)  # This function just created the refused copy.
        raise
    # The complete root includes payloads, pending ingest, thumbnails and search caches.
    return tree_files(destination)


class Session:
    def __init__(self, app: Path, output: Path, domain: str, seed: Path | None, stage_cache: Path | None = None):
        self.output, self.domain = output, domain
        output.mkdir()
        driver = output / "driver"
        driver.mkdir()
        driver_files = {}
        for name in ("run.py", "interactions.py", "export.py", "bridge.swift", "build-tools.sh"):
            source = ROOT / "scripts/e2e" / name
            if source.is_file():
                shutil.copyfile(source, driver / name)
                driver_files[name] = digest(driver / name)
        save(driver / "manifest.json", {"source_sha256": driver_files,
             "helper_sha256": {path.name: digest(path) for path in TOOLS.iterdir() if path.is_file()}})
        self.storage = output / "storage"
        if seed:
            save(output / "seed.json", clone_seed(seed, self.storage))
        else:
            self.storage.mkdir()
            save(output / "seed.json", {})
        self.home = output / "home"
        self.home.mkdir()
        self.app, original_id, original_hash, info, cache_hit = stage_app_bundle(
            app, output / "Scopy.app", domain, cache_dir=stage_cache
        )
        self.pb = "ScopyE2E." + domain.removeprefix("com.scopy.e2e.")
        actual = bridge("environment")
        protected = [Path.home() / "Library/Application Support/Scopy",
                     Path.home() / "Library/Caches/Scopy", Path("/Applications/Scopy.app"),
                     Path(actual["temporary"]) / "Scopy",
                     Path.home() / f"Library/Preferences/{original_id}.plist"]
        profile = "(version 1)\n(allow default)\n" + "".join(
            f"(deny file-write* (subpath {json.dumps(str(path))}))\n" for path in protected)
        self.profile = output / "protect-user.sb"
        self.profile.write_text(profile)
        # USE_MOCK_SERVICE=0 keeps a baseline build older than the mock removal on the real backend under --uitesting.
        self.env = dict(os.environ, CFFIXED_USER_HOME=str(self.home), USE_MOCK_SERVICE="0",
                        SCOPY_SERVICE_DB_PATH=str(self.storage / "clipboard.db"),
                        SCOPY_SERVICE_MONITOR_PASTEBOARD=self.pb, SCOPY_SERVICE_MONITOR_INTERVAL_MS="100",
                        SCOPY_PROFILE_OPEN_PANEL="1", SCOPY_SCROLL_PROFILE="1", SCOPY_PROFILE_ACCESSIBILITY="1",
                        SCOPY_PROFILE_DURATION_SEC="900", SCOPY_PROFILE_OUTPUT=str(output / "profile.json"))
        isolated = bridge("environment", env=self.env)
        for key in ("support", "cache"):
            assert all(Path(path).is_relative_to(self.home) for path in isolated[key]), isolated
        assert isolated["accessibility_trusted"], "Accessibility access is required"
        prefs = {"AppleLanguages": ["en"], "AppleLocale": "en_US", "SUEnableAutomaticChecks": False,
                 "SUAutomaticallyUpdate": False, "ScopySettings": {
                     "clipboardPollingIntervalMs": 100, "hotkeyKeyCode": 111, "hotkeyModifiers": 6912,
                     "linkEnrichmentEnabled": False, "siteIconsEnabled": False,
                     "pngquantCopyImageEnabled": False, "pngquantMarkdownExportEnabled": False}}
        save(output / "defaults-input.json", prefs)
        assert not bridge("defaults", domain, "read"), "Refuse to replace an existing test defaults domain"
        bridge("defaults", domain, "write", output / "defaults-input.json")
        save(output / "manifest.json", {"source_app": str(app), "source_binary_sha256": original_hash,
             "staged_binary_sha256": digest(self.app / "Contents/MacOS/Scopy"), "bundle_id": domain,
             "source_bundle_id": original_id, "isolation": isolated, "protected_paths": list(map(str, protected)),
             "source_version": info.get("CFBundleShortVersionString"), "source_build": info.get("CFBundleVersion"),
             "stage_cache_hit": cache_hit,
             "staging_changes": ["test bundle identity", "automatic updater disabled", "ad-hoc code signature"]})
        self.process = None
        self.log = None
        self.observations = []
        self.launches = 0

    @property
    def database(self):
        return self.storage / "clipboard.db"

    def start(self, arguments=(), on_launch=None, *, focus_window=True, observe_initial=True):
        self.launches += 1
        save(self.output / f"launch-{self.launches}.json", {"arguments": list(arguments),
             "storage_root": str(self.storage), "monitor_pasteboard": self.pb,
             "export_pasteboard": self.env.get("SCOPY_EXPORT_PASTEBOARD_NAME"),
             "export_fixture": self.env.get("SCOPY_UITEST_AUTO_EXPORT_MARKDOWN_PATH"),
             "export_resolution": self.env.get("SCOPY_UITEST_MARKDOWN_EXPORT_RESOLUTION")})
        run(TOOLS / "warp", 1400, 40)
        self.log = (self.output / f"app-{self.launches}.log").open("w")
        self.process = subprocess.Popen(["/usr/bin/sandbox-exec", "-f", str(self.profile),
            str(self.app / "Contents/MacOS/Scopy"), *arguments, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"],
            env=self.env, stdout=self.log, stderr=subprocess.STDOUT)
        if on_launch is not None:
            on_launch(self.process)
        wait_for(lambda: bridge("activate", self.process.pid, stderr=subprocess.DEVNULL)["pid"] == self.process.pid,
                 "test app activation before the automatic panel opens")
        if not focus_window:
            return
        def panel():
            assert self.process.poll() is None, f"App exited: {self.process.returncode}"
            return find(bridge("ax", self.process.pid), "History.SearchField", "AXTextField")
        field = wait_for(panel, "real history search field")
        x, y = field["position"]
        width, height = field["size"]
        assert width > 0 and height > 0, "Cannot focus an offscreen search field"
        # The bridge verifies the actual AX hit owner; window rectangles alone can
        # report an unrelated transparent system overlay as covering the app.
        bridge("click", self.process.pid, x + min(40, width / 2), y + height / 2)
        wait_for(lambda: (panel() or {}).get("focused") is True, "search field owns startup focus")
        if observe_initial:
            self.observe(f"launch-{self.launches}")

    def focus_panel(self):
        if bridge("foreground")["pid"] != self.process.pid:
            wait_for(lambda: bridge("activate", self.process.pid)["pid"] == self.process.pid,
                     "isolated app foreground")
        if not find(bridge("ax", self.process.pid), "History.SearchField"):
            run(TOOLS / "statusclick", self.process.pid)
        wait_for(lambda: find(bridge("ax", self.process.pid), "History.SearchField"), "focused history panel")

    def observe(self, name):
        result = bridge("ax", self.process.pid)
        filename = f"ax-{len(self.observations):03d}-{name}.json"
        save(self.output / filename, result)
        self.observations.append({"name": name, "file": filename, "item_ids": item_ids(result), "windows": result["windows"]})
        return result

    def capture(self, name, text, wait=True):
        return self.capture_representations(name, {"public.utf8-plain-text": text.encode()}, text, wait)

    def capture_representations(self, name, representations, expected_text=None, wait=True):
        fixture = self.output / f"fixture-{name}.json"
        save(fixture, {key: base64.b64encode(value).decode() for key, value in representations.items()})
        before = len(rows(self.database))
        self.focus_panel()
        assert bridge("foreground")["pid"] == self.process.pid, "Capture source app changed"
        previous_ids = {row["id"] for row in rows(self.database)}
        started = time.time()
        bridge("pasteboard", self.pb, "write", fixture)
        if wait:
            wait_for(lambda: len(rows(self.database)) == before + 1, f"capture {name}", timeout=45)
            current = rows(self.database)
            match = [row for row in current if row["id"] not in previous_ids]
            assert len(match) == 1, f"Capture text changed or duplicated: {name}"
            assert match[0]["app_bundle_id"] == self.domain, "Capture source differs from the isolated app"
            if expected_text is not None:
                assert match[0]["plain_text"] == expected_text, f"Capture text changed: {name}"
            assert started - 1 <= match[0]["created_at"] <= time.time() + 1
            wait_for(lambda: match[0]["id"] in item_ids(bridge("ax", self.process.pid)), f"UI published {name}")
            self.observe("capture-" + name)
        return started

    def quit(self):
        bridge("quit", self.process.pid)
        self.process.wait(timeout=40)
        assert self.process.returncode == 0, f"Quit returned {self.process.returncode}"
        self.log.close()
        self.process = None

    def force_kill(self):
        """Simulate sudden process death (SIGKILL) to verify D1 crash-restart replay."""
        self.process.kill()
        self.process.wait(timeout=10)
        self.log.close()
        self.process = None

    def close(self):
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        if self.log is not None:
            self.log.close()
        save(self.output / "defaults-final.json", bridge("defaults", self.domain, "read"))
        bridge("defaults", self.domain, "remove")


def large_capture_text():
    return ("Scopy E2E largedrain\n" + "Deterministic payload line 0123456789 abcdefghijklmnopqrstuvwxyz.\n" * 131072).rstrip("\n")


def lifecycle(session: Session):
    session.start()
    initial = rows(session.database)
    for name, text in [("alpha", "Scopy E2E needlealpha\nExact Unicode: 中文 café Ω 😀"),
                       ("beta", "Scopy E2E needlebeta\nSecond deterministic capture."),
                       ("markdown", "# Scopy E2E Markdown\n\n**Bold**, `code`, and $x^2$.")]:
        session.capture(name, text)
    save(session.output / "db-before-quit.json", db_snapshot(session.database))
    # Observe durable acceptance before asking AppKit to quit. A committed row also proves
    # acceptance, but does not prove an in-flight drain; record that distinction explicitly.
    large = large_capture_text()
    started = session.capture("large", large, wait=False)
    def accepted():
        pending = sorted((session.storage / "ingest").glob("*.json"))
        if pending:
            return {"kind": "pending-envelope", "files": [p.name for p in pending], "time": time.time()}
        matched = [row for row in rows(session.database) if row["plain_text"] == large]
        if matched:
            return {"kind": "already-committed", "id": matched[0]["id"], "time": time.time()}
        return None
    acceptance = wait_for(accepted, "durable capture acceptance", timeout=45)
    acceptance["capture_started"] = started
    save(session.output / "quit-acceptance.json", acceptance)
    save(session.output / "spool-at-quit.json", tree_files(session.storage / "ingest"))
    session.quit()
    after = db_snapshot(session.database)
    save(session.output / "db-after-quit.json", after)
    save(session.output / "spool-after-quit.json", tree_files(session.storage / "ingest"))
    session.start()
    wait_for(lambda: len(rows(session.database)) == len(initial) + 4, "all accepted captures after restart", timeout=45)
    current = rows(session.database)
    match = [row for row in current if row["plain_text"] == large]
    assert len(match) == 1 and match[0]["use_count"] == 1, "Restart duplicated or lost large capture"
    assert match[0]["app_bundle_id"] == session.domain, "Large capture source app changed"
    assert started - 1 <= match[0]["created_at"] <= time.time() + 1, "Large capture creation time is outside its operation window"
    wait_for(lambda: match[0]["id"] in item_ids(bridge("ax", session.process.pid)), "restarted UI shows large capture")
    session.observe("restarted")
    session.quit()
    final = db_snapshot(session.database)
    save(session.output / "db-final.json", final)
    save(session.output / "storage-final.json", tree_files(session.storage))
    assert not list((session.storage / "ingest").glob("*.json")), "Pending envelopes remain after restart"
    for row in final["items"]:
        if row["storage_ref"]:
            assert (session.storage / "content" / row["storage_ref"]).is_file(), "Missing external payload"
    return {"status": "passed", "scenario": "capture-quit-restart", "items": len(final["items"]),
            "quit_acceptance": acceptance["kind"], "large_payload_bytes": len(large.encode()),
            "items_committed_at_exit": len(after["items"]),
            "pending_envelopes_at_exit": sum(name.endswith(".envelope.json") for name in
                json.loads((session.output / "spool-after-quit.json").read_text())),
            "observations": session.observations}


def crash_kill9(session: Session):
    """Verify D1 process-crash consistency: kill -9 immediately after durable capture acceptance, then restart."""
    session.start()
    initial = rows(session.database)
    for name, text in [("alpha", "Scopy E2E crashalpha\nUnicode: 中文 café Ω"),
                       ("beta", "Scopy E2E crashbeta\nSecond pre-crash capture.")]:
        session.capture(name, text)
    save(session.output / "db-before-kill.json", db_snapshot(session.database))
    large = large_capture_text()
    started = session.capture("large-crash", large, wait=False)
    def accepted():
        pending = sorted((session.storage / "ingest").glob("*.envelope.json"))
        if pending:
            return {"kind": "pending-envelope", "files": [p.name for p in pending], "time": time.time()}
        matched = [row for row in rows(session.database) if row["plain_text"] == large]
        if matched:
            return {"kind": "already-committed", "id": matched[0]["id"], "time": time.time()}
        return None
    acceptance = wait_for(accepted, "durable capture acceptance before SIGKILL", timeout=45)
    acceptance["capture_started"] = started
    save(session.output / "kill-acceptance.json", acceptance)
    save(session.output / "spool-at-kill.json", tree_files(session.storage / "ingest"))
    session.force_kill()
    after_kill = db_snapshot(session.database)
    save(session.output / "db-after-kill.json", after_kill)
    save(session.output / "spool-after-kill.json", tree_files(session.storage / "ingest"))
    session.start()
    wait_for(lambda: len(rows(session.database)) == len(initial) + 3, "exact-once recovery after SIGKILL restart", timeout=45)
    current = rows(session.database)
    match = [row for row in current if row["plain_text"] == large]
    assert len(match) == 1 and match[0]["use_count"] == 1, "SIGKILL restart lost or duplicated large capture"
    wait_for(lambda: match[0]["id"] in item_ids(bridge("ax", session.process.pid)), "restarted UI shows recovered capture")
    session.observe("crash-restarted")
    session.quit()
    final = db_snapshot(session.database)
    save(session.output / "db-final.json", final)
    save(session.output / "storage-final.json", tree_files(session.storage))
    assert not list((session.storage / "ingest").glob("*.envelope.json")), "Pending envelopes remain after crash replay"
    for row in final["items"]:
        if row["storage_ref"]:
            assert (session.storage / "content" / row["storage_ref"]).is_file(), "Missing external payload after crash replay"
    return {"status": "passed", "scenario": "crash-kill9", "items": len(final["items"]),
            "kill_acceptance": acceptance["kind"], "large_payload_bytes": len(large.encode()),
            "items_committed_at_kill": len(after_kill["items"]),
            "observations": session.observations}


def observed_identities(path):
    identities = {}
    for snapshot in sorted(path.glob("db-*.json")):
        for item in json.loads(snapshot.read_text())["items"]:
            previous = identities.setdefault(item["id"], item["content_hash"])
            assert previous == item["content_hash"], "An observed identity changed content"
    return identities


def compare(left: Path, right: Path, snapshot="db-final.json", prefix="normalized"):
    def normalized(path):
        contents = json.loads((path / snapshot).read_text())
        items = contents["items"]
        assert len({row["id"] for row in items}) == len(items)
        assert len({row["content_hash"] for row in items}) == len(items), "Duplicate content identities"
        id_map = observed_identities(path)
        result = []
        for row in items:
            row = dict(row)
            row["id"] = id_map[row["id"]]
            # Raw observations retain both timestamps. Ordering is retained by this list;
            # each capture separately asserts its creation window before normalization.
            row.pop("created_at")
            row.pop("last_used_at")
            result.append(row)
        receipts = [id_map[row["item_id"]] for row in contents["receipts"]]
        return {"items": result, "receipt_items": receipts, "meta": contents["meta"]}
    a, b = normalized(left), normalized(right)
    save(left.parent / f"{prefix}-baseline.json", a)
    save(left.parent / f"{prefix}-candidate.json", b)
    assert a == b, "Database semantics differ; inspect normalized files and raw per-side observations"
    return {"database_semantics_equal": True, "item_count": len(a["items"])}


def compare_ui(left: Path, right: Path, left_report, right_report):
    """Compare stable UI checkpoints; retain transient menus and paging scans as raw evidence."""
    def normalized(path, report):
        identities = observed_identities(path)
        result = []
        for checkpoint in report["observations"]:
            name = checkpoint["name"]
            if name.startswith(("launch-", "menu-", "page-scroll-", "capture-page-", "blocked-", "export-running")):
                continue
            observation = json.loads((path / checkpoint["file"]).read_text())
            nodes = []
            for node in walk(observation["tree"]):
                identifier = node.get("id", "")
                is_row = identifier.startswith("History.Item.")
                if not (is_row or identifier.startswith(("History.", "HistoryItem.NoteEditor", "Settings.", "PinnedPreview."))
                        or node.get("description") == "Show image thumbnails"):
                    continue
                value = {key: node[key] for key in ("role", "id", "value", "description", "enabled", "position", "size") if key in node}
                if is_row:
                    value["id"] = "History.Item." + identities[identifier.removeprefix("History.Item.")]
                    value["selected"] = node.get("value") == "selected"
                    if "description" in value:
                        value["description"] = re.sub(
                            r", (?:(?:in )?\d+ (?:sec\.|min\.|hr\.|days?|wk\.|mo\.|yr\.)(?: ago)?|now)$",
                            ", <relative-time>", value["description"])
                nodes.append(value)
            windows = [{key: window[key] for key in ("kCGWindowBounds", "kCGWindowLayer") if key in window}
                       for window in observation["windows"]]
            result.append({"name": name, "nodes": nodes, "windows": windows})
        return result
    a, b = normalized(left, left_report), normalized(right, right_report)
    save(left.parent / "ui-normalized-baseline.json", a)
    save(left.parent / "ui-normalized-candidate.json", b)
    assert a == b, "UI values, row order, selection or geometry differ; inspect normalized and raw AX checkpoints"
    return {"stable_ui_checkpoints_equal": True, "checkpoints": len(a)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--seed", type=Path)
    parser.add_argument("--scenario", choices=["lifecycle", "crash-kill9", "interaction", "cancel-export", "live-large-recopy"], default="lifecycle")
    parser.add_argument("--checks", nargs="+", help="Run only these interaction checks; reports scoped coverage")
    args = parser.parse_args()
    if args.checks is not None:
        if args.scenario != "interaction":
            parser.error("--checks requires --scenario interaction")
        from interactions import CHECKS
        if not set(args.checks) <= set(CHECKS):
            parser.error("Unknown interaction check; choose from " + ", ".join(CHECKS))
    output = args.output.resolve()
    assert not output.exists(), "Use a fresh output directory; previous evidence is never overwritten"
    output.mkdir(parents=True)
    before = bridge("general-status")
    domain = "com.scopy.e2e." + uuid.uuid4().hex
    report = {"status": "running", "general_pasteboard_before": before, "sides": {}}
    try:
        for name, app in [("baseline", args.baseline), ("candidate", args.candidate)]:
            if app is None:
                continue
            session = Session(app.resolve(), output / name, domain, args.seed)
            try:
                if args.scenario == "interaction":
                    from interactions import interaction
                    report["sides"][name] = interaction(session, set(args.checks) if args.checks else None)
                elif args.scenario == "cancel-export":
                    from interactions import cancel_export
                    report["sides"][name] = cancel_export(session)
                elif args.scenario == "live-large-recopy":
                    from interactions import live_large_recopy
                    report["sides"][name] = live_large_recopy(session)
                elif args.scenario == "crash-kill9":
                    report["sides"][name] = crash_kill9(session)
                else:
                    report["sides"][name] = lifecycle(session)
            except Exception:
                (session.output / "failure.txt").write_text(traceback.format_exc())
                if session.process is not None and session.process.poll() is None:
                    try:
                        session.observe("failure")
                    except Exception as observation_error:
                        (session.output / "failure-observation.txt").write_text(str(observation_error))
                raise
            finally:
                session.close()
        complete = all(side["status"] in ("passed", "passed-scoped") for side in report["sides"].values())
        if args.candidate and args.scenario == "interaction":
            report["capture_comparison"] = compare(output / "baseline", output / "candidate", "db-captured.json", "captured")
        if args.candidate and complete:
            report["comparison"] = compare(output / "baseline", output / "candidate")
            report["ui_comparison"] = compare_ui(output / "baseline", output / "candidate",
                report["sides"]["baseline"], report["sides"]["candidate"])
            if args.scenario == "cancel-export":
                assert report["sides"]["baseline"]["png_sha256"] == report["sides"]["candidate"]["png_sha256"], "PNG after cancellation differs"
                report["export_comparison"] = {"byte_equal": True}
        elif args.candidate:
            report["comparison"] = {"status": "not_run", "reason": "A requested UI check was not completed"}
        report["status"] = ("passed-scoped" if args.checks else "passed") if complete else "blocked"
    except Exception as error:
        report["status"] = "failed"
        report["failure"] = str(error)
        report["failure_category"] = ("unobserved-postcondition" if isinstance(error, ObservationTimeout)
                                      else "assertion" if isinstance(error, AssertionError) else "driver-error")
        raise
    finally:
        report["general_pasteboard_after"] = bridge("general-status")
        report["general_pasteboard_unchanged"] = report["general_pasteboard_after"] == before
        if not report["general_pasteboard_unchanged"]:
            report["status"] = "invalid-general-pasteboard-changed"
        save(output / "result.json", report)
        print(json.dumps({"status": report["status"], "output": str(output)}, ensure_ascii=False))
    assert report["general_pasteboard_unchanged"], "User pasteboard changed; the run is invalid"
    assert report["status"] in ("passed", "passed-scoped"), "Not every requested check completed; inspect per-side checks.json"


if __name__ == "__main__":
    main()
