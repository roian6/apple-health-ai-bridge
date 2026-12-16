import SwiftUI

struct DataScopeView: View {
    @ObservedObject private var viewModel: HealthBridgeCompanionViewModel

    init(viewModel: HealthBridgeCompanionViewModel) {
        _viewModel = ObservedObject(wrappedValue: viewModel)
    }

    var body: some View {
        Form {
            Section {
                Button {
                    Task { await viewModel.requestHealthPermissions() }
                } label: {
                    Label(
                        viewModel.isRequestingHealthPermissions
                            ? "Requesting Health Access..."
                            : "Request Health Access",
                        systemImage: "heart.text.square"
                    )
                }
                .disabled(viewModel.isRequestingHealthPermissions)

                if !viewModel.healthPermissionNotice.isEmpty {
                    InlineNotice(
                        message: viewModel.isRequestingHealthPermissions || viewModel.healthPermissionNoticeIsError
                            ? viewModel.healthPermissionNotice
                            : "Access request finished.",
                        systemImage: viewModel.healthPermissionNoticeIsError
                            ? "exclamationmark.triangle.fill"
                            : "info.circle.fill",
                        tint: viewModel.healthPermissionNoticeIsError ? .orange : .blue
                    )
                }

                DisclosureGroup("About Health access") {
                    Group {
                        Text(viewModel.healthPermissionScopeSummary)
                        if !viewModel.healthPermissionNotice.isEmpty
                            && !viewModel.healthPermissionNoticeIsError {
                            Text(viewModel.healthPermissionNotice)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Apple Health access")
            } footer: {
                Text("A completed request does not confirm which read permissions you granted.")
                HealthAccessReviewPath()
            }

            Section {
                DisclosureGroup("Missing Sleep?") {
                    Text("1. Check that Apple Health shows a Sleep record for that date.")
                    Text("2. Review Sleep access for Health Bridge using the path above.")
                    Text("3. Unlock your iPhone and open Health Bridge.")
                    Text("4. Tap Sync Now and wait for confirmation.")
                    Text("5. Compare the latest Sleep date on your receiver with Apple Health.")
                    Text("A missing record doesn’t mean you slept zero hours.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Requested range", selection: Binding(
                    get: { viewModel.healthHistoryDepthOptionID },
                    set: { viewModel.setHealthHistoryDepthOption($0) }
                )) {
                    ForEach(viewModel.healthHistoryDepthRows) { row in
                        Text(row.title).tag(row.id)
                    }
                }
                .disabled(!viewModel.canChangeHealthHistoryDepth)

                VStack(alignment: .leading, spacing: 4) {
                    if let selectedRow = viewModel.healthHistoryDepthRows.first(where: \.isSelected) {
                        Text(selectedRow.detail)
                    }
                    Text("Limits vary by data type.")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } header: {
                Text("History")
            } footer: {
                Text("After you widen this range, a sync can send older records.")
            }
        }
        .navigationTitle("Health Data")
    }
}

struct HealthAccessReviewPath: View {
    var body: some View {
        Text("Review access in Health → profile → Privacy → Apps → Health Bridge.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
