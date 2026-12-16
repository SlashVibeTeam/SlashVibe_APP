import Cocoa

// This developer tool only operates on the desktop harness's isolated mock session.
func finish(_ message: String) -> Never {
    print(message)
    exit(message == "pressed" || message == "ready" ? 0 : 1)
}

func attribute(_ element: AXUIElement, _ key: String) -> AnyObject? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &result)
    return result
}

func isTestProcess(_ pid: Int32, home: String) throws -> Bool {
    guard home.range(of: #"^/private/tmp/sv-e2e-[a-z0-9_]+$"#, options: .regularExpression) != nil,
          NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.openai.codex"
    else { return false }
    let pipe = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-ww", "-p", String(pid), "-o", "command="]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let args = String(decoding: data, as: UTF8.self).split(separator: " ")
    return process.terminationStatus == 0 && args.contains("--user-data-dir=\(home)/profile"[...])
        && args.contains("--remote-debugging-pipe") && args.contains("--use-mock-keychain")
}

guard AXIsProcessTrusted() else { finish("Accessibility permission required for SlashVibe Screen Probe") }
let args = CommandLine.arguments
if args.count == 1 { finish("ready") }
guard args.count == 4, let pid = Int32(args[1]), try isTestProcess(pid, home: args[2]),
      ["Beta", "Deny", "Allow once"].contains(args[3]) else { finish("unsupported target") }

let label = args[3]
let marker = label == "Beta" ? "Which test project?" : "May I print SV_DESKTOP_MARKER?"
var providerVisible = false
var promptVisible = false
var matches: [AXUIElement] = []
var visited = 0

func inspect(_ node: AXUIElement, depth: Int) {
    visited += 1
    guard depth < 80, visited < 3000 else { finish("tree too large") }
    let role = attribute(node, "AXRole") as? String ?? ""
    let values = ["AXTitle", "AXDescription", "AXValue"].compactMap { attribute(node, $0) as? String }
    if values.contains("SlashVibe end-to-end mock") { providerVisible = true }
    if values.contains(marker) { promptVisible = true }
    if ["AXButton", "AXRadioButton"].contains(role),
       values.contains(where: { $0.components(separatedBy: .newlines).first == label }),
       attribute(node, "AXEnabled") as? Bool == true {
        matches.append(node)
    }
    for child in attribute(node, "AXChildren") as? [AXUIElement] ?? [] {
        inspect(child, depth: depth + 1)
    }
}

let app = AXUIElementCreateApplication(pid)
guard let windows = attribute(app, "AXWindows") as? [AXUIElement], windows.count == 1 else {
    finish("expected one test window")
}
inspect(windows[0], depth: 0)
guard providerVisible, promptVisible, matches.count == 1 else {
    finish("test window mismatch provider=\(providerVisible) prompt=\(promptVisible) matches=\(matches.count) nodes=\(visited)")
}
let result = AXUIElementPerformAction(matches[0], kAXPressAction as CFString)
guard result == .success else { finish("AXPress failed \(result.rawValue)") }
finish("pressed")
