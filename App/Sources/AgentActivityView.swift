import AppKit
import SwiftUI

/// Lists the apps agents read or operated, from the security log every Helper writes.
struct AgentActivityView: View {
    @State private var summaries: [AgentAppUseSummary] = []
    @State private var unreadableLines = 0
    @State private var problem: String?
    private let log = AgentActivityLog.url(development: false)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem {
                Text(problem).foregroundStyle(.red)
            } else if unreadableLines > 0 {
                Text("\(unreadableLines) log lines could not be read, so this list may be incomplete.").foregroundStyle(.red)
            }
            if summaries.isEmpty {
                Text("No agent activity has been recorded.").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(summaries) {
                    TableColumn("App") { item in
                        VStack(alignment: .leading) {
                            if item.id == AgentAppUseSummary.controlReturnID {
                                Text("Requests to return control")
                            } else {
                                Text(verbatim: item.id.isEmpty ? String(localized: "Whole desktop") : item.name)
                            }
                            Text(verbatim: item.id.trimmingCharacters(in: .newlines)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TableColumn("Last Used") { Text($0.lastUsed, format: .dateTime.month().day().hour().minute().second()) }
                    TableColumn("Background Actions") { Text($0.backgroundActions, format: .number) }
                    TableColumn("Foreground Actions") { Text($0.desktopActions, format: .number) }
                    TableColumn("Reads") { Text($0.reads, format: .number) }
                    TableColumn("Agents") { Text(verbatim: $0.clients.sorted().joined(separator: ", ")) }
                }
            }
            HStack {
                Button("Refresh") { load() }
                Button("Show Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([log]) }
                    .disabled(summaries.isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 720, minHeight: 320)
        .onAppear { load() }
    }

    private func load() {
        do {
            let reading = try AgentActivityLog.read(from: log)
            summaries = AgentAppUseSummary.summaries(reading.entries)
            unreadableLines = reading.unreadableLines
            problem = nil
        } catch {
            problem = String(localized: "The agent activity log could not be read: \(error.localizedDescription)")
        }
    }
}
