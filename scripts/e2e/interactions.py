"""Product-facing scenarios using the Session's isolated real app."""
import base64
import json
from pathlib import Path
import re
import struct
import subprocess
import time
import zlib

from run import ROOT, TOOLS, ObservationTimeout, bridge, db_snapshot, digest, find, item_ids, large_capture_text, rows, run, save, tree_files, wait_for, walk


ALPHA = "Scopy E2E needlealpha\nExact Unicode: 中文 café Ω 😀"
BETA = "Scopy E2E needlebeta\nSecond deterministic capture."
MARKDOWN = "# Scopy E2E Markdown\n\n**Bold**, `code`, and $x^2$.\n\n| Left | Right |\n|---|---|\n| one | two |"
CHECKS = ("search_modes", "filters", "keyboard", "hotkey", "quick_slot", "pin_unpin_undo",
          "settings", "file_note", "preview", "paging", "delete_quit")


class UIControlUnavailable(RuntimeError):
    """The driver did not establish a required UI precondition; no behavior pass is implied."""


def png(width=96, height=64):
    def chunk(name, body):
        return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body) & 0xffffffff)
    pixels = b"".join(b"\x00" + b"".join(bytes((x * 2, y * 3, 120, 255)) for x in range(width)) for y in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


class Driver:
    def __init__(self, session):
        self.session = session
        self.mode_window_observations = []

    @property
    def pid(self):
        return self.session.process.pid

    def ax(self):
        return bridge("ax", self.pid)

    def key(self, code, modifiers=""):
        try:
            return bridge("key", self.pid, code, modifiers)
        except subprocess.CalledProcessError as error:
            raise UIControlUnavailable(str(error)) from error

    def press(self, identifier):
        try:
            wait_for(lambda: (find(self.ax(), identifier) or {}).get("enabled") is True,
                     "enabled AX control " + identifier)
            return bridge("ax", self.pid, "press", identifier)
        except subprocess.CalledProcessError as error:
            raise UIControlUnavailable(str(error)) from error

    def node(self, identifier):
        try:
            return wait_for(lambda: find(self.ax(), identifier), f"AX element {identifier}")
        except AssertionError as error:
            raise UIControlUnavailable(str(error)) from error

    def click(self, node, button="left"):
        x, y = node["position"]
        width, height = node["size"]
        assert width > 0 and height > 0, "Cannot click an offscreen AX element"
        target = x + min(40, width / 2), y + height / 2
        try:
            bridge("click", self.pid, *target, button)
        except subprocess.CalledProcessError as error:
            raise UIControlUnavailable(str(error)) from error

    def click_label(self, label, role=None):
        def target():
            matches = [node for node in walk(self.ax()["tree"])
                       if label in [node.get("title"), node.get("description"), node.get("value")]
                       and (role is None or node.get("role") == role) and node.get("size", [0, 0])[1] > 0]
            return matches[0] if matches else None
        try:
            self.click(wait_for(target, f"AX label {label}"))
        except AssertionError as error:
            raise UIControlUnavailable(str(error)) from error

    def panel(self):
        try:
            self.session.focus_panel()
        except (subprocess.CalledProcessError, AssertionError) as error:
            raise UIControlUnavailable(str(error)) from error

    def text(self, identifier, value, role=None):
        target = lambda: find(self.ax(), identifier, role) or {}
        wait_for(target, "editable AX control " + identifier)
        # Move the real pointer away from rows and establish the field's responder
        # before typing; an AX focus write alone leaves pending row hover active.
        self.click(target())
        bridge("ax", self.pid, "focus", identifier, *([role] if role else []))
        wait_for(lambda: target().get("focused") is True,
                 "text control owns keyboard focus")
        current = target().get("value", "")
        if current:
            self.key(0, "cmd")
            wait_for(lambda: target().get("selected_text") == current,
                     "text selected before replacement")
            self.key(51)
            wait_for(lambda: target().get("value") == "",
                     "text cleared before replacement")
        if value:
            run(TOOLS / "typekeys", 20, value)
        wait_for(lambda: target().get("value") == value, "typed text value")

    def search(self, query, expected_ids=None, name=None):
        self.panel()
        self.text("History.SearchField", query)
        if expected_ids is not None:
            wait_for(lambda: item_ids(self.ax()) == expected_ids, f"search results for {query}")
        return self.session.observe(name or ("search-" + query))

    def context(self, item_id, action):
        try:
            self.click(self.node("History.Item." + item_id), "right")
            self.node("HistoryItem.ContextMenu." + action)
            self.press("HistoryItem.ContextMenu." + action)
            wait_for(lambda: not any(node.get("role") == "AXMenu" for node in walk(self.ax()["tree"])),
                     "context action completed")
            run(TOOLS / "warp", 1400, 40)
        except (subprocess.CalledProcessError, UIControlUnavailable) as error:
            raise UIControlUnavailable(str(error)) from error

    def mode(self, label):
        self.menu("History.SearchStatusMenu", label)
        selection = self.ax()
        self.mode_window_observations.append({"mode": label,
            "panel_visible_after_selection": find(selection, "History.SearchField") is not None})
        self.panel()
        expected = label.split()[0]
        try:
            wait_for(lambda: (find(self.ax(), "History.SearchStatusMenu") or {}).get("description", "").split(" ·")[0] == "Mode: " + expected,
                     "selected search mode " + expected)
        except AssertionError as error:
            raise UIControlUnavailable(str(error)) from error

    def menu(self, identifier, label):
        self.press(identifier)
        wait_for(lambda: any(node.get("role") == "AXMenuItem" and node.get("title") == label
                             for node in walk(self.ax()["tree"])), "open menu " + identifier)
        self.session.observe("menu-" + label.split()[0])
        try:
            bridge("ax", self.pid, "press-title", label, "AXMenuItem")
        except subprocess.CalledProcessError as error:
            raise UIControlUnavailable(str(error)) from error
        wait_for(lambda: not any(node.get("role") == "AXMenu" for node in walk(self.ax()["tree"])),
                 "menu selection completed")
        run(TOOLS / "warp", 1400, 40)


def interaction(session, requested_checks=None):
    session.start()
    ui = Driver(session)
    for name, text in [("alpha", ALPHA), ("beta", BETA), ("markdown", MARKDOWN)]:
        session.capture(name, text)
    session.capture_representations("html", {"public.utf8-plain-text": b"Scopy E2E rich HTML",
        "public.html": b"<html><body><p>Scopy E2E <strong>rich HTML</strong></p></body></html>"}, "Scopy E2E rich HTML")
    session.capture_representations("rtf", {"public.utf8-plain-text": b"Scopy E2E rich RTF",
        "public.rtf": br"{\rtf1\ansi\deff0{\fonttbl{\f0 Helvetica;}}\f0\fs24 Scopy E2E rich RTF}"}, "Scopy E2E rich RTF")
    session.capture_representations("markers", {"public.utf8-plain-text": b"Scopy E2E marker-bearing text",
        "org.nspasteboard.ConcealedType": b"1", "org.nspasteboard.TransientType": b"1",
        "org.nspasteboard.AutoGeneratedType": b"1"}, "Scopy E2E marker-bearing text")
    session.capture_representations("image", {"public.png": png()})
    shared_file = session.output.parent / "Scopy E2E fixture.txt"
    if not shared_file.exists():
        shared_file.write_text("Scopy E2E file sample\nDeterministic file contents.\n")
    session.capture_representations("file", {"public.file-url": shared_file.as_uri().encode()})
    wait_for(lambda: any(row["type"] == "file" and row["file_size_bytes"] == shared_file.stat().st_size
                         for row in rows(session.database)), "captured file size reached storage")
    captured = rows(session.database)
    assert len(captured) == 8
    assert {row["type"] for row in captured} == {"text", "html", "rtf", "image", "file"}
    by_text = {row["plain_text"]: row for row in captured}
    alpha_id, beta_id, markdown_id = (by_text[text]["id"] for text in (ALPHA, BETA, MARKDOWN))
    image_id = next(row["id"] for row in captured if row["type"] == "image")
    file_id = next(row["id"] for row in captured if row["type"] == "file")
    save(session.output / "db-captured.json", db_snapshot(session.database))
    session.observe("all-types")

    # Repeat capture changes usage/recency while preserving the exact item identity.
    fixture = session.output / "fixture-alpha.json"
    bridge("pasteboard", session.pb, "write", fixture)
    wait_for(lambda: next(row for row in rows(session.database) if row["id"] == alpha_id)["use_count"] == 2,
             "deduplicated recapture")
    assert len(rows(session.database)) == 8

    checks = {"capture": {"status": "passed", "items": len(captured)},
              "deduplication": {"status": "passed"}}
    save(session.output / "checks.json", checks)
    search_results = []
    image_geometry = {}
    panel_unavailable = None

    def check(name, operation):
        nonlocal panel_unavailable
        if requested_checks is not None and name not in requested_checks:
            checks[name] = {"status": "not_requested"}
            save(session.output / "checks.json", checks)
            return
        if panel_unavailable:
            checks[name] = {"status": "not_run", "reason": panel_unavailable}
            save(session.output / "checks.json", checks)
            return
        try:
            operation()
            checks[name] = {"status": "passed"}
        except (UIControlUnavailable, ObservationTimeout) as error:
            checks[name] = {"status": "blocked", "reason": str(error)}
            save(session.output / "checks.json", checks)
            try:
                session.observe("blocked-" + name)
            except Exception as observation_error:
                # A diagnostic failure must not overwrite the failed precondition.
                checks[name]["observation_error"] = str(observation_error)
            # Close only transient controls owned by this isolated test app. Content and
            # database assertions remain fatal; unavailable controls are never a pass.
            try:
                for identifier in ("Settings.CancelButton", "HistoryItem.NoteEditor.Cancel", "PinnedPreview.Close"):
                    if find(ui.ax(), identifier):
                        ui.press(identifier)
                if find(ui.ax(), "HistoryItem.NoteEditor", "AXTextArea"):
                    bridge("ax", ui.pid, "press-title", "Cancel", "AXButton")
                ui.panel()
            except UIControlUnavailable as recovery_error:
                panel_unavailable = str(recovery_error)
                checks[name]["panel_recovery"] = panel_unavailable
        save(session.output / "checks.json", checks)

    def search_modes():
        for label, query in [("Exact", "needlealpha"), ("Fuzzy", "needlealpha"),
                             ("Fuzzy+ (Recommended)", "needlealpha"), ("Regex (Recent 2000)", "needle(alpha)")]:
            ui.panel()
            ui.mode(label)
            observation = ui.search(query, [alpha_id], "mode-" + label.split()[0])
            search_results.append({"mode": label, "query": query, "ids": item_ids(observation)})
        ui.mode("Fuzzy+ (Recommended)")

    check("search_modes", search_modes)

    def filters():
        ui.search("", [row["id"] for row in rows(session.database)], "before-filters")
        icon = "doc.text"
        for label, types, next_icon in [("Text", {"text"}, "doc.text"),
                                       ("Rich Text", {"html", "rtf"}, "doc.richtext"),
                                       ("Image", {"image"}, "photo"),
                                       ("File", {"file"}, "doc.fill"),
                                       ("All Types", None, "doc.text")]:
            ui.menu(icon, label)
            expected = [row["id"] for row in rows(session.database) if types is None or row["type"] in types]
            wait_for(lambda: item_ids(ui.ax()) == expected, "type filter " + label)
            session.observe("filter-" + label.replace(" ", "-"))
            icon = next_icon
        ui.press("app.badge")
        def source_item():
            return next((node for node in walk(ui.ax()["tree"]) if node.get("role") == "AXMenuItem"
                         and node.get("enabled") and node.get("title") not in (None, "", "All Apps")), None)
        source = wait_for(source_item, "capturing app in app filter")
        bridge("ax", ui.pid, "press-title", source["title"], "AXMenuItem")
        wait_for(lambda: not any(node.get("role") == "AXMenu" for node in walk(ui.ax()["tree"])), "app filter selected")
        wait_for(lambda: item_ids(ui.ax()) == [row["id"] for row in rows(session.database)], "source app filter rows")
        session.observe("filter-source-app")
        # The active app icon has no stable identifier; its menu remains the first popup.
        app_menu = next(node for node in walk(ui.ax()["tree"]) if node.get("role") == "AXPopUpButton")
        ui.click(app_menu)
        wait_for(lambda: any(node.get("title") == "All Apps" for node in walk(ui.ax()["tree"])), "app filter reset menu")
        bridge("ax", ui.pid, "press-title", "All Apps", "AXMenuItem")
        wait_for(lambda: not any(node.get("role") == "AXMenu" for node in walk(ui.ax()["tree"])), "app filter reset")

    check("filters", filters)

    def keyboard():
        ui.search("needle", name="keyboard-search")
        order = wait_for(lambda: (ids if len(ids := item_ids(ui.ax())) == 2 else None), "two keyboard rows")
        first = ui.node("History.Item." + order[0])
        run(TOOLS / "warp", first["position"][0] + 80, first["position"][1] + first["size"][1] / 2)
        wait_for(lambda: (find(ui.ax(), "History.Item." + order[0]) or {}).get("value") == "selected", "initial keyboard selection")
        run(TOOLS / "warp", 1400, 40)
        for code in (125, 125, 126):
            selected = next((item for item in order if (find(ui.ax(), "History.Item." + item) or {}).get("value") == "selected"), None)
            index = order.index(selected) if selected in order else (-1 if code == 125 else 0)
            expected = order[(index + (1 if code == 125 else -1)) % len(order)]
            ui.key(code)
            wait_for(lambda: (find(ui.ax(), "History.Item." + expected) or {}).get("value") == "selected", "arrow selection")
        selected_text = next(row["plain_text"] for row in rows(session.database) if row["id"] == expected)
        before = bridge("pasteboard", session.pb, "summary")["change_count"]
        ui.key(36)
        copied = wait_for(lambda: (value if value["change_count"] != before and "public.utf8-plain-text" in value["representations"] else None)
                         if (value := bridge("pasteboard", session.pb, "read")) else None, "Enter copy")
        assert base64.b64decode(copied["representations"]["public.utf8-plain-text"]).decode() == selected_text
        wait_for(lambda: not find(ui.ax(), "History.SearchField"), "Enter closes panel")
        session.observe("keyboard-enter")

    check("keyboard", keyboard)

    def hotkey():
        ui.panel()
        ui.search("needlealpha", [alpha_id], "before-hotkey")
        log_path = session.output / "hotkey-events.log"
        shared_log = Path("/tmp/scopy_hotkey.log")
        offset = shared_log.stat().st_size
        for visible in (False, True):
            bridge("hotkey", ui.pid)
            wait_for(lambda: (find(ui.ax(), "History.SearchField") is not None) == visible, "global hotkey panel toggle")
            time.sleep(.3)  # Distinct presses stay outside the product's repeat-throttle interval.
        events = shared_log.read_bytes()[offset:].decode()
        log_path.write_text(events)
        assert events.count("Handler found, executing") == 2, "Global hotkey did not fire exactly once per press"
        assert (find(ui.ax(), "History.SearchField") or {}).get("value") == "needlealpha"
        session.observe("after-hotkey")

    check("hotkey", hotkey)

    def quick_slot():
        ui.search("needlealpha", [alpha_id], "copy-search")
        before = bridge("pasteboard", session.pb, "read")["change_count"]
        ui.key(18, "cmd")  # Command-1 follows the first displayed row.
        copied = wait_for(lambda: (value if value["change_count"] != before and "public.utf8-plain-text" in value["representations"] else None)
                         if (value := bridge("pasteboard", session.pb, "read")) else None, "quick-slot copy")
        assert base64.b64decode(copied["representations"]["public.utf8-plain-text"]).decode() == ALPHA
        save(session.output / "quick-slot-pasteboard.json", copied)
        wait_for(lambda: not find(ui.ax(), "History.SearchField"), "copy closes panel")
        checks["quick_slot_copy"] = {"status": "passed"}
        ui.search("needlealpha", [alpha_id], "after-copy")

    check("quick_slot", quick_slot)

    def pin_unpin_undo():
        ui.context(alpha_id, "Pin")
        wait_for(lambda: next(row for row in rows(session.database) if row["id"] == alpha_id)["is_pinned"] == 1,
                 "pin committed")
        session.observe("pinned-row")
        ui.context(alpha_id, "Unpin")
        wait_for(lambda: next(row for row in rows(session.database) if row["id"] == alpha_id)["is_pinned"] == 0,
                 "unpin committed")
        session.observe("unpinned-row")
    
        ui.context(alpha_id, "Delete")
        wait_for(lambda: alpha_id not in item_ids(ui.ax()), "optimistic deletion")
        assert any(row["id"] == alpha_id for row in rows(session.database)), "Delete bypassed undo window"
        ui.key(6, "cmd")
        wait_for(lambda: alpha_id in item_ids(ui.ax()), "Command-Z restores deleted row")
        session.observe("undo-restored")

    check("pin_unpin_undo", pin_unpin_undo)

    def settings():
        ui.search("", name="before-settings")
        image_before = ui.node("History.Item." + image_id)
        ui.click_label("⌘,", "AXButton")
        ui.node("Settings.CancelButton")
        ui.click_label("Appearance")
        ui.click_label("Show image thumbnails")
        wait_for(lambda: any(node.get("description") == "Show image thumbnails" and node.get("value") == 0
                             for node in walk(ui.ax()["tree"])), "thumbnail setting draft changed")
        session.observe("settings-dirty-cancel")
        ui.press("Settings.CancelButton")
        wait_for(lambda: not find(ui.ax(), "Settings.CancelButton"), "settings Cancel closed the window")
        prefs = bridge("defaults", session.domain, "read")
        assert prefs["ScopySettings"].get("showImageThumbnails", True) is True
        ui.panel()
        ui.click_label("⌘,", "AXButton")
        ui.node("Settings.CancelButton")
        ui.click_label("Appearance")
        ui.click_label("Show image thumbnails")
        ui.press("Settings.SaveButton")
        wait_for(lambda: bridge("defaults", session.domain, "read")["ScopySettings"].get("showImageThumbnails") is False,
                 "settings Save persists thumbnail toggle")
        wait_for(lambda: not find(ui.ax(), "Settings.CancelButton"), "settings Save closed the window")
        ui.panel()
        image_after = ui.node("History.Item." + image_id)
        session.observe("thumbnails-disabled")
        assert image_after["size"][1] < image_before["size"][1], "Disabling thumbnail did not reduce the image row"
        image_geometry.update(enabled=image_before["size"][1], disabled=image_after["size"][1])

    check("settings", settings)

    def file_note():
        # File notes use the production editor and must become searchable.
        ui.context(file_id, "AddNote")
        ui.text("HistoryItem.NoteEditor", "Scopy E2E noteneedle", "AXTextArea")
        bridge("ax", ui.pid, "press-title", "Save", "AXButton")
        wait_for(lambda: next(row for row in rows(session.database) if row["id"] == file_id)["note"] == "Scopy E2E noteneedle",
                 "file note saved")
        ui.search("noteneedle", [file_id], "note-search")

    check("file_note", file_note)

    def preview():
        # The real hover controller creates the preview, then transfers it to a pinned window.
        ui.search("Scopy E2E Markdown", [markdown_id], "markdown-preview-search")
        row = ui.node("History.Item." + markdown_id)
        run(TOOLS / "warp", row["position"][0] + 80, row["position"][1] + row["size"][1] / 2)
        wait_for(lambda: (find(ui.ax(), "History.Preview.Pin") or {}).get("enabled") is True,
                 "rendered hover preview can be pinned")
        session.observe("hover-preview")
        ui.press("History.Preview.Pin")
        ui.node("PinnedPreview.Close")
        wait_for(lambda: not find(ui.ax(), "History.SearchField"), "preview pin hides history panel")
        session.observe("pinned-preview")
        ui.press("PinnedPreview.Close")
        wait_for(lambda: not find(ui.ax(), "PinnedPreview.Close"), "pinned preview closes")

    check("preview", preview)

    def paging():
        ui.search("", [row["id"] for row in rows(session.database)], "before-page-captures")
        for index in range(64):
            session.capture(f"page-{index:03d}", f"Scopy E2E page {index:03d}\nDeterministic pagination capture {index:03d}.")
        expected = [row["id"] for row in rows(session.database)]
        assert len(expected) > 50
        session.quit()
        session.start(observe_initial=False)
        position = [float(value) for value in run(TOOLS / "winpos", ui.pid).split()]
        footer_point = position[0] + 40, position[1] + position[3] - 16
        scroll_point = position[0] + position[2] / 2, position[1] + position[3] * .7
        row_point = position[0] + 80, position[1] + 100
        def footer_probe():
            probe = bridge("ax-point", ui.pid, *footer_point)
            values = [node.get("value") for node in walk(probe["element"])
                      if re.fullmatch(r"\d+(?:/\d+|\+)? items", str(node.get("value", "")))]
            return values[0] if values else None
        allowed = ("50+ items", f"50/{len(expected)} items", f"{len(expected)} items")
        initial = wait_for(lambda: (value if (value := footer_probe()) in allowed else None),
                           "recent page footer without enumerating the list")
        before_scroll = bridge("ax-point", ui.pid, *row_point)["element"]
        footer_history = [initial]
        for _ in range(14):
            bridge("hit-check", ui.pid, *scroll_point)
            run(TOOLS / "wheel", *scroll_point, 100, 20, .25, 10, "phased")
            footer_history.append(wait_for(footer_probe, "page footer after wheel input"))
            if footer_history[-1] == f"{len(expected)} items":
                break
        else:
            raise UIControlUnavailable("Wheel input did not load the second page")
        after_scroll = bridge("ax-point", ui.pid, *row_point)["element"]
        keys = ("id", "value", "description")
        assert {key: before_scroll.get(key) for key in keys} != {key: after_scroll.get(key) for key in keys}, "Wheel input did not move the visible row"
        seen = set()
        observations = []
        for index in range(14):
            observation = session.observe(f"page-scroll-{index:02d}")
            actual = item_ids(observation)
            indices = [expected.index(item) for item in actual]
            assert indices == sorted(indices), "Paging changed the database's display order"
            seen.update(actual)
            summary = [node.get("value") for node in walk(observation["tree"])
                       if node.get("role") == "AXStaticText" and re.fullmatch(r"\d+(?:/\d+|\+)? items", str(node.get("value", "")))]
            observations.append({"items": actual, "footer": summary})
            if set(expected) <= seen and summary == [f"{len(expected)} items"]:
                break
            listing = ui.node("History.List")
            point = listing["position"][0] + listing["size"][0] / 2, listing["position"][1] + listing["size"][1] * .7
            bridge("hit-check", ui.pid, *point)
            run(TOOLS / "wheel", *point, 100, 20, .25, 10, "phased")
        else:
            raise UIControlUnavailable("Scrolling did not expose the complete second page")
        assert [row["id"] for row in rows(session.database)] == expected, "Scrolling mutated stored history"
        save(session.output / "paging.json", {"expected_order": expected, "footer_history": footer_history,
             "initial_50_row_boundary_observed": initial != f"{len(expected)} items",
             "before_scroll": before_scroll, "after_scroll": after_scroll, "observations": observations})

    check("paging", paging)

    def delete_quit():
        ui.search("needlebeta", [beta_id], "delete-before-quit")
        ui.context(beta_id, "Delete")
        wait_for(lambda: beta_id not in item_ids(ui.ax()), "delete before quit")
        session.quit()
        assert not any(row["id"] == beta_id for row in rows(session.database)), "Normal Quit lost pending deletion"
        session.start()
        assert not any(row["id"] == beta_id for row in rows(session.database)), "Deleted item returned after restart"

    check("delete_quit", delete_quit)

    if checks["file_note"]["status"] == "passed":
        assert next(row for row in rows(session.database) if row["id"] == file_id)["note"] == "Scopy E2E noteneedle"
    session.observe("interaction-final")
    session.quit()
    save(session.output / "db-final.json", db_snapshot(session.database))
    save(session.output / "storage-final.json", tree_files(session.storage))
    complete = all(value["status"] == "passed" for value in checks.values())
    scoped_pass = all(value["status"] in ("passed", "not_requested") for value in checks.values())
    return {"status": "passed" if complete else "passed-scoped" if scoped_pass else "blocked",
            "matrix_complete": complete,
            "scenario": "interaction", "checks": checks,
            "captured_types": sorted({row["type"] for row in captured}), "searches": search_results,
            "image_geometry": image_geometry, "mode_windows": ui.mode_window_observations,
            "observations": session.observations}


def cancel_export(session):
    """Cancel the real tiled-export UI, then export again through the same preview owner."""
    from export import ExportLog, export_observations
    source = session.output / "cancellation-fixture.md"
    text = "# Scopy E2E cancellation\n\n" + (ROOT / "ScopyTests/Fixtures/Markdown/user_markdown_stress.md").read_text()
    source.write_text(text)
    png = session.output / "restarted-export.png"
    error = session.output / "export.error.txt"
    pasteboard = session.pb + ".export"
    session.env.update(SCOPY_EXPORT_PASTEBOARD_NAME=pasteboard, SCOPY_EXPORT_DUMP_PATH=str(png),
                       SCOPY_EXPORT_ERROR_DUMP_PATH=str(error), SCOPY_UITEST_MARKDOWN_EXPORT_RESOLUTION="100")
    log = ExportLog(session.output / "cancel-export.log")
    try:
        session.start(arguments=("--uitesting",), on_launch=log.start)
        session.capture("cancel-export", text)
        item_id = next(row["id"] for row in rows(session.database) if row["plain_text"] == text)
        ui = Driver(session)
        ui.search("Scopy E2E cancellation", [item_id], "cancel-export-search")
        row = ui.node("History.Item." + item_id)
        run(TOOLS / "warp", row["position"][0] + 80, row["position"][1] + row["size"][1] / 2)
        wait_for(lambda: (find(ui.ax(), "History.Preview.RenderStatus") or {}).get("value") == "rendered", "live hover Markdown render", timeout=60)
        ui.press("History.Preview.Pin")
        ui.node("PinnedPreview.Close")
        wait_for(lambda: not find(ui.ax(), "History.SearchField"), "pin hides the test history window")
        wait_for(lambda: (find(ui.ax(), "History.Preview.RenderStatus") or {}).get("value") == "rendered", "live pinned Markdown render", timeout=60)
        before = bridge("pasteboard", pasteboard, "summary")
        ui.press("History.Preview.ExportButton")
        def capturing():
            observation = ui.ax()
            phase = (find(observation, "History.Preview.ExportProgress") or {}).get("value", "")
            return phase if phase.startswith("Capturing ") and "/" in phase and find(observation, "History.Preview.ExportCancel") else None
        cancelled_phase = wait_for(capturing, "tiled export available for cancellation", timeout=150)
        session.observe("export-running")
        ui.press("History.Preview.ExportCancel")
        wait_for(lambda: (find(ui.ax(), "History.Preview.ExportButton") or {}).get("value") == "idle"
                 and not find(ui.ax(), "History.Preview.ExportCancel"), "cancelled export returned to idle")
        assert bridge("pasteboard", pasteboard, "summary") == before, "Cancelled export wrote to its pasteboard"
        assert not png.exists(), "Cancelled export committed a PNG dump"
        session.observe("export-cancelled")
        ui.press("History.Preview.ExportButton")
        def completed():
            state = (find(ui.ax(), "History.Preview.ExportButton") or {}).get("value")
            assert state != "failed", "The replacement export failed; inspect app and export logs"
            return png.is_file() and state == "success"
        wait_for(completed, "export after cancellation completed", timeout=180)
        session.observe("export-restarted")
        ui.press("PinnedPreview.Close")
        session.quit()
        summary = bridge("pasteboard", pasteboard, "summary")
        assert summary["change_count"] == before["change_count"] + 1, "Cancellation and retry produced more than one pasteboard commit"
        assert summary["representations"]["public.png"]["sha256"] == digest(png)
        save(session.output / "db-final.json", db_snapshot(session.database))
        return {"status": "passed", "scenario": "cancel-export", "cancelled_phase": cancelled_phase,
                "png_sha256": digest(png), "png_bytes": png.stat().st_size, "fixture_sha256": digest(source),
                "pasteboard": summary, "observations": session.observations}
    finally:
        log.close()
        if png.exists():
            save(session.output / "export-route.json", export_observations(log.path, png))


def live_large_recopy(session):
    """Exercise a live oversized usage commit while Undo and an off-list preview retain IDs."""
    session.start()
    ui = Driver(session)
    large = large_capture_text()
    assert len(large.encode()) == 8_650_772
    session.capture("live-large", large)
    large_id = next(row["id"] for row in rows(session.database) if row["plain_text"] == large)
    session.capture("live-preview", MARKDOWN)
    preview_id = next(row["id"] for row in rows(session.database) if row["plain_text"] == MARKDOWN)
    ui.search("Scopy E2E Markdown", [preview_id], "live-preview-search")
    row = ui.node("History.Item." + preview_id)
    run(TOOLS / "warp", row["position"][0] + 80, row["position"][1] + row["size"][1] / 2)
    ui.press("History.Preview.Pin")
    ui.node("PinnedPreview.Close")
    wait_for(lambda: not find(ui.ax(), "History.SearchField"), "pin hides history before live recopy")
    ui.search("largedrain", [large_id], "live-large-search")
    assert find(ui.ax(), "PinnedPreview.Close"), "Filtering out the preview item closed its owner"
    save(session.output / "db-before-recopy.json", db_snapshot(session.database))
    started = time.monotonic()
    ui.context(large_id, "Delete")
    wait_for(lambda: large_id not in item_ids(ui.ax()) and find(ui.ax(), "Footer.UndoDeletion"), "large row entered Undo window")
    assert any(row["id"] == large_id for row in rows(session.database)), "Large deletion bypassed Undo"
    bridge("pasteboard", session.pb, "write", session.output / "fixture-live-large.json")
    wait_for(lambda: any(row["id"] == large_id and row["use_count"] == 2 for row in rows(session.database)),
             "large recopy committed inside Undo window", timeout=4)
    elapsed = time.monotonic() - started
    if elapsed >= 4.5:
        raise UIControlUnavailable(f"Recopy took {elapsed:.3f}s; the driver did not establish the 5s Undo precondition")
    wait_for(lambda: large_id in item_ids(ui.ax()) and not find(ui.ax(), "Footer.UndoDeletion"),
             "live recopy restored the row and cancelled Undo")
    assert find(ui.ax(), "PinnedPreview.Close"), "An off-list preview disappeared during oversized recopy"
    session.observe("live-recopy-restored")
    time.sleep(max(0, 5.5 - (time.monotonic() - started)))
    assert any(row["id"] == large_id and row["use_count"] == 2 for row in rows(session.database)), "Old Undo timer deleted the recopied row"
    assert large_id in item_ids(ui.ax())
    ui.search("", [row["id"] for row in rows(session.database)], "live-recent-converged")
    ui.search("largedrain", [large_id], "live-search-converged")
    save(session.output / "db-before-clear.json", db_snapshot(session.database))
    listing = ui.node("History.List")
    x, y = listing["position"]
    width, height = listing["size"]
    bridge("click", ui.pid, x + min(40, width / 2), y + height - 12)
    bridge("ax", ui.pid, "focus", "History.List", "AXOutline")
    wait_for(lambda: (find(ui.ax(), "History.List") or {}).get("focused") is True
             and (find(ui.ax(), "History.SearchField") or {}).get("focused") is False,
             "list owns Clear All shortcut instead of the search editor")
    session.observe("live-before-clear")
    ui.key(51, "cmd")
    ui.click_label("Clear All", "AXButton")
    wait_for(lambda: rows(session.database) == [], "clear all committed")
    wait_for(lambda: item_ids(ui.ax()) == [] and not find(ui.ax(), "PinnedPreview.Close"),
             "clear removed the off-list preview and filtered row")
    session.observe("live-cleared")
    session.quit()
    session.start()
    wait_for(lambda: rows(session.database) == [] and item_ids(ui.ax()) == [], "cleared history stayed empty after restart")
    session.observe("live-restart-empty")
    session.quit()
    assert not list((session.storage / "ingest").glob("*.envelope.json")), "Large recopy left a replayable envelope after restart"
    save(session.output / "db-final.json", db_snapshot(session.database))
    save(session.output / "storage-final.json", tree_files(session.storage))
    return {"status": "passed", "scenario": "live-large-recopy", "large_payload_bytes": len(large.encode()),
            "recopy_seconds_from_delete_request": elapsed, "undo_timer_window_seconds": 5.5,
            "gap_evidence": "The oversized input implies a gap only for candidate sources with the documented 8 MiB journal bound; UI convergence is observed directly.",
            "observations": session.observations}
