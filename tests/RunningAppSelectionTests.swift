import Foundation

@main
struct RunningAppSelectionTests {
    struct App: Equatable { let pid: Int; let bundleID: String?; let name: String? }

    static func main() {
        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            print(passed ? "PASS \(name)" : "FAIL \(name)")
            if !passed { failures += 1 }
        }
        let editor = App(pid: 1, bundleID: "com.example.Editor", name: "Editor")
        let secondCopy = App(pid: 2, bundleID: "com.example.Editor", name: "Editor")
        let sameName = App(pid: 3, bundleID: "org.other.Editor", name: "Editor")
        let namedLikeID = App(pid: 4, bundleID: "org.other.Trick", name: "com.example.Editor")
        let nameless = App(pid: 5, bundleID: nil, name: nil)
        func pids(_ query: String, _ apps: [App]) -> [Int] {
            RunningAppSelection.matches(query, in: apps, bundleID: \.bundleID, name: \.name).map(\.pid)
        }
        check("a bundle ID finds its app in any letter case", pids("COM.example.editor", [editor, sameName]) == [1])
        check("a name finds its app in any letter case", pids("eDITOR", [editor, nameless]) == [1])
        check("two copies of one app are both returned", pids("com.example.Editor", [editor, secondCopy]) == [1, 2])
        check("two apps with one name are both returned", pids("Editor", [editor, sameName]) == [1, 3])
        check("an app cannot take a bundle ID as its name to be chosen instead", pids("com.example.Editor", [namedLikeID, editor]) == [1])
        check("part of a name matches nothing", pids("Edit", [editor]).isEmpty && pids("com.example", [editor]).isEmpty)
        check("an app without a name or bundle ID matches nothing", pids("", [nameless]).isEmpty)
        if failures > 0 { exit(1) }
        print("All running app selection tests passed")
    }
}
