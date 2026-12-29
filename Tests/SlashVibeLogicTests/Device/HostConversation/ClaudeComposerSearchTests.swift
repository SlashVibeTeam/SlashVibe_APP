import AppKit
import Testing
@testable import SlashVibeInfrastructure

/// Contract: docs/modules/Device/links/controller-input-interface.md, "P4 semantic action reporting interface".
@MainActor
@Suite
struct ClaudeComposerSearchTests {
    @MainActor
    private final class Tree {
        struct Node {
            var role = kAXGroupRole
            var classes: [String] = []
            var url: URL?
            var frame: CGRect?
            var editable = false
            var children: [AXUIElement] = []
        }
        var nodes: [pid_t: Node] = [:]
        let windowFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let bodyFrame = CGRect(x: 300, y: 80, width: 650, height: 500)

        func add(_ node: Node) -> AXUIElement {
            let id = pid_t(910_000 + nodes.count)
            nodes[id] = node
            return AXUIElementCreateApplication(id)
        }

        func id(_ element: AXUIElement) -> pid_t {
            var pid: pid_t = 0
            precondition(AXUIElementGetPid(element, &pid) == .success)
            return pid
        }

        lazy var search = ClaudeComposerSearch(attribute: { [unowned self] element, key in
            guard let node = nodes[id(element)] else { return nil }
            switch key {
            case kAXRoleAttribute: return node.role as NSString
            case "AXDOMClassList": return node.classes as NSArray
            case kAXURLAttribute: return node.url as NSURL?
            case kAXChildrenAttribute: return node.children as NSArray
            default: return nil
            }
        }, frame: { [unowned self] in nodes[id($0)]?.frame },
        valueIsSettable: { [unowned self] in nodes[id($0)]?.editable == true })

        /// A session window whose history holds `history` nodes, among them an editable code editor.
        func window(history: Int, extraComposer: Bool = false) -> (window: AXUIElement, composer: AXUIElement) {
            let editor = add(.init(role: kAXTextAreaRole, frame: CGRect(x: 320, y: 200, width: 600, height: 100), editable: true))
            let messages = (0..<history).map { _ in add(.init(frame: bodyFrame)) } + [editor]
            let scroll = add(.init(classes: ["overflow-y-auto"], frame: bodyFrame, children: messages))
            let body = add(.init(classes: ["epitaxy-chat-panel-body"], frame: bodyFrame, children: [scroll]))
            let composer = add(.init(role: kAXTextAreaRole, frame: CGRect(x: 320, y: 650, width: 600, height: 100), editable: true))
            var children = [body, composer]
            if extraComposer {
                children.append(add(.init(role: kAXTextAreaRole, frame: CGRect(x: 320, y: 600, width: 600, height: 40), editable: true)))
            }
            let web = add(.init(role: "AXWebArea", url: URL(string: "https://claude.ai/epitaxy/local_gui"), children: children))
            return (add(.init(role: kAXWindowRole, frame: windowFrame, children: [web])), composer)
        }
    }

    @Test(.bug(id: "claude-open-composer-timeout", "Opening a long Claude session from the Screen failed after 4 s: the composer search ran out on the history"))
    func aLongConversationStillYieldsItsSingleComposer() throws {
        let tree = Tree()
        let target = tree.window(history: 3_000)
        let composers = try #require(tree.search.composers(in: target.window, guiSessionID: "gui"))
        #expect(composers.count == 1 && composers.first.map { CFEqual($0, target.composer) } == true)
    }

    @Test func anotherSessionOrASecondComposerIsNotTakenAsTheInput() {
        let tree = Tree()
        #expect(tree.search.composers(in: tree.window(history: 10).window, guiSessionID: "other")?.isEmpty == true)
        #expect(tree.search.composers(in: tree.window(history: 10, extraComposer: true).window, guiSessionID: "gui")?.count == 2)
    }

    @Test func theFoundComposerLosesFocusPermissionWhenItsWindowSessionOrForegroundChanges() throws {
        let tree = Tree()
        let app = tree.add(.init())
        let target = tree.window(history: 1)
        let other = tree.window(history: 1)
        let web = try #require(tree.nodes[tree.id(target.window)]?.children.first)
        func mayFocus(window: AXUIElement, frontmost: Bool) -> Bool {
            let search = ClaudeComposerSearch(attribute: { node, key in
                switch key {
                case kAXFrontmostAttribute: return frontmost as NSNumber
                case kAXFocusedWindowAttribute: return window
                case kAXParentAttribute: return web
                default: return tree.search.attribute(node, key)
                }
            }, frame: tree.search.frame, valueIsSettable: tree.search.valueIsSettable)
            return search.canFocus(target.composer, in: target.window, app: app, guiSessionID: "gui")
        }
        #expect(mayFocus(window: target.window, frontmost: true))
        #expect(!mayFocus(window: other.window, frontmost: true))
        #expect(!mayFocus(window: target.window, frontmost: false))
        tree.nodes[tree.id(web)]?.url = URL(string: "https://claude.ai/epitaxy/local_other")
        #expect(!mayFocus(window: target.window, frontmost: true))
    }
}
