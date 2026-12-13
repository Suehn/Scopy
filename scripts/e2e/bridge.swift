import AppKit
import ApplicationServices
import CryptoKit
import Foundation

// Structured observations for the real-app driver. Input events still use perf-scroll's tools.
func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func emit(_ value: Any) {
    do {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } catch { fail("Cannot encode observation: \(error)") }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    ((attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []).filter {
        attribute($0, kAXRoleAttribute) as? String != kAXMenuBarRole
    }
}

func describe(_ element: AXUIElement, depth: Int = 0, count: inout Int) -> [String: Any] {
    count += 1
    guard depth <= 35, count <= 20000 else { fail("Accessibility tree exceeds the observation bound", code: 2) }
    var node: [String: Any] = [:]
    for (key, name) in [
        ("role", kAXRoleAttribute), ("id", kAXIdentifierAttribute),
        ("title", kAXTitleAttribute), ("description", kAXDescriptionAttribute),
        ("value", kAXValueAttribute), ("selected", kAXSelectedAttribute),
        ("selected_text", kAXSelectedTextAttribute),
        ("focused", kAXFocusedAttribute), ("enabled", kAXEnabledAttribute)
    ] {
        if let value = attribute(element, name), value is String || value is NSNumber { node[key] = value }
    }
    if let raw = attribute(element, kAXPositionAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
        var point = CGPoint.zero
        if AXValueGetValue(raw as! AXValue, .cgPoint, &point) { node["position"] = [point.x, point.y] }
    }
    if let raw = attribute(element, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
        var size = CGSize.zero
        if AXValueGetValue(raw as! AXValue, .cgSize, &size) { node["size"] = [size.width, size.height] }
    }
    let descendants = children(element)
    if !descendants.isEmpty { node["children"] = descendants.map { describe($0, depth: depth + 1, count: &count) } }
    return node
}

func find(_ element: AXUIElement, identifier: String, role: String? = nil, depth: Int = 0) -> AXUIElement? {
    guard depth <= 35 else { return nil }
    if attribute(element, kAXIdentifierAttribute) as? String == identifier,
       role == nil || attribute(element, kAXRoleAttribute) as? String == role { return element }
    for child in children(element) {
        if let match = find(child, identifier: identifier, role: role, depth: depth + 1) { return match }
    }
    return nil
}

func isolatedApplication(_ rawPID: String) -> NSRunningApplication {
    guard let pid = Int32(rawPID), let app = NSRunningApplication(processIdentifier: pid),
          app.bundleIdentifier?.hasPrefix("com.scopy.e2e.") == true else {
        fail("Expected a running isolated Scopy E2E app")
    }
    return app
}

func findTitle(_ element: AXUIElement, title: String, role: String, depth: Int = 0) -> AXUIElement? {
    guard depth <= 35 else { return nil }
    if [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains(where: { attribute(element, $0) as? String == title }),
       attribute(element, kAXRoleAttribute) as? String == role,
       let raw = attribute(element, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
        var size = CGSize.zero
        if AXValueGetValue(raw as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 { return element }
    }
    for child in children(element) {
        if let match = findTitle(child, title: title, role: role, depth: depth + 1) { return match }
    }
    return nil
}

func privatePasteboard(_ name: String) -> NSPasteboard {
    guard name.hasPrefix("ScopyE2E."), name.count > "ScopyE2E.".count else {
        fail("Only a ScopyE2E.* named pasteboard may be read or written")
    }
    return NSPasteboard(name: NSPasteboard.Name(name))
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail("Expected environment, defaults, pasteboard, general-status or ax command") }
switch command {
case "environment":
    let manager = FileManager.default
    emit([
        "home": NSHomeDirectory(),
        "support": manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).map(\.path),
        "cache": manager.urls(for: .cachesDirectory, in: .userDomainMask).map(\.path),
        "temporary": manager.temporaryDirectory.path,
        "accessibility_trusted": AXIsProcessTrusted(),
        "bundle": Bundle.main.bundleIdentifier ?? NSNull()
    ])
case "defaults":
    guard args.count >= 3, args[1].hasPrefix("com.scopy.e2e.") else { fail("Expected an isolated test defaults domain") }
    let domain = args[1]
    switch args[2] {
    case "read": emit(UserDefaults.standard.persistentDomain(forName: domain) ?? [:])
    case "write":
        guard args.count == 4,
              let data = try? Data(contentsOf: URL(fileURLWithPath: args[3])),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fail("Expected a JSON defaults dictionary")
        }
        UserDefaults.standard.setPersistentDomain(values, forName: domain)
        UserDefaults.standard.synchronize()
        emit(["written": domain])
    case "remove":
        UserDefaults.standard.removePersistentDomain(forName: domain)
        UserDefaults.standard.synchronize()
        emit(["removed": domain])
    default: fail("Unknown defaults operation")
    }
case "general-status":
    // Never request representations from the user's pasteboard, including promised data.
    emit(["change_count": NSPasteboard.general.changeCount])
case "foreground":
    emit(["pid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1,
          "bundle_id": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""])
case "activate":
    guard args.count == 2, let pid = Int32(args[1]),
          let app = NSRunningApplication(processIdentifier: pid),
          app.bundleIdentifier?.hasPrefix("com.scopy.e2e.") == true else {
        fail("Expected a running isolated Scopy E2E app")
    }
    _ = app.activate(options: [])
    emit(["pid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1])
case "quit":
    guard args.count == 2 else { fail("Expected a PID") }
    let app = isolatedApplication(args[1])
    guard app.terminate() else { fail("Application rejected the quit request") }
    emit(["quit_requested": app.processIdentifier])
case "key", "hotkey":
    guard args.count >= 2 else { fail("Expected an isolated app PID") }
    let app = isolatedApplication(args[1])
    let global = command == "hotkey"
    guard global || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
        fail("Target app must be frontmost before injecting keyboard input")
    }
    let keyCode: UInt16
    let modifiers: [Substring]
    if global {
        let settings = UserDefaults.standard.persistentDomain(forName: app.bundleIdentifier!)?["ScopySettings"] as? [String: Any]
        guard args.count == 2, settings?["hotkeyKeyCode"] as? Int == 111,
              settings?["hotkeyModifiers"] as? Int == 6912 else {
            fail("Global input requires the isolated app's fixed test hotkey")
        }
        keyCode = 111
        modifiers = "cmd,ctrl,alt,shift".split(separator: ",")
    } else {
        guard args.count >= 3, let code = UInt16(args[2]) else { fail("Expected key <pid> <keycode> [cmd,ctrl,alt,shift]") }
        keyCode = code
        modifiers = args.count > 3 ? args[3].split(separator: ",") : []
    }
    var flags: CGEventFlags = []
    for name in modifiers {
        switch name {
        case "cmd": flags.insert(.maskCommand)
        case "ctrl": flags.insert(.maskControl)
        case "alt": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        default: fail("Unknown modifier \(name)")
        }
    }
    let source = CGEventSource(stateID: .hidSystemState)
    var events: [CGEvent] = []
    let physicalModifiers: [(UInt16, CGEventFlags)] = [
        (55, .maskCommand), (59, .maskControl), (58, .maskAlternate), (56, .maskShift)
    ]
    var held: CGEventFlags = []
    if global {
        for (code, flag) in physicalModifiers {
            held.insert(flag)
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true) else {
                fail("Cannot construct modifier event")
            }
            event.type = .flagsChanged
            event.flags = held
            events.append(event)
        }
    }
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else {
            fail("Cannot construct keyboard event")
        }
        event.flags = flags
        events.append(event)
    }
    if global {
        for (code, flag) in physicalModifiers.reversed() {
            held.remove(flag)
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
                fail("Cannot construct modifier release")
            }
            event.type = .flagsChanged
            event.flags = held
            events.append(event)
        }
    }
    // Build the complete press/release sequence before sending any held modifiers.
    for event in events {
        event.post(tap: .cghidEventTap)
        usleep(40_000)
    }
    emit(["keycode": keyCode, "pid": app.processIdentifier])
