import SwiftUI

@MainActor
final class OperationPromptOverviewModel: ObservableObject {
    static let shared = OperationPromptOverviewModel()

    @Published private(set) var presentation = OperationPromptOverviewPresentation.unavailable
    private var refreshTimer: Timer?
    private var consecutiveUnavailablePolls = 0

    var activeOperationCount: Int {
        OperationPromptOverviewPolicy.activeOperationCount(in: presentation)
    }

    var hasActiveOperations: Bool { activeOperationCount > 0 }

    private init() {
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: OperationPromptIndicatorPolicy.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
    }

    /// Shows the registry exactly as it reads now, for opening the menu and the refresh button.
    func refresh() {
        let updated = OperationPromptOverviewPolicy.read()
        consecutiveUnavailablePolls = updated == .unavailable
            ? OperationPromptIndicatorPolicy.unavailablePollsBeforeReporting : 0
        publish(updated)
    }

    private func poll() {
        let polled = OperationPromptOverviewPolicy.read()
        consecutiveUnavailablePolls = polled == .unavailable
            ? min(consecutiveUnavailablePolls + 1, OperationPromptIndicatorPolicy.unavailablePollsBeforeReporting) : 0
        publish(OperationPromptIndicatorPolicy.presentation(
            current: presentation, polled: polled, consecutiveUnavailablePolls: consecutiveUnavailablePolls))
    }

    private func publish(_ updated: OperationPromptOverviewPresentation) {
        guard updated != presentation else { return }
        presentation = updated
    }
}

struct OperationPromptOverviewMenuSection: View {
    @ObservedObject private var model = OperationPromptOverviewModel.shared

    var body: some View {
        Section {
            MenuHeading(Text("Active Operations"), notes: notes)
            Button("Refresh Active Operations") { model.refresh() }
        }
        .onAppear { model.refresh() }
    }

    private var notes: [String] {
        guard case let .available(activeCount, entries, omittedCount) = model.presentation else {
            return [String(localized: "Active operations unavailable")]
        }
        var notes = [String(localized: "Active operations: \(activeCount)")]
        for entry in entries {
            notes.append("\(entry.clientName) · \(entry.targetApp)")
            notes.append(entry.location == .background ? String(localized: "Background operation") : String(localized: "Desktop operation"))
        }
        if omittedCount > 0 { notes.append(String(localized: "\(omittedCount) more active operations")) }
        return notes
    }
}
