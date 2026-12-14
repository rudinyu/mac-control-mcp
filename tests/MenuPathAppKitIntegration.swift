import AppKit
import Foundation

/// A local AppKit-shaped reader for the AX roles that MenuPathResolver expects.
/// It reads only an in-memory NSMenu tree and never creates or shows a window.
private enum AppKitMenuNode {
    case menu(NSMenu)
    case item(NSMenuItem)

    var object: AnyObject {
        switch self {
        case .menu(let menu): return menu
        case .item(let item): return item
        }
    }
}

private struct AppKitMenuPathReader: MenuPathNodeReader {
    typealias Node = AppKitMenuNode
    typealias Identity = ObjectIdentifier

    private let menuBar: NSMenu
    private let menuBarItemIdentities: Set<ObjectIdentifier>

    init(menuBar: NSMenu) {
        self.menuBar = menuBar
        self.menuBarItemIdentities = Set(menuBar.items.map(ObjectIdentifier.init))
    }

    func identity(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> ObjectIdentifier {
        try context.checkActive()
        return ObjectIdentifier(node.object)
    }

    func role(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> MenuPathRoleRead {
        try context.checkActive()
        switch node {
        case .menu(let menu):
            return .value(menu === menuBar ? "AXMenuBar" : "AXMenu")
        case .item(let item):
            let role = menuBarItemIdentities.contains(ObjectIdentifier(item)) ? "AXMenuBarItem" : "AXMenuItem"
            return .value(role)
        }
    }

    func label(of node: AppKitMenuNode, context: MenuPathReadContext) throws -> MenuPathLabelRead {
        try context.checkActive()
        switch node {
        case .menu(let menu): return .value(menu.title)
        case .item(let item): return .value(item.title)
        }
    }

    func children(of node: AppKitMenuNode,
                  maximumCount: Int,
                  context: MenuPathReadContext) throws -> MenuPathChildrenRead<AppKitMenuNode> {
        try context.checkActive()
        switch node {
        case .menu(let menu):
            let items = menu.items
            guard items.count <= maximumCount else {
                return .exceededLimit(observedAtLeast: items.count)
            }
            return .complete(items.map { .item($0) })
        case .item(let item):
            guard let submenu = item.submenu else { return .complete([]) }
            return .complete([.menu(submenu)])
        }
    }
}

private struct AppKitMenuFixture {
    let menuBar: NSMenu
    let fileItem: NSMenuItem
    let exportItem: NSMenuItem
    let moreItem: NSMenuItem
    let recentItem: NSMenuItem

    init() {
        let menuBar = NSMenu(title: "Synthetic Main Menu")
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let fileMenu = NSMenu(title: "File")
        let exportItem = NSMenuItem(title: "Export", action: nil, keyEquivalent: "")
        let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu(title: "More")
        let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")

        fileItem.submenu = fileMenu
        moreItem.submenu = moreMenu
        menuBar.addItem(fileItem)
        fileMenu.addItem(exportItem)
        fileMenu.addItem(moreItem)
        moreMenu.addItem(recentItem)

        self.menuBar = menuBar
        self.fileItem = fileItem
        self.exportItem = exportItem
        self.moreItem = moreItem
        self.recentItem = recentItem
    }
}

@main
private struct MenuPathAppKitIntegration {
    static func main() throws {
        try testMenuPathResolverAgainstInMemoryAppKitMenus()
        print("MenuPathAppKitIntegration passed: MenuPathResolver used by mac_menu_resolve resolved File → Export and File → More → Recent in an in-memory NSMenu fixture. This does not call the production AX/MCP adapter; MenuPathAXIntegration remains the opt-in coverage for real AX/MCP behavior.")
    }

    private static func testMenuPathResolverAgainstInMemoryAppKitMenus() throws {
        let fixture = AppKitMenuFixture()
        let root = AppKitMenuNode.menu(fixture.menuBar)
        let reader = AppKitMenuPathReader(menuBar: fixture.menuBar)
        let resolver = MenuPathResolver()

        let exportResult = resolver.resolve(["File", "Export"], from: root, using: reader)
        guard case .success(let exportPath) = exportResult,
              exportPath.steps.map(\.component) == ["File", "Export"],
              exportPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem"],
              exportPath.identities == [ObjectIdentifier(fixture.fileItem), ObjectIdentifier(fixture.exportItem)],
              let exportTarget = exportPath.target,
              case .item(let matchedExport) = exportTarget,
              matchedExport === fixture.exportItem else {
            throw FixtureFailure("The AppKit File → Export menu path did not resolve to the exact NSMenuItem leaf.")
        }

        let nestedResult = resolver.resolve(["File", "More", "Recent"], from: root, using: reader)
        guard case .success(let nestedPath) = nestedResult,
              nestedPath.steps.map(\.component) == ["File", "More", "Recent"],
              nestedPath.steps.map(\.role) == ["AXMenuBarItem", "AXMenuItem", "AXMenuItem"],
              nestedPath.identities == [ObjectIdentifier(fixture.fileItem),
                                        ObjectIdentifier(fixture.moreItem),
                                        ObjectIdentifier(fixture.recentItem)],
              let nestedTarget = nestedPath.target,
              case .item(let matchedRecent) = nestedTarget,
              matchedRecent === fixture.recentItem else {
            throw FixtureFailure("The AppKit nested File → More → Recent path did not resolve to the exact NSMenuItem leaf.")
        }

        let missingResult = resolver.resolve(["File", "Missing"], from: root, using: reader)
        guard case .failure(let missingFailure) = missingResult,
              missingFailure.issue == .noMatch,
              missingFailure.resolvedPrefix.map(\.component) == ["File"] else {
            throw FixtureFailure("An absent AppKit menu item did not fail closed at the resolved File prefix.")
        }
    }
}

private struct FixtureFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
