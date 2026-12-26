import Foundation
import PrimuseKit

extension RoutedMusicSourceConnector: IncrementalMusicSourceConnector,
    DestructiveDirectoryListingConfirmingConnector {
    var requiresMandatoryChangeCursor: Bool { false }

    var requiresDestructiveDirectoryListingConfirmation: Bool {
        routing.candidates.contains {
            ($0.connector as? any DestructiveDirectoryListingConfirmingConnector)?
                .requiresDestructiveDirectoryListingConfirmation == true
        }
    }

    func listFiles(
        at path: String,
        confirmingPreviouslyObservedPaths paths: Set<String>
    ) async throws -> [RemoteFileItem] {
        try await routing.withRead { connector in
            if let confirming = connector as? any DestructiveDirectoryListingConfirmingConnector,
               confirming.requiresDestructiveDirectoryListingConfirmation {
                return try await confirming.listFiles(at: path, confirmingPreviouslyObservedPaths: paths)
            }
            return try await connector.listFiles(at: path)
        }
    }

    func hasUsableChangeCursors(_ cursors: [String: String], roots: [String]) -> Bool {
        routing.candidates.contains {
            ($0.connector as? any IncrementalMusicSourceConnector)?
                .hasUsableChangeCursors(cursors, roots: roots) == true
        }
    }

    func initialChangeCursors(for roots: [String]) async throws -> [String: String] {
        try await routing.withRead { connector in
            guard let incremental = connector as? any IncrementalMusicSourceConnector else { return [:] }
            return try await incremental.initialChangeCursors(for: roots)
        }
    }

    func changes(
        since cursors: [String: String],
        roots: [String],
        index: SourceSyncIndex
    ) async throws -> IncrementalSourceChanges {
        try await routing.withRead { connector in
            guard let incremental = connector as? any IncrementalMusicSourceConnector else {
                return IncrementalSourceChanges(cursors: cursors, requiresDeepScan: true)
            }
            return try await incremental.changes(since: cursors, roots: roots, index: index)
        }
    }
}
