import AppKit

// A local, in-memory chat window for the open-conversation workflow. It has no network access and no real contacts.
// Usage: SyntheticChatAppFixture <directory> [normal|duplicate|delayed|late-duplicate|wrong-title|unfinished-draft]
// Receipts (counts and fixture-only text) go to <directory>/chat-receipts.jsonl.
// Writing a mode name to <directory>/chat-mode.txt resets the window to that mode.

struct ChatRow: Equatable {
    let id: String
    let name: String
    let detail: String
}

enum ChatModel {
    static let modes = ["normal", "duplicate", "delayed", "late-duplicate", "wrong-title", "unfinished-draft"]
    static let rows = [
        ChatRow(id: "family", name: "測試家庭群", detail: "synthetic group"),
        ChatRow(id: "lin", name: "測試小林", detail: "synthetic contact"),
        ChatRow(id: "lin-work", name: "測試小林（公司）", detail: "synthetic contact"),
        ChatRow(id: "blair", name: "Blair Fixture", detail: "synthetic contact"),
    ]
    static let twin = ChatRow(id: "lin-2", name: "測試小林", detail: "another synthetic contact")

    static func results(_ query: String, mode: String, settled: Bool) -> [ChatRow] {
        let all = mode == "duplicate" || (mode == "late-duplicate" && settled) ? rows + [twin] : rows
        return query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    static func delay(_ mode: String) -> TimeInterval { mode == "delayed" ? 2 : 0 }

    static func openedTitle(_ row: ChatRow, mode: String) -> String { mode == "wrong-title" ? "測試家庭群" : row.name }
}

final class ChatFixture: NSObject, NSApplicationDelegate, NSTextFieldDelegate, NSTextViewDelegate,
                         NSTableViewDataSource, NSTableViewDelegate {
    let directory: URL
    var mode: String
    var window: NSWindow!
    let search = NSTextField(), table = NSTableView(), title = NSTextField(labelWithString: "")
    let composer = NSTextView(), history = NSTextField(labelWithString: "")
    var shown: [ChatRow] = [], generation = 0, opened: ChatRow?

    init(directory: URL, mode: String) {
        self.directory = directory
        self.mode = mode
    }

    func receipt(_ event: String, _ fields: [String: Any] = [:]) {
        var object = fields
        object["event"] = event
        object["active"] = NSApp.isActive
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) else { return }
        data.append(10)
        let file = directory.appendingPathComponent("chat-receipts.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 560, y: 260, width: 860, height: 560),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Synthetic Chat"
        window.isReleasedWhenClosed = false
        // Stage Manager would otherwise shrink this window to a thumbnail, which cannot be captured in full.
        window.collectionBehavior = [.auxiliary, .canJoinAllApplications, .fullScreenAuxiliary]
        let view = window.contentView!
        search.frame = NSRect(x: 16, y: 512, width: 250, height: 28)
        search.placeholderString = "搜尋聊天和訊息"
        search.setAccessibilityLabel("搜尋聊天和訊息")
        search.font = .systemFont(ofSize: 14)
        search.delegate = self
        view.addSubview(search)
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.tableColumns[0].width = 240
        table.headerView = nil
        table.rowHeight = 54
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 250, height: 480))
        scroll.documentView = table
        view.addSubview(scroll)
        title.frame = NSRect(x: 300, y: 512, width: 520, height: 26)
        title.font = .boldSystemFont(ofSize: 17)
        view.addSubview(title)
        history.frame = NSRect(x: 300, y: 200, width: 520, height: 280)
        history.font = .systemFont(ofSize: 13)
        view.addSubview(history)
        composer.frame = NSRect(x: 300, y: 60, width: 430, height: 100)
        composer.font = .systemFont(ofSize: 14)
        composer.isRichText = false
        composer.setAccessibilityLabel("Message")
        composer.delegate = self
        view.addSubview(composer)
        let send = NSButton(title: "Send", target: self, action: #selector(sendPressed))
        send.frame = NSRect(x: 744, y: 60, width: 90, height: 32)
        view.addSubview(send)
        reset(mode)
        window.orderFrontRegardless()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.readMode() }
    }

    func readMode() {
        let file = directory.appendingPathComponent("chat-mode.txt")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ChatModel.modes.contains(next) { reset(next) }
    }

    func reset(_ next: String) {
        mode = next
        generation += 1
        opened = nil
        search.stringValue = ""
        window.makeFirstResponder(nil)
        composer.string = mode == "unfinished-draft" ? "尚未完成的草稿" : ""
        title.stringValue = ""
        history.stringValue = ""
        shown = ChatModel.results("", mode: mode, settled: false)
        table.reloadData()
        receipt("ready", ["mode": mode])
    }

    func controlTextDidChange(_ notification: Notification) {
        generation += 1
        let current = generation, query = search.stringValue
        receipt("search_changed", ["length": query.utf16.count])
        let update = { [weak self] in
            guard let self, self.generation == current else { return }
            self.shown = ChatModel.results(query, mode: self.mode, settled: false)
            self.table.reloadData()
        }
        let delay = ChatModel.delay(mode)
        if delay == 0 { update() } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: update) }
        if mode == "late-duplicate" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.generation == current else { return }
                self.shown = ChatModel.results(query, mode: self.mode, settled: true)
                self.table.reloadData()
            }
        }
    }

    func textDidChange(_ notification: Notification) {
        receipt("composer_changed", ["text": composer.string])
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { receipt("enter") }
        return false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54))
        let name = NSTextField(labelWithString: shown[row].name)
        name.font = .systemFont(ofSize: 14)
        name.frame = NSRect(x: 40, y: 27, width: 190, height: 20)
        let detail = NSTextField(labelWithString: shown[row].detail)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.frame = NSRect(x: 40, y: 7, width: 190, height: 16)
        cell.addSubview(name)
        cell.addSubview(detail)
        return cell
    }

    @objc func rowClicked() {
        guard shown.indices.contains(table.clickedRow) else { return }
        let row = shown[table.clickedRow]
        opened = row
        title.stringValue = ChatModel.openedTitle(row, mode: mode)
        history.stringValue = "\(row.name)\nsynthetic message"
        receipt("opened", ["id": row.id])
    }

    @objc func sendPressed() { receipt("send", ["length": composer.string.utf16.count]) }
}

@main
enum SyntheticChatAppFixture {
    static func selfTest() {
        precondition(ChatModel.results("測試小林", mode: "normal", settled: true).map(\.id) == ["lin", "lin-work"])
        precondition(ChatModel.results("測試小林", mode: "duplicate", settled: false).map(\.id) == ["lin", "lin-work", "lin-2"])
        precondition(ChatModel.results("測試小林", mode: "late-duplicate", settled: false).count == 2)
        precondition(ChatModel.results("測試小林", mode: "late-duplicate", settled: true).count == 3)
        precondition(ChatModel.openedTitle(ChatModel.rows[1], mode: "wrong-title") != ChatModel.rows[1].name)
        precondition(ChatModel.delay("delayed") > 0 && ChatModel.delay("normal") == 0)
        print("Synthetic chat fixture self-test passed")
    }

    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") { return selfTest() }
        let mode = arguments.count > 2 ? arguments[2] : "normal"
        guard arguments.count > 1, ChatModel.modes.contains(mode) else {
            FileHandle.standardError.write(Data("usage: SyntheticChatAppFixture <directory> [mode]\n".utf8))
            exit(2)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ChatFixture(directory: URL(fileURLWithPath: arguments[1], isDirectory: true), mode: mode)
        app.delegate = delegate
        app.run()
    }
}
