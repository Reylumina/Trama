import CoreModelKit
import Foundation

/// 同一书稿与续写锚点对应的只读召回索引缓存，供后台装配与工具轮次复用。
public final class RecallIndexCache: Sendable {
    private struct Key: Equatable, Sendable {
        let effectiveUTF16Length: Int
        let revision: Int?
        let contentHash: String?
    }

    private struct CacheState: Sendable {
        var key: Key?
        var index: ManuscriptRecallIndex?
    }

    private let state = LockedState(initialState: CacheState())

    public init() {}

    public func index(
        manuscript: String,
        continuationAnchor: Int?,
        revision: Int? = nil
    ) -> ManuscriptRecallIndex {
        let fullLength = (manuscript as NSString).length
        let effectiveLength = continuationAnchor.map { max(0, min($0, fullLength)) } ?? fullLength
        let key: Key
        if let revision {
            key = Key(
                effectiveUTF16Length: effectiveLength,
                revision: revision,
                contentHash: nil
            )
        } else {
            key = Key(
                effectiveUTF16Length: effectiveLength,
                revision: nil,
                contentHash: ContentHash.of(manuscript)
            )
        }
        if let cached = state.withLock({ cache -> ManuscriptRecallIndex? in
            cache.key == key ? cache.index : nil
        }) {
            return cached
        }
        let prefix = ManuscriptRecallIndex.causalPrefix(
            of: manuscript,
            before: continuationAnchor
        )
        let built = ManuscriptRecallIndex(causalPrefix: prefix)
        return state.withLock { cache in
            if cache.key == key, let existing = cache.index {
                return existing
            }
            cache.key = key
            cache.index = built
            return built
        }
    }

    public func invalidate() {
        state.withLock { cache in
            cache.key = nil
            cache.index = nil
        }
    }
}
