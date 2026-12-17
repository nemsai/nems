import Foundation
import NemsProtocol

/// `nems mcp`: the `nems browser` commands as tools of an MCP server on standard input
/// and output (JSON-RPC, one message per line), for agents that take MCP servers.
enum NemsMCPServer {
    private static let protocolVersion = "2025-06-18"

    static func run() -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { continue }
            // A batch is an array of messages.
            let messages = (object as? [[String: Any]]) ?? [(object as? [String: Any]) ?? [:]]
            let replies = messages.compactMap(handle)
            guard !replies.isEmpty else { continue }
            write(replies.count == 1 && !(object is [Any]) ? replies[0] : replies)
        }
        exit(0)
    }

    private static func write(_ object: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    /// The answer to a request; nil for notifications.
    private static func handle(_ message: [String: Any]) -> [String: Any]? {
        guard let method = message["method"] as? String else { return nil }
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        func result(_ value: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": value] }
        switch method {
        case "initialize":
            TasksMCP.clientName = (params["clientInfo"] as? [String: Any])?["name"] as? String
            return result([
                "protocolVersion": (params["protocolVersion"] as? String) ?? protocolVersion,
                "capabilities": ["tools": [String: Any](), "resources": [String: Any]()],
                "serverInfo": ["name": "nems", "version": "1.0"],
                "instructions": "Drive the browser pane of your Nems tab: browser_open a URL, browser_snapshot to read the page with element refs (e1, e2…), then browser_click / browser_type / browser_press with those refs. For iOS apps: sim_open shows a simulator in your tab, and sim_device gives its UDID for Xcode's DeviceInteraction tools. Tasks: tasks_get reads a task (NEMS-19); set it in_progress with tasks_update when you start and in_review or done when you finish, leave a one-line tasks_comment, and create follow-ups with tasks_create instead of TODOs in code, in the same epic as the task you're on.",
            ])
        case "ping":
            return result([String: Any]())
        case "tools/list":
            // "Not see tasks" in Settings › Tasks: no task tools at all.
            return result(["tools": tools + (TasksMCP.isHidden() ? [] : TasksMCP.tools)])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            if TasksMCP.handles(name) { return result(TasksMCP.call(name, arguments)) }
            return result(call(name, arguments))
        case "resources/list":
            return result(["resources": TasksMCP.isHidden() ? [] : TasksMCP.listResources()])
        case "resources/templates/list":
            return result(["resourceTemplates": [
                ["uriTemplate": "nems://task/{key}", "name": "A task", "mimeType": "text/markdown"],
                ["uriTemplate": "nems://project/{key}", "name": "A project", "mimeType": "text/markdown"],
            ]])
        case "resources/read":
            let uri = params["uri"] as? String ?? ""
            do {
                return result(["contents": [["uri": uri, "mimeType": "text/markdown", "text": try TasksMCP.readResource(uri)]]])
            } catch {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32002, "message": "\(error)"]]
            }
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]]
        }
    }

    // MARK: - Tools

    private static func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        func text(_ text: String, error: Bool = false) -> [String: Any] {
            ["content": [["type": "text", "text": text]], "isError": error]
        }
        if name.hasPrefix("sim_") { return simulatorCall(name, arguments) }
        do {
            let command = try command(for: name, arguments)
            let reply = try NemsCLIMain.browserRequest(command)
            guard reply.exitCode == 0 else { return text(reply.output, error: true) }
            if case .screenshot = command.verb, let data = reply.file ?? FileManager.default.contents(atPath: reply.output) {
                return ["content": [
                    ["type": "text", "text": "Saved \(reply.output)"],
                    ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/png"],
                ], "isError": false]
            }
            return text(reply.output)
        } catch let error as NemsCLIMain.UsageError {
            return text(error.message, error: true)
        } catch {
            return text("\(error)", error: true)
        }
    }

    /// `sim_list`, `sim_device`, `sim_open`: the same as `nems sim …`.
    private static func simulatorCall(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        func text(_ text: String, error: Bool = false) -> [String: Any] {
            ["content": [["type": "text", "text": text]], "isError": error]
        }
        let verb: SimulatorVerb
        switch name {
        case "sim_list": verb = .list
        case "sim_device": verb = .device
        case "sim_open": verb = .open(device: (arguments["device"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        default: return text("unknown tool \(name)", error: true)
        }
        let command = SimulatorCommand(verb: verb)
        do {
            let reply = try NemsCLIMain.request(.simulator(command), waitingUpTo: command.replyDeadline)
            return text(reply.output, error: reply.exitCode != 0)
        } catch {
            return text("\(error)", error: true)
        }
    }

    private static func command(for name: String, _ a: [String: Any]) throws -> BrowserCommand {
        func string(_ key: String) -> String? { (a[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        func required(_ key: String) throws -> String {
            guard let value = string(key) else { throw NemsCLIMain.UsageError("\(name) needs “\(key)”") }
            return value
        }
        func target() throws -> BrowserTarget {
            if let role = string("role") { return .role(role: role, name: string("name")) }
            if let ref = string("ref") { return .ref(ref) }
            if let selector = string("selector") { return .selector(selector) }
            if let target = string("target") { return .parse(target) }
            throw NemsCLIMain.UsageError("\(name) needs “ref”, “selector” or “role”")
        }
        let verb: BrowserVerb
        switch name {
        case "browser_open": verb = .open(url: try required("url"))
        case "browser_snapshot": verb = .snapshot
        case "browser_click": verb = .click(try target())
        case "browser_type": verb = .type(try target(), text: a["text"] as? String ?? "")
        case "browser_press":
            let element: BrowserTarget? = string("ref").map { .ref($0) } ?? string("selector").map { .selector($0) }
            verb = .press(key: try required("key"), target: element)
        case "browser_find": verb = .find(role: try required("role"), name: string("name"))
        case "browser_wait_for":
            if let selector = string("selector") { verb = .waitForSelector(selector) } else { verb = .waitForText(try required("text")) }
        case "browser_screenshot":
            let element: BrowserTarget? = string("role") != nil || string("ref") != nil || string("selector") != nil || string("target") != nil ? try target() : nil
            verb = .screenshot(path: string("path").map(NemsCLIMain.absolutePath), target: element,
                               fullPage: a["full_page"] as? Bool ?? false, width: (a["width"] as? NSNumber)?.intValue)
        case "browser_console": verb = .console(all: a["all"] as? Bool ?? false, history: a["history"] as? Bool ?? false)
        case "browser_hover": verb = .hover(try target())
        case "browser_viewport":
            if a["reset"] as? Bool == true {
                verb = .resetViewport
            } else if let preset = string("preset") {
                guard let size = NemsCLIMain.viewportPresets[preset.lowercased()] else {
                    throw NemsCLIMain.UsageError("preset is one of \(NemsCLIMain.viewportPresets.keys.sorted().joined(separator: ", "))")
                }
                verb = .viewport(width: size.0, height: size.1)
            } else {
                verb = .viewport(width: (a["width"] as? NSNumber)?.intValue, height: (a["height"] as? NSNumber)?.intValue)
            }
        case "browser_emulate":
            if a["reset"] as? Bool == true {
                verb = .emulate(colorScheme: "auto", reducedMotion: "auto")
            } else {
                verb = .emulate(colorScheme: string("color_scheme")?.lowercased(), reducedMotion: string("reduced_motion")?.lowercased())
            }
        case "browser_eval": verb = .eval(script: try required("script"))
        case "browser_state_save": verb = .saveState(path: NemsCLIMain.absolutePath(try required("path")))
        case "browser_state_load": verb = .loadState(path: NemsCLIMain.absolutePath(try required("path")))
        case "browser_back": verb = .back
        case "browser_forward": verb = .forward
        case "browser_reload": verb = .reload
        case "browser_url": verb = .url
        default: throw NemsCLIMain.UsageError("unknown tool \(name)")
        }
        return BrowserCommand(
            verb: verb,
            pane: string("pane"),
            snapshotAfter: a["snapshot_after"] as? Bool ?? false,
            timeoutMs: (a["timeout_ms"] as? NSNumber)?.intValue
        )
    }

    private static var tools: [[String: Any]] {
        func property(_ type: String, _ description: String) -> [String: Any] { ["type": type, "description": description] }
        let pane = property("string", "A browser pane's handle; leave out for the one in your tab.")
        let snapshotAfter = property("boolean", "Answer with a snapshot of the page after the action.")
        let ref = property("string", "Element ref from the last snapshot, like e12.")
        let selector = property("string", "CSS selector, instead of a ref.")
        let role = property("string", "ARIA role (button, link, textbox…), instead of a ref.")
        let name = property("string", "Accessible name to go with role.")
        func simulatorTool(_ name: String, _ description: String, _ properties: [String: Any] = [:]) -> [String: Any] {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": [String]()]]
        }
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
            var properties = properties
            properties["pane"] = pane
            return ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required]]
        }
        return [
            tool("browser_open", "Load a URL in the browser pane of your Nems tab (opening the pane if needed).",
                 ["url": property("string", "Address to load; localhost:3000 works."), "snapshot_after": snapshotAfter, "timeout_ms": property("integer", "How long to wait for the page to load.")], required: ["url"]),
            tool("browser_snapshot", "The page as readable text, with interactive elements tagged e1, e2… to use as refs."),
            tool("browser_click", "Click an element.", ["ref": ref, "selector": selector, "role": role, "name": name, "snapshot_after": snapshotAfter]),
            tool("browser_type", "Replace the text of an input, text area or editable element.",
                 ["ref": ref, "selector": selector, "role": role, "name": name, "text": property("string", "The text to type."), "snapshot_after": snapshotAfter], required: ["text"]),
            tool("browser_press", "Press a key (Enter, Tab, Escape, ArrowDown, a…) on an element or the focused one.",
                 ["key": property("string", "Key name."), "ref": ref, "selector": selector, "snapshot_after": snapshotAfter], required: ["key"]),
            tool("browser_find", "Elements with an ARIA role and optionally an accessible name, with their refs.",
                 ["role": role, "name": name], required: ["role"]),
            tool("browser_wait_for", "Wait until the page shows some text, or an element matches a selector.",
                 ["text": property("string", "Text to wait for."), "selector": selector, "timeout_ms": property("integer", "Default 30000.")]),
            tool("browser_screenshot", "Take a PNG screenshot: what's in view, one element (ref, selector or role), or the whole page.",
                 ["path": property("string", "Where to save it; a new file if left out."), "ref": ref, "selector": selector, "role": role, "name": name,
                  "full_page": property("boolean", "The whole page, top to bottom, not only what's in view."),
                  "width": property("integer", "Lay the page out this many CSS pixels wide for the shot (768 for a tablet).")]),
            tool("browser_console", "Console errors and warnings since the page last loaded.",
                 ["all": property("boolean", "Every message, not only errors and warnings."),
                  "history": property("boolean", "Earlier page loads too, each marked.")]),
            tool("browser_hover", "Hover an element: its hover styles show, and hover scripts (tooltips, menus) run.",
                 ["ref": ref, "selector": selector, "role": role, "name": name, "snapshot_after": snapshotAfter]),
            tool("browser_viewport", "Lay the page out at a size in CSS pixels (like a phone or tablet) until reset. No arguments: the current size.",
                 ["width": property("integer", "CSS pixels, like 390."), "height": property("integer", "CSS pixels; the pane's height if left out."),
                  "preset": property("string", "phone (390×844), tablet (768×1024), laptop (1280×800) or desktop (1440×900)."),
                  "reset": property("boolean", "Back to the pane's own size.")]),
            tool("browser_emulate", "Make the page see a dark or light color scheme preference, or reduced motion. No arguments: what's set.",
                 ["color_scheme": property("string", "dark, light, or auto (the Mac's)."),
                  "reduced_motion": property("string", "reduce, no-preference, or auto (the Mac's)."),
                  "reset": property("boolean", "Both back to the Mac's settings.")]),
            tool("browser_eval", "Run JavaScript in the page and answer its result. The user approves it in Nems first.",
                 ["script": property("string", "JavaScript; the value of its last expression is the result (await works).")], required: ["script"]),
            tool("browser_state_save", "Save the workspace's cookies and the page's localStorage to a JSON file.", ["path": property("string", "File to write.")], required: ["path"]),
            tool("browser_state_load", "Restore cookies and localStorage saved with browser_state_save.", ["path": property("string", "File to read.")], required: ["path"]),
            tool("browser_back", "Go back.", ["snapshot_after": snapshotAfter]),
            tool("browser_forward", "Go forward.", ["snapshot_after": snapshotAfter]),
            tool("browser_reload", "Reload the page.", ["snapshot_after": snapshotAfter]),
            tool("browser_url", "The page's address and title."),
            simulatorTool("sim_open", "Show an iOS Simulator in a pane next to yours in Nems, booting it if needed. Then tap and type in it with Xcode's DeviceInteraction tools (MCP server `xcrun mcpbridge`), passing the UDID from sim_device.",
                          ["device": property("string", "A UDID or a name like \"iPhone 17 Pro\". Leave out for your tab's simulator, else the newest iPhone.")]),
            simulatorTool("sim_device", "The UDID and name of the iOS Simulator in your Nems tab: the deviceIdentifier for Xcode's DeviceInteractionStartSession."),
            simulatorTool("sim_list", "The iOS Simulators installed with Xcode."),
        ]
    }
}
