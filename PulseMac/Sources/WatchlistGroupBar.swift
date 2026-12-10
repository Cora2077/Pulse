import SwiftUI
import AppKit
import PulseCore
import UniformTypeIdentifiers

/// Compact, keyboard-addressable tag navigation for the menu-bar popover.
struct WatchlistGroupBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isDisabled: Bool
    var showsSelection = true
    var usesGlass = false
    let onSelect: (UUID) -> Void

    @State private var isCreating = false
    @State private var editingGroupID: UUID?
    @State private var nameDraft = ""
    @State private var nameHasError = false
    @State private var draggingGroupID: UUID?
    @State private var visibleGroupIDs: Set<UUID> = []
    @State private var shouldAnimateNextSelectionScroll = false
    @State private var barHovering = false
    @State private var lensGroupID: UUID?
    @FocusState private var nameFieldFocused: Bool

    private var selectedGroupID: UUID? {
        showsSelection ? appState.sharedWatchlist.selectedGroupID : nil
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Array(appState.sharedWatchlist.groups.enumerated()), id: \.element.id) { index, group in
                        if editingGroupID == group.id {
                            nameField
                                .id(group.id)
                        } else {
                            WatchlistGroupTab(
                                name: group.name,
                                isSelected: selectedGroupID == group.id,
                                usesGlass: usesGlass,
                                shortcutNumber: index < 9 ? index + 1 : nil
                            ) { pointerInitiated in
                                shouldAnimateNextSelectionScroll =
                                    pointerInitiated
                                    && !reduceMotion
                                    && appState.sharedWatchlist.selectedGroupID != group.id
                                cancelEditing()
                                onSelect(group.id)
                            }
                            .id(group.id)
                            .anchorPreference(key: GroupTabBounds.self, value: .bounds) {
                                usesGlass ? [group.id: $0] : [:]
                            }
                            .onScrollVisibilityChangeCompat(threshold: 0.9) { isVisible in
                                if isVisible {
                                    visibleGroupIDs.insert(group.id)
                                } else {
                                    visibleGroupIDs.remove(group.id)
                                }
                            }
                            .opacity(draggingGroupID == group.id ? 0.5 : 1)
                            .onDrag {
                                draggingGroupID = group.id
                                return NSItemProvider(object: group.id.uuidString as NSString)
                            }
                            .onDrop(
                                of: [UTType.plainText],
                                delegate: WatchlistGroupDropDelegate(
                                    destinationID: group.id,
                                    draggingGroupID: $draggingGroupID,
                                    move: appState.sharedWatchlist.moveGroup
                                )
                            )
                            .contextMenu {
                                Button(PulseLocalization.localizedString("watchlist.group.new")) {
                                    beginCreating()
                                }
                                Button(PulseLocalization.localizedString("watchlist.group.rename")) {
                                    beginRenaming(group)
                                }
                                Divider()
                                // The row's axis is a per-group choice, so the switch
                                // belongs on the group tab: a user reading two markets
                                // side by side is already looking at the tab they want
                                // to change, and a settings page would separate the
                                // control from the thing it changes.
                                Button(timeAxisTitle(for: group)) {
                                    appState.sharedWatchlist.setChinaAligned(
                                        !appState.sharedWatchlist.isChinaAligned(group.id),
                                        for: group.id
                                    )
                                }
                                if appState.sharedWatchlist.groups.count > 1 {
                                    Divider()
                                    Button(
                                        PulseLocalization.localizedString("watchlist.group.delete"),
                                        role: .destructive
                                    ) {
                                        deleteGroup(group)
                                    }
                                }
                            }
                        }
                    }

                    if isCreating {
                        nameField
                    } else {
                        // Hover-revealed: a standing plus at the end of the tabs
                        // reads as "add symbol", which the search field owns.
                        // Creating a list is occasional, so the affordance only
                        // surfaces while the pointer is in the strip; the tab
                        // context menu carries a permanent "New List" entry.
                        Button(action: beginCreating) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                                .opacity(barHovering ? 1 : 0)
                        }
                        .buttonStyle(.pressable)
                        .animation(.easeOut(duration: 0.15), value: barHovering)
                        .help(PulseLocalization.localizedString("watchlist.group.new"))
                        .accessibilityLabel(PulseLocalization.localizedString("watchlist.group.new"))
                    }
                }
                .padding(.horizontal, 1)
                .overlayPreferenceValue(GroupTabBounds.self) { bounds in
                    GeometryReader { geometry in
                        if let lensGroupID, let anchor = bounds[lensGroupID] {
                            GroupSelectionLens(target: geometry[anchor])
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .scrollIndicators(.hidden)
            .background {
                if usesGlass {
                    Capsule().fill(Color.primary.opacity(0.045))
                }
            }
            .onHover { barHovering = $0 }
            .onAppear { scrollToSelectedGroup(using: proxy) }
            .onChange(of: appState.sharedWatchlist.selectedGroupID) { _, _ in
                scrollToSelectedGroup(using: proxy)
            }
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .frame(height: 24)
        .onChange(of: selectedGroupID, initial: true) { oldID, newID in
            guard usesGlass else { return }
            let canSlide = !reduceMotion && oldID != newID
                && oldID.map(visibleGroupIDs.contains) == true
                && newID.map(visibleGroupIDs.contains) == true
            // The store changes groups with animations disabled to keep the rows still.
            withAnimation(canSlide ? .spring(duration: 0.32, bounce: 0.15) : nil) {
                lensGroupID = newID
            }
        }
    }

    private var nameField: some View {
        TextField(PulseLocalization.localizedString("watchlist.group.namePlaceholder"), text: $nameDraft)
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(width: 92, height: 22)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        nameHasError
                            ? Color.red.opacity(0.75)
                            : Color(nsColor: .separatorColor).opacity(0.35),
                        lineWidth: 0.5
                    )
            }
            .focused($nameFieldFocused)
            .onSubmit { commitName() }
            .onExitCommand { cancelEditing() }
            .help(nameHasError ? PulseLocalization.localizedString("watchlist.group.nameError") : "")
    }

    private func beginCreating() {
        editingGroupID = nil
        isCreating = true
        nameDraft = ""
        nameHasError = false
        focusNameField()
    }

    private func beginRenaming(_ group: WatchlistGroup) {
        isCreating = false
        editingGroupID = group.id
        nameDraft = group.name
        nameHasError = false
        focusNameField()
    }

    private func deleteGroup(_ group: WatchlistGroup) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            _ = appState.sharedWatchlist.deleteGroup(group.id)
        }
    }

    private func focusNameField() {
        Task { @MainActor in nameFieldFocused = true }
    }

    /// The menu item names the action the user gets by choosing it, so the label
    /// always describes what the click does rather than the state it is in. A
    /// menu whose item reads as a state and acts as a toggle is the one thing
    /// users reliably misread.
    private func timeAxisTitle(for group: WatchlistGroup) -> String {
        appState.sharedWatchlist.isChinaAligned(group.id)
            ? PulseLocalization.localizedString("watchlist.group.timeAxis.off")
            : PulseLocalization.localizedString("watchlist.group.timeAxis.on")
    }

    private func scrollToSelectedGroup(using proxy: ScrollViewProxy) {
        guard let selectedGroupID = appState.sharedWatchlist.selectedGroupID else { return }

        guard !visibleGroupIDs.contains(selectedGroupID) else {
            shouldAnimateNextSelectionScroll = false
            return
        }

        if shouldAnimateNextSelectionScroll && !reduceMotion {
            withAnimation(.timingCurve(0.77, 0, 0.175, 1, duration: 0.18)) {
                proxy.scrollTo(selectedGroupID, anchor: .center)
            }
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(selectedGroupID, anchor: .center)
            }
        }
        shouldAnimateNextSelectionScroll = false
    }

    private func commitName() {
        let succeeded: Bool
        if isCreating {
            // Creation is an occasional, direct action. If the new tag lands
            // outside the viewport, a short scroll helps reveal the result.
            shouldAnimateNextSelectionScroll = !reduceMotion
            succeeded = appState.sharedWatchlist.createGroup(named: nameDraft) != nil
        } else if let editingGroupID {
            succeeded = appState.sharedWatchlist.renameGroup(editingGroupID, to: nameDraft)
        } else {
            return
        }
        guard succeeded else {
            shouldAnimateNextSelectionScroll = false
            nameHasError = true
            focusNameField()
            return
        }
        cancelEditing()
    }

    private func cancelEditing() {
        isCreating = false
        editingGroupID = nil
        nameDraft = ""
        nameHasError = false
        nameFieldFocused = false
    }
}

