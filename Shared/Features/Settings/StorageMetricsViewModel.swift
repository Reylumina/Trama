import Foundation
import Observation

@MainActor
@Observable
final class StorageMetricsViewModel {
    private(set) var bytes: Int64 = 0
    private(set) var measured = false

    func measure(root: URL) async {
        measured = false
        let total = await Self.directoryBytesInBackground(root)
        guard !Task.isCancelled else { return }
        bytes = total
        measured = true
    }

    nonisolated private static func directoryBytesInBackground(_ root: URL) async -> Int64 {
        computeDirectoryBytes(root)
    }

    nonisolated private static func computeDirectoryBytes(_ root: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileSizeKey,
        ]
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: nil
            )
        else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard !Task.isCancelled else { return 0 }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}
