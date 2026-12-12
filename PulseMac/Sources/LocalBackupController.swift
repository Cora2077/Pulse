import Foundation
import Observation
import PulseCore

@MainActor
@Observable
final class LocalBackupController {
    struct Preview {
        let ledger: LocalBackupPreview
        let currentBoard: Data?
        let targetBoard: Data?
        let boardCount: Int?
    }

    private static let enabledKey = "pulse.localBackups.enabled.v1"
    private static let checkInterval: UInt64 = 15 * 60 * 1_000_000_000

    let isAvailable: Bool
    private(set) var isEnabled: Bool
    private(set) var backups: [LocalBackupRecord] = []
    private(set) var lastError: String?
    private(set) var lastBackupAt: Date?

    @ObservationIgnored private let watchlist: WatchlistStore
    @ObservationIgnored private let board: IntradayTBoardStore?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let backupStore: LocalBackupStore
    @ObservationIgnored private let applySnapshot: (WatchlistSyncSnapshot) throws -> Void
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var listingError: String?

    init(
        store: WatchlistStore,
        board: IntradayTBoardStore? = nil,
        backupStore: LocalBackupStore = LocalBackupStore(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "app.pulse.mac"
        ),
        defaults: UserDefaults = .standard,
        isAvailable: Bool = true,
        applySnapshot: @escaping (WatchlistSyncSnapshot) throws -> Void
    ) {
        self.watchlist = store
        self.board = board
        self.backupStore = backupStore
        self.defaults = defaults
        self.isAvailable = isAvailable
        self.isEnabled = isAvailable && (defaults.object(forKey: Self.enabledKey) as? Bool ?? true)
        self.applySnapshot = applySnapshot
        if isAvailable { refreshBackups() }
        if isEnabled { start() }
    }

    func setEnabled(_ enabled: Bool) {
        guard isAvailable, enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled { start() } else { stop() }
    }

    func refreshBackups() {
        guard isAvailable else {
            backups = []
            return
        }
        do {
            backups = try backupStore.listBackups()
            lastBackupAt = backups.first?.createdAt
            // Opening settings must not dismiss a failed backup or restore.
            if let listingError, lastError == listingError { lastError = nil }
            listingError = nil
        } catch {
            listingError = errorMessage(error)
            lastError = listingError
        }
    }

    var directoryURL: URL { backupStore.directoryURL }

    private func verifiedBackup(_ kind: LocalBackupKind, _ snapshot: WatchlistSyncSnapshot, _ data: Data?) throws -> LocalBackupRecord {
        let record = try backupStore.createBackup(kind: kind, snapshot: snapshot, intradayBoard: data)
        let saved = try backupStore.readBackup(for: record)
        guard saved.snapshot == snapshot, saved.intradayBoard == data else {
            throw NSError(domain: "PulseBackup", code: 3, userInfo: [NSLocalizedDescriptionKey: "备份完整性校验失败。"])
        }
        return record
    }

    @discardableResult
    func createManualBackup() -> Bool {
        guard isAvailable else { return false }
        do {
            let record = try verifiedBackup(.manual, watchlist.syncSnapshot(), board?.backupData())
            lastBackupAt = record.createdAt
            lastError = nil
            refreshBackups()
            return true
        } catch {
            lastError = errorMessage(error)
            return false
        }
    }

    func preview(for record: LocalBackupRecord) throws -> Preview {
        guard isAvailable else { throw ControllerError.unavailable }
        do {
            let target = try backupStore.readBackup(for: record)
            let count = try target.intradayBoard.map { data in
                guard let board else { throw ControllerError.unavailable }
                return try board.prepareRestore(data).count
            }
            let result = Preview(ledger: LocalBackupPreview(current: watchlist.syncSnapshot(), target: target.snapshot),
                                 currentBoard: try board?.backupData(), targetBoard: target.intradayBoard, boardCount: count)
            lastError = nil
            return result
        } catch {
            lastError = errorMessage(error)
            throw error
        }
    }

    /// Applies only the exact current snapshot the user reviewed. A changed
    /// watchlist refreshes the preview and requires another explicit confirmation.
    @discardableResult
    func restore(_ record: LocalBackupRecord, afterReviewing preview: Preview) -> Bool {
        guard isAvailable else { return false }
        do {
            let target = try backupStore.readBackup(for: record)
            let current = watchlist.syncSnapshot()
            let currentBoard = try board?.backupData()
            guard preview.ledger.stillReviews(current: current, target: target.snapshot),
                  preview.currentBoard == currentBoard, preview.targetBoard == target.intradayBoard else {
                lastError = PulseLocalization.currentLanguageIdentifier.hasPrefix("zh")
                    ? "预览后账本或做 T 看板已变化，请重新选择备份并核对预览后再确认。"
                    : "The ledger or T board changed after this preview. Select the backup again, review the updated counts, and confirm."
                return false
            }

            // Keep an independent pre-restore file before the destructive callback can run.
            let prepared = try target.intradayBoard.map { data in
                guard let board else { throw ControllerError.unavailable }
                return try board.prepareRestore(data)
            }
            let preRestore = try verifiedBackup(.preRestore, current, currentBoard)
            try applySnapshot(target.snapshot)
            prepared?.apply()
            lastBackupAt = preRestore.createdAt
            lastError = nil
            refreshBackups()
            return true
        } catch {
            let message = errorMessage(error)
            refreshBackups()
            lastError = message
            return false
        }
    }

    private func start() {
        guard isAvailable, isEnabled, checkTask == nil else { return }
        createDailyBackupIfNeeded()
        checkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.checkInterval)
                guard !Task.isCancelled else { return }
                self?.createDailyBackupIfNeeded()
            }
        }
    }

    private func stop() {
        checkTask?.cancel()
        checkTask = nil
    }

    private enum ControllerError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Local backups are unavailable in this preview." }
    }

    private func errorMessage(_ error: Error) -> String {
        guard PulseLocalization.currentLanguageIdentifier.hasPrefix("zh") else {
            return error.localizedDescription
        }
        if let codecError = error as? WatchlistSyncWireCodec.CodecError {
            if case .unsupportedVersion = codecError {
                return "此备份由较新版本的 FFF 创建，请更新应用后再恢复。"
            }
            return "备份文件无法通过完整性校验，请选择其他备份。"
        }
        return "本地备份操作失败：\(error.localizedDescription)"
    }

    private func createDailyBackupIfNeeded() {
        guard isAvailable, isEnabled else { return }
        do {
            let record = try backupStore.createDailyBackup(snapshot: watchlist.syncSnapshot(), intradayBoard: board?.backupData())
            if let record {
                lastBackupAt = record.createdAt
                lastError = nil
            }
            refreshBackups()
        } catch {
            lastError = errorMessage(error)
        }
    }
}
