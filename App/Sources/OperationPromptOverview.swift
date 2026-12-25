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
            MenuHeading(Text("Active Operations"))
            switch model.presentation {
            case .unavailable:
                MenuNote(Text("Active operations unavailable"))
            case let .available(activeCount, entries, omittedCount):
                MenuNote(Text("Active operations: \(activeCount)"))
                ForEach(Array(entries.enumerated()), id: \.offset) { item in
                    MenuNote(Text(verbatim: "\(item.element.clientName) · \(item.element.targetApp)"))
                    MenuNote(Text(item.element.location == .background ? "Background operation" : "Desktop operation"))
                }
                if omittedCount > 0 {
                    MenuNote(Text("\(omittedCount) more active operations"))
                }
            }
            Button("Refresh Active Operations") { model.refresh() }
        }
        .onAppear { model.refresh() }
    }
}