case "hit-check", "click", "ax-point":
    guard (args.count == 4 || args.count == 5), let x = Double(args[2]), let y = Double(args[3]) else {
        fail("Expected hit-check|click <pid> <x> <y> [right]")
    }
    let app = isolatedApplication(args[1])
    let point = CGPoint(x: x, y: y)
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var owner: Int32?
    var coveringWindow: [String: Any]?
    for window in windows {
        guard let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              let left = bounds["X"], let top = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
              CGRect(x: left, y: top, width: width, height: height).contains(point),
              window[kCGWindowOwnerName as String] as? String != "Window Server" else { continue }
        owner = window[kCGWindowOwnerPID as String] as? Int32
        coveringWindow = window
        break
    }
    var hitElement: AXUIElement?
    var hitPID: pid_t = -1
    let hitResult = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &hitElement)
    if let hitElement { _ = AXUIElementGetPid(hitElement, &hitPID) }
    guard hitResult == .success, hitPID == app.processIdentifier else {
        fail("Click point does not hit target app; AX pid=\(hitPID), window owner=\(owner ?? -1), name=\(coveringWindow?[kCGWindowOwnerName as String] ?? "unknown"), layer=\(coveringWindow?[kCGWindowLayer as String] ?? "unknown")")
    }
    if command == "ax-point", let hitElement {
        var count = 0
        emit(["element": describe(hitElement, count: &count), "hit_pid": hitPID])
        exit(0)
    }
    if command == "click" {
        let right = args.count == 5 && args[4] == "right"
        let source = CGEventSource(stateID: .hidSystemState)
        let button: CGMouseButton = right ? .right : .left
        let types: [CGEventType] = [.mouseMoved, right ? .rightMouseDown : .leftMouseDown,
                                  right ? .rightMouseUp : .leftMouseUp]
        for type in types {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: button) else {
                fail("Cannot construct mouse event")
            }
            if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: 1) }
            event.post(tap: .cghidEventTap)
            usleep(60_000)
        }
    }
    emit(["target_pid": app.processIdentifier, "hit_pid": hitPID,
          "covering_window_pid": owner ?? -1, "point": [x, y]])
