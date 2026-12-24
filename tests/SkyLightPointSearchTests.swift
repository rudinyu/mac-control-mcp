import Foundation

private final class Node {
    let name: String
    let place: SkyLightPointSearch.Placement
    let children: [Node]?   // nil: cannot be read
    init(_ name: String, _ place: SkyLightPointSearch.Placement, _ children: [Node]? = []) {
        self.name = name; self.place = place; self.children = children
    }
}

@main
struct SkyLightPointSearchTests {
    private static func find(_ children: [Node]?, nodeLimit: Int = 100, depthLimit: Int = 32,
                             expired: Bool = false) throws -> String? {
        try SkyLightPointSearch.element(
            at: Node("window", .covers, children), nodeLimit: nodeLimit, depthLimit: depthLimit,
            expired: { expired }, same: { $0 === $1 }, placement: { $0.place },
            isList: { $0.name == "list" },
            children: { node in node.children.map { .read($0) } ?? .unreadable })?.name
    }

    private static func expect(_ name: String?, _ children: [Node], depthLimit: Int = 32, line: UInt = #line) throws {
        let found = try find(children, depthLimit: depthLimit)
        precondition(found == name, "line \(line): found \(found ?? "nil")")
    }

    private static func refused(_ label: String, _ kind: FailureKind, _ children: [Node]?, nodeLimit: Int = 100,
                                expired: Bool = false) throws {
        do {
            let found = try find(children, nodeLimit: nodeLimit, expired: expired)
            preconditionFailure("\(label): accepted \(found ?? "nil")")
        } catch let failure as ToolFailure {
            precondition(failure.kind == kind, "\(label): \(failure.kind)")
        }
    }

    static func main() throws {
        func field() -> Node { Node("field", .covers) }
        func deadRow(_ place: SkyLightPointSearch.Placement = .unknown) -> Node { Node("dead", place, nil) }

        // Everything readable: the deepest control, or nothing.
        try expect("field", [Node("group", .covers, [field()]), Node("other", .away)])
        try expect(nil, [Node("other", .away)])
        // A child can lie outside its parent, and a parent may have no usable frame.
        try expect("field", [Node("away", .away, [field()])])
        try expect("field", [Node("unknown", .unknown, [field()])])

        // LINE: a list elsewhere holds unreadable rows; the search field is a separate control.
        for place in [SkyLightPointSearch.Placement.unknown, .away] {
            try expect("field", [Node("split", .covers, [Node("list", .away, [deadRow(place)]), field()])])
            try expect("field", [Node("split", .covers, [field(), Node("list", .away, [deadRow(place)])])])
            // A readable row in the same list as an unreadable one.
            try expect("row", [Node("list", .covers, [deadRow(place), Node("row", .covers)])])
            // Only a container is known at the point: the unreadable element could be what is clicked.
            try refused("container of an unreadable row", .appUnresponsive, [Node("list", .covers, [deadRow(place)])])
            try refused("outer container", .appUnresponsive,
                        [Node("split", .covers, [Node("list", .away, [deadRow(place)])])])
            try refused("nothing found", .appUnresponsive, [Node("list", .away, [deadRow(place)])])
        }
        try refused("unreadable at the point", .appUnresponsive, [deadRow(.covers), Node("group", .covers, [field()])])
        try refused("unreadable row at the point", .appUnresponsive, [Node("list", .covers, [deadRow(.covers)])])
        try refused("unreadable window", .appUnresponsive, nil)

        // The unreadable element sits inside a readable row.
        try expect("row", [Node("list", .covers, [Node("other row", .away, [deadRow()]), Node("row", .covers)])])
        try refused("child of the clicked row", .appUnresponsive,
                    [Node("list", .covers, [Node("row", .covers, [deadRow()])])])

        // An unreadable overlay may hide a password field above a readable control.
        for place in [SkyLightPointSearch.Placement.unknown, .away] {
            try refused("overlay", .appUnresponsive, [field(), Node("overlay", place, [deadRow()])])
            try refused("overlay itself", .appUnresponsive, [field(), deadRow(place)])
        }
        try refused("list without a usable frame", .appUnresponsive, [field(), Node("list", .unknown, [deadRow()])])
        try refused("list over another control", .staleScreenshot,
                    [Node("group", .covers, [Node("inner", .covers, [field()])]), Node("list", .covers, [deadRow()])])
        try refused("list at the point beside its own control", .appUnresponsive,
                    [Node("split", .covers, [Node("list", .away, [deadRow()]), field()]), Node("overlay", .unknown, nil)])

        precondition(SkyLightPointSearch.isList(role: "AXList") && !SkyLightPointSearch.isList(role: "AXGroup")
                     && !SkyLightPointSearch.isList(role: nil))
        precondition(SkyLightPointSearch.gaveNoAnswer(elapsed: 0.25, timeout: 0.25)
                     && !SkyLightPointSearch.gaveNoAnswer(elapsed: 0.01, timeout: 0.25))
        try expect("group", [Node("group", .covers, [field()])], depthLimit: 1)

        // Unchanged limits.
        try refused("overlap", .staleScreenshot, [field(), Node("group", .covers, [field()])])
        try refused("same depth", .staleScreenshot, [field(), field()])
        try refused("too many elements", .appUnresponsive, [field(), field()], nodeLimit: 2)
        try refused("deadline", .appUnresponsive, [field()], expired: true)

        print("SkyLight point search tests passed")
    }
}
