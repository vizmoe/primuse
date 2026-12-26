import Foundation
import PrimuseKit

extension RangeFetchPriority {
    /// Maps playback vs background range fetch priority onto `RequestExecutor`'s
    /// admission lane and `URLSessionTask.priority`.
    var executorPriority: RequestExecutor.Priority {
        switch self {
        case .userInitiated: .high
        case .background: .background
        }
    }
}

extension AliyunDriveSource {
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        let url = try await getDownloadURL(for: path)
        return try await helper.rangeRequest(
            url: url, offset: offset, length: length, priority: priority
        )
    }
}

extension BaiduPanSource {
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await withCdnURLRetry(path: path, label: "fetchRange") { cdnURL in
            plog("☁️ Baidu fetchRange got CDN URL for \(path) → \(cdnURL.host ?? "?")\(cdnURL.path.prefix(80))")
            let data = try await self.helper.rangeRequest(
                url: cdnURL, offset: offset, length: length,
                userAgent: Self.dlinkUserAgent, referer: Self.dlinkReferer,
                resourceTimeoutSeconds: 600, priority: priority, session: self.rangeSession
            )
            plog("☁️ Baidu fetchRange got \(data.count) bytes for \(path) [offset=\(offset)]")
            return data
        }
    }
}

extension DrimeSource {
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        try await fetchRangeWithStaleURLRetry(
            path: path,
            offset: offset,
            length: length,
            priority: priority
        )
    }
}
