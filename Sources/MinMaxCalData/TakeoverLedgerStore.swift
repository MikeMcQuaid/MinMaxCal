import Foundation
import MinMaxCalDomain
import Synchronization

/// Reads and writes the takeover ledger file. It is the file's only writer, so after the first read
/// the ledger is served from memory and every save writes through.
public final class TakeoverLedgerStore: Sendable {
    // MARK: Lifecycle

    public init(file: URL = defaultFile) {
        self.file = file
    }

    // MARK: Public

    public static let defaultFile = URL.applicationSupportDirectory
        .appending(path: "MinMaxCal", directoryHint: .isDirectory)
        .appending(path: "takeovers.json")

    public func load() -> TakeoverLedger {
        cached.withLock { state in
            if let ledger = state.ledger {
                return ledger
            }

            guard let data = try? Data(contentsOf: file) else {
                state.ledger = .empty
                return .empty
            }

            let ledger = (try? JSONDecoder().decode(TakeoverLedger.self, from: data)) ?? .empty
            state = (ledger, ledger == .empty)
            return ledger
        }
    }

    public func save(_ ledger: TakeoverLedger, at now: Date) {
        let pruned = ledger.pruned(at: now)
        cached.withLock { state in
            guard state.ledger != pruned || state.needsWrite else {
                return
            }

            state.ledger = pruned
            do {
                if pruned == .empty {
                    try FileManager.default.removeItem(at: file)
                } else {
                    try FileManager.default.createDirectory(
                        at: file.deletingLastPathComponent(),
                        withIntermediateDirectories: true,
                    )
                    try JSONEncoder().encode(pruned).write(to: file, options: .atomic)
                }
                state.needsWrite = false
            } catch {
                state.needsWrite = (error as? CocoaError)?.code != .fileNoSuchFile || pruned != .empty
            }
        }
    }

    // MARK: Private

    private let file: URL
    private let cached: Mutex<(ledger: TakeoverLedger?, needsWrite: Bool)> = .init((nil, false))
}
