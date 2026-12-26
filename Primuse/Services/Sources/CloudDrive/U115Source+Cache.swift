import Foundation
import PrimuseKit

/// Bounded LRU lookup tables for 115 Drive `pick_code` -> `file_id` / `parent_id`
/// mappings and pre-signed download URLs. Evicted entries fall back cleanly to
/// 115's `/ufile/downurl` and `/folder/get_info` APIs on demand.
struct U115PickCodeCache: Sendable {
    static let defaultLookupCapacity = 4_096
    static let defaultDownloadURLCapacity = 256

    private var fileIDs: BoundedExpiringCache<String, String>
    private var parents: BoundedExpiringCache<String, String>
    private var downloadURLs: BoundedExpiringCache<String, URL>

    init(
        lookupCapacity: Int = defaultLookupCapacity,
        downloadURLCapacity: Int = defaultDownloadURLCapacity
    ) {
        self.fileIDs = BoundedExpiringCache(capacity: lookupCapacity)
        self.parents = BoundedExpiringCache(capacity: lookupCapacity)
        self.downloadURLs = BoundedExpiringCache(capacity: downloadURLCapacity)
    }

    var fileIDCount: Int { fileIDs.count }
    var parentCount: Int { parents.count }
    var downloadURLCount: Int { downloadURLs.count }

    mutating func fileID(for pickCode: String) -> String? {
        fileIDs.value(forKey: pickCode)
    }

    mutating func setFileID(_ fileID: String, for pickCode: String) {
        fileIDs.insert(fileID, forKey: pickCode, expiresAt: nil)
    }

    mutating func removeFileID(for pickCode: String) {
        fileIDs.removeValue(forKey: pickCode)
    }

    mutating func parent(for pickCode: String) -> String? {
        parents.value(forKey: pickCode)
    }

    mutating func setParent(_ parentID: String, for pickCode: String) {
        parents.insert(parentID, forKey: pickCode, expiresAt: nil)
    }

    mutating func removeParent(for pickCode: String) {
        parents.removeValue(forKey: pickCode)
    }

    mutating func downloadURL(for pickCode: String, now: Date = Date()) -> URL? {
        downloadURLs.value(forKey: pickCode, now: now)
    }

    mutating func setDownloadURL(_ url: URL, for pickCode: String, ttl: TimeInterval, now: Date = Date()) {
        downloadURLs.insert(url, forKey: pickCode, ttl: ttl, now: now)
    }

    mutating func removeDownloadURL(for pickCode: String) {
        downloadURLs.removeValue(forKey: pickCode)
    }

    mutating func removeDownloadURL(for pickCode: String, ifStill url: URL) {
        if downloadURLs.peek(forKey: pickCode) == url {
            downloadURLs.removeValue(forKey: pickCode)
        }
    }
}

extension U115Source {
    func rememberListedPickCode(_ pickCode: String, fileID: String, parentID: String) {
        pickCodeCache.setFileID(fileID, for: pickCode)
        pickCodeCache.setParent(parentID, for: pickCode)
    }

    func forgetDeletedPickCode(_ pickCode: String) {
        pickCodeCache.removeFileID(for: pickCode)
        pickCodeCache.removeParent(for: pickCode)
        pickCodeCache.removeDownloadURL(for: pickCode)
    }

    func cachedFileIDCountForTesting() -> Int {
        pickCodeCache.fileIDCount
    }

    func cachedParentCountForTesting() -> Int {
        pickCodeCache.parentCount
    }
}