private struct GroupTabBounds: PreferenceKey {
    static let defaultValue: [UUID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// The lens sits above the labels while it slides so the glass can refract them.
private struct GroupSelectionLens: View, @MainActor Animatable {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let target: CGRect
    var centerX: CGFloat
    var width: CGFloat

    init(target: CGRect) {
        self.target = target
        centerX = target.midX
        width = target.width
    }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(centerX, width) }
        set { (centerX, width) = (newValue.first, newValue.second) }
    }

    var body: some View {
        let distance = abs(centerX - target.midX) + abs(width - target.width)
        let swell = min(distance / 38, 1)

        Group {
            if #available(macOS 26, *), distance > 0.7, !reduceTransparency {
                Color.clear
                    .frame(width: max(0, width * (1 + 0.09 * swell)), height: target.height + 2 * swell)
                    .glassEffect(.clear, in: .capsule)
            } else {
                Capsule()
                    .fill(Color.accentColor.opacity(reduceTransparency ? 0.20 : 0.13))
                    .overlay {
                        Capsule().strokeBorder(Color.accentColor.opacity(0.21), lineWidth: 0.5)
                    }
                    .frame(width: max(0, width), height: target.height)
            }
        }
        .position(x: centerX, y: target.midY)
    }
}

private struct WatchlistGroupDropDelegate: DropDelegate {
    let destinationID: UUID
    @Binding var draggingGroupID: UUID?
    let move: (UUID, UUID) -> Void

    func dropEntered(info: DropInfo) {
        guard let draggingGroupID, draggingGroupID != destinationID else { return }
        move(draggingGroupID, destinationID)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingGroupID = nil
        return true
    }
}

private struct WatchlistGroupTab: View {
    let name: String
    let isSelected: Bool
    let usesGlass: Bool
    let shortcutNumber: Int?
    let action: (_ pointerInitiated: Bool) -> Void
    @State private var hovering = false

    var body: some View {
        Group {
            if let shortcutNumber {
                button.keyboardShortcut(
                    KeyEquivalent(Character(String(shortcutNumber))),
                    modifiers: .command
                )
            } else {
                button
            }
        }
        .help(shortcutNumber.map { "\(name) (⌘\($0))" } ?? name)
    }

    private var button: some View {
        Button {
            action(isPointerInitiated)
        } label: {
            Text(name)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.accentColor : (hovering ? .primary : .secondary))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            isSelected && !usesGlass
                                ? Color.accentColor.opacity(0.13)
                                : (hovering && (!usesGlass || !isSelected) ? Color.primary.opacity(0.06) : .clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering = $0 }
    }

    private var isPointerInitiated: Bool {
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp:
            true
        default:
            false
        }
    }
}
