import SwiftUI

@MainActor
private final class OperationPromptOverviewModel: ObservableObject {
    @Published private(set) var presentation = OperationPromptOverviewPresentation.unavailable

    func refresh() {
        presentation = OperationPromptOverviewPolicy.read()
    }
}

struct OperationPromptOverviewMenuSection: View {
    @StateObject private var model = OperationPromptOverviewModel()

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
