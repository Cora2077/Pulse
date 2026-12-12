import SwiftUI
import PulseCore

struct SyncConflictCard: View {
    let summary: FolderSyncController.ConflictSummary
    let isWorking: Bool
    let onChoose: (WatchlistSyncMerge.Choices) -> Void
    @State private var choices: WatchlistSyncMerge.Choices = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(PulseLocalization.localizedString("sync.conflict.detail", summary.count, String(summary.id.prefix(8))))
                .font(.caption).foregroundStyle(.orange)
            ForEach(summary.rows) { row in
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title).font(.caption.weight(.medium))
                    HStack(alignment: .top, spacing: 6) {
                        option(row, .local)
                        option(row, .remote)
                    }
                }
            }
            Text(PulseLocalization.localizedString("sync.conflict.warning"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
            .controlSize(.small)
        }
        .disabled(isWorking)
        .onChange(of: summary.rows) { _, _ in choices = [:] }
        .onChange(of: summary.id) { _, _ in choices = [:] }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func option(_ row: FolderSyncController.ConflictRow, _ side: WatchlistSyncMerge.ConflictResolution) -> some View {
        let selected = choices[row.id] == side
        let title = side == .local ? MainWorkspacePage.copy("本机", "Local") : MainWorkspacePage.copy("另一台 Mac", "Other Mac")
        return Button {
            choices[row.id] = side
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                Text(side == .local ? row.local : row.remote)
                    .monospacedDigit().multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption).padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var buttons: some View {
        if choices.isEmpty {
            Button(PulseLocalization.localizedString("sync.conflict.keepLocal")) { chooseAll(.local) }
                .accessibilityIdentifier("sync.conflict.local")
            Button(PulseLocalization.localizedString("sync.conflict.useRemote")) { chooseAll(.remote) }
                .accessibilityIdentifier("sync.conflict.remote")
        } else {
            Button(MainWorkspacePage.copy("清除选择", "Clear")) { choices = [:] }
            Button(MainWorkspacePage.copy("应用逐项选择", "Apply choices") + " (\(choices.count)/\(summary.count))") {
                onChoose(choices)
            }
            .disabled(choices.count != summary.count)
            .buttonStyle(.borderedProminent)
        }
    }

    private func chooseAll(_ side: WatchlistSyncMerge.ConflictResolution) {
        onChoose(Dictionary(uniqueKeysWithValues: summary.rows.map { ($0.id, side) }))
    }
}