case "pasteboard":
    guard args.count >= 3 else { fail("Expected pasteboard <name> read|write") }
    let pasteboard = privatePasteboard(args[1])
    if args[2] == "write" {
        guard args.count == 4,
              let data = try? Data(contentsOf: URL(fileURLWithPath: args[3])),
              let representations = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            fail("Expected a JSON map of pasteboard type to base64 data")
        }
        let item = NSPasteboardItem()
        for (type, encoded) in representations {
            guard let bytes = Data(base64Encoded: encoded), item.setData(bytes, forType: NSPasteboard.PasteboardType(type)) else {
                fail("Invalid representation for \(type)")
            }
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { fail("Pasteboard write failed") }
        emit(["change_count": pasteboard.changeCount])
    } else if args[2] == "summary" {
        var representations: [String: Any] = [:]
        for type in pasteboard.types ?? [] {
            if let bytes = pasteboard.data(forType: type) {
                representations[type.rawValue] = ["bytes": bytes.count,
                    "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()]
            }
        }
        emit(["change_count": pasteboard.changeCount, "representations": representations])
    } else if args[2] == "read" {
        var representations: [String: String] = [:]
        for type in pasteboard.types ?? [] {
            if let bytes = pasteboard.data(forType: type) { representations[type.rawValue] = bytes.base64EncodedString() }
        }
        emit(["change_count": pasteboard.changeCount, "representations": representations])
    } else { fail("Unknown pasteboard operation") }
case "ax":
    guard args.count >= 2, let pid = Int32(args[1]), AXIsProcessTrusted() else { fail("Expected PID and Accessibility trust") }
    _ = isolatedApplication(args[1])
    let app = AXUIElementCreateApplication(pid)
    if args.count == 5, args[2] == "press-title" {
        guard let element = findTitle(app, title: args[3], role: args[4]) else { fail("Missing AX title \(args[3])") }
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard result == .success else { fail("AXPress failed: \(result.rawValue)") }
        emit(["pressed_title": args[3]])
    } else if args.count >= 4, args[2] == "find" {
        if let element = find(app, identifier: args[3], role: args.count > 4 ? args[4] : nil) {
            var count = 0
            emit(["found": true, "node": describe(element, count: &count)])
        } else {
            emit(["found": false])
        }
    } else if args.count >= 4, ["press", "focus"].contains(args[2]) {
        guard let element = find(app, identifier: args[3], role: args.count > 4 ? args[4] : nil) else { fail("Missing AX identifier \(args[3])") }
        let result = args[2] == "focus"
            ? AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            : AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard result == .success else { fail("AXPress failed: \(result.rawValue)") }
        emit([args[2]: args[3]])
    } else {
        var count = 0
        let tree = describe(app, count: &count)
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = windowList.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.map { window -> [String: Any] in
            var result: [String: Any] = [:]
            for key in [kCGWindowNumber, kCGWindowLayer, kCGWindowBounds, kCGWindowName] {
                if let value = window[key as String] { result[key as String] = value }
            }
            return result
        }
        emit(["tree": tree, "windows": windows, "nodes": count])
    }
default: fail("Unknown command \(command)")
}
