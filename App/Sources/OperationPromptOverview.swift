import SwiftUI

@MainActor
final class OperationPromptOverviewModel: ObservableObject {
    static let shared = OperationPromptOverviewModel()
    private static let refreshInterval: TimeInterval = 0.75

    @Published private(set) var presentation = OperationPromptOverviewPresentation.unavailable
    private var refreshTimer: Timer?

    var activeOperationCount: Int {
        OperationPromptOverviewPolicy.activeOperationCount(in: presentation)
    }

    var hasActiveOperations: Bool { activeOperationCount > 0 }

    private init() {
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    func refresh() {
        let updated = OperationPromptOverviewPolicy.read()
        guard updated != presentation else { return }
        presentation = updated
    }
}

struct OperationPromptOverviewMenuSection: View {
    @ObservedObject private var model = OperationPromptOverviewModel.shared

    var body: some View {
        Section {
            switch model.presentation {
            case .unavailable:
                Text("Active operations unavailable")
            case let .available(activeCount, entries, omittedCount):
                Text("Active operations: \(activeCount)")
                ForEach(Array(entries.enumerated()), id: \.offset) { item in
                    Text(verbatim: "\(item.element.clientName) · \(item.element.targetApp)")
                    Text(item.element.location == .background ? "Background operation" : "Desktop operation")
                }
                if omittedCount > 0 {
                    Text("\(omittedCount) more active operations")
                }
            }
            Button("Refresh Active Operations") { model.refresh() }
        } header: {
            Text("Active Operations")
        }
        .onAppear { model.refresh() }
    }
}
