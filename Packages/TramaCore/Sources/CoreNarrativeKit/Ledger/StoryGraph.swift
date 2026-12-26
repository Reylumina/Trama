import Foundation

/// 剧情图结构校验与节点寻址错误。
public enum StoryGraphError: Error, LocalizedError, Equatable, Sendable {
    case missingRoot
    case duplicateNodeID(String)
    case missingParent(nodeID: String, parentID: String)
    case cycleDetected(nodeID: String, ancestorID: String)
    case nodeNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .missingRoot:
            return "剧情图缺少根节点"
        case .duplicateNodeID(let id):
            return "剧情节点 ID 重复：\(id)"
        case .missingParent(let nodeID, let parentID):
            return "剧情节点 \(nodeID) 引用了不存在的父节点 \(parentID)"
        case .cycleDetected(let nodeID, let ancestorID):
            return "检测到因果环（\(nodeID) -> \(ancestorID)），已拒绝写入"
        case .nodeNotFound(let id):
            return "剧情节点不存在：\(id)"
        }
    }
}

/// 剧情节点来源：区分根节点、作者采纳正文、手稿增量同步与待写规划节拍。
public enum PlotNodeOrigin: String, Codable, Hashable, Sendable {
    case root
    case userCommit
    case manuscriptSync
    case planned

    public static func inferred(
        id: String,
        parentID: String?,
        manuscriptAnchor: TextSpanAnchor?
    ) -> PlotNodeOrigin {
        if id.hasPrefix("sync_") { return .manuscriptSync }
        if parentID == nil { return .root }
        return manuscriptAnchor == nil ? .planned : .userCommit
    }
}

/// 剧情时间线节点：记录父节点、来源、正文位置、状态增量与原地修订。
public struct PlotNode: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var parentID: String?
    public var origin: PlotNodeOrigin
    public var summary: String
    public var manuscriptAnchor: TextSpanAnchor?
    public var sourceMessageID: String?
    public var delta: PlotNodeDelta
    public var amendments: [PlotNodeDelta]
    public var createdAt: Date

    private enum CodingKeys: String, CodingKey {
        case id
        case parentID
        case origin
        case summary
        case manuscriptAnchor
        case sourceMessageID
        case delta
        case amendments
        case createdAt
    }

    public init(
        id: String = UUID().uuidString,
        parentID: String? = nil,
        origin: PlotNodeOrigin? = nil,
        summary: String = "",
        manuscriptAnchor: TextSpanAnchor? = nil,
        sourceMessageID: String? = nil,
        delta: PlotNodeDelta = PlotNodeDelta(),
        amendments: [PlotNodeDelta] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.parentID = parentID
        self.origin = origin ?? PlotNodeOrigin.inferred(
            id: id,
            parentID: parentID,
            manuscriptAnchor: manuscriptAnchor
        )
        self.summary = summary
        self.manuscriptAnchor = manuscriptAnchor
        self.sourceMessageID = sourceMessageID
        self.delta = delta
        self.amendments = amendments
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        let decodedParentID = try c.decodeIfPresent(String.self, forKey: .parentID)
        let decodedAnchor = try c.decodeIfPresent(TextSpanAnchor.self, forKey: .manuscriptAnchor)
        let decodedOrigin = try c.decodeIfPresent(PlotNodeOrigin.self, forKey: .origin)
            ?? PlotNodeOrigin.inferred(
                id: decodedID,
                parentID: decodedParentID,
                manuscriptAnchor: decodedAnchor
            )
        let decodedSummary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        let decodedSourceMessageID = try c.decodeIfPresent(String.self, forKey: .sourceMessageID)
        let decodedDelta = try c.decodeIfPresent(PlotNodeDelta.self, forKey: .delta) ?? PlotNodeDelta()
        let decodedAmendments = try c.decodeIfPresent([PlotNodeDelta].self, forKey: .amendments) ?? []
        let decodedCreatedAt = try c.decode(Date.self, forKey: .createdAt)
        self.init(
            id: decodedID,
            parentID: decodedParentID,
            origin: decodedOrigin,
            summary: decodedSummary,
            manuscriptAnchor: decodedAnchor,
            sourceMessageID: decodedSourceMessageID,
            delta: decodedDelta,
            amendments: decodedAmendments,
            createdAt: decodedCreatedAt
        )
    }
}

/// 线性剧情时间线：按父指针顺序重放情节节点与原地修订。
public struct StoryGraph: Codable, Hashable, Sendable {
    public var rootNodeID: String
    public var headNodeID: String
    public var nodes: [String: PlotNode]

    public init(
        rootNodeID: String,
        headNodeID: String,
        nodes: [String: PlotNode]
    ) {
        self.rootNodeID = rootNodeID
        self.headNodeID = headNodeID
        self.nodes = nodes
    }

    public static func makeInitial(
        rootID: String = "root",
        summary: String = "故事起点",
        initialDelta: PlotNodeDelta = PlotNodeDelta(),
        manuscriptAnchor: TextSpanAnchor? = nil,
        now: Date = Date()
    ) -> StoryGraph {
        let root = PlotNode(
            id: rootID,
            parentID: nil,
            origin: .root,
            summary: summary,
            manuscriptAnchor: manuscriptAnchor,
            sourceMessageID: nil,
            delta: initialDelta,
            createdAt: now
        )
        return StoryGraph(
            rootNodeID: rootID,
            headNodeID: rootID,
            nodes: [rootID: root]
        )
    }

    public mutating func appendNode(_ node: PlotNode, moveHead: Bool = true) throws {
        guard nodes[node.id] == nil else {
            throw StoryGraphError.duplicateNodeID(node.id)
        }
        let parentID = node.parentID
        if let parentID {
            guard parentID != node.id else {
                throw StoryGraphError.cycleDetected(nodeID: node.id, ancestorID: parentID)
            }
            guard nodes[parentID] != nil else {
                throw StoryGraphError.missingParent(nodeID: node.id, parentID: parentID)
            }
            var visited: Set<String> = [node.id]
            var cursor: String? = parentID
            while let currentID = cursor {
                guard visited.insert(currentID).inserted else {
                    throw StoryGraphError.cycleDetected(nodeID: node.id, ancestorID: currentID)
                }
                guard let ancestor = nodes[currentID] else {
                    throw StoryGraphError.missingParent(nodeID: node.id, parentID: currentID)
                }
                cursor = ancestor.parentID
            }
        }
        nodes[node.id] = node
        if moveHead {
            headNodeID = node.id
        }
    }

    /// 删除匹配谓词的节点及其全部后代，并把头指针退回最近存活祖先。
    @discardableResult
    public mutating func pruneSubtree(matching predicate: (PlotNode) -> Bool) -> [PlotNode] {
        var toRemove = Set(
            nodes.values
                .filter { $0.id != rootNodeID && predicate($0) }
                .map(\.id)
        )
        guard !toRemove.isEmpty else { return [] }

        var childrenByParent: [String: [String]] = [:]
        for node in nodes.values {
            guard let parentID = node.parentID else { continue }
            childrenByParent[parentID, default: []].append(node.id)
        }
        var pendingParents = Array(toRemove)
        var parentIndex = 0
        while parentIndex < pendingParents.count {
            let parentID = pendingParents[parentIndex]
            parentIndex += 1
            for childID in childrenByParent[parentID] ?? [] {
                guard childID != rootNodeID, toRemove.insert(childID).inserted else { continue }
                pendingParents.append(childID)
            }
        }

        if toRemove.contains(headNodeID) {
            var cursor: String? = nodes[headNodeID]?.parentID
            var visited = Set<String>()
            while let candidate = cursor, visited.insert(candidate).inserted {
                if !toRemove.contains(candidate), nodes[candidate] != nil {
                    break
                }
                cursor = nodes[candidate]?.parentID
            }
            if let surviving = cursor, !toRemove.contains(surviving), nodes[surviving] != nil {
                headNodeID = surviving
            } else {
                headNodeID = rootNodeID
            }
        }

        var removedNodes: [PlotNode] = []
        removedNodes.reserveCapacity(toRemove.count)
        for id in toRemove {
            if let removed = nodes.removeValue(forKey: id) {
                removedNodes.append(removed)
            }
        }
        sortNodesDeterministically(&removedNodes)
        return removedNodes
    }

    /// 沿父指针向上回溯并反转为根到目标节点的线性序列。
    public func lineage(to targetNodeID: String? = nil) throws -> [PlotNode] {
        guard nodes[rootNodeID] != nil else {
            throw StoryGraphError.missingRoot
        }
        let targetID = targetNodeID ?? headNodeID
        guard nodes[targetID] != nil else {
            throw StoryGraphError.nodeNotFound(targetID)
        }

        var reversed: [PlotNode] = []
        var visited: Set<String> = []
        var cursor: String? = targetID
        while let currentID = cursor {
            guard visited.insert(currentID).inserted else {
                throw StoryGraphError.cycleDetected(nodeID: currentID, ancestorID: currentID)
            }
            guard let node = nodes[currentID] else {
                throw StoryGraphError.nodeNotFound(currentID)
            }
            reversed.append(node)
            guard let parentID = node.parentID else { break }
            guard parentID != currentID else {
                throw StoryGraphError.cycleDetected(nodeID: currentID, ancestorID: parentID)
            }
            guard nodes[parentID] != nil else {
                throw StoryGraphError.missingParent(nodeID: currentID, parentID: parentID)
            }
            guard !visited.contains(parentID) else {
                throw StoryGraphError.cycleDetected(nodeID: currentID, ancestorID: parentID)
            }
            cursor = parentID
        }
        return reversed.reversed()
    }

    /// 沿线性时间线依次归约节点增量与修订补丁重建目标状态。
    public func replay(to targetNodeID: String? = nil) throws -> NarrativeSnapshot {
        let path = try lineage(to: targetNodeID ?? headNodeID)
        var state = StateReducer.emptyState(rootNodeID: rootNodeID)
        for node in path {
            StateReducer.apply(
                delta: node.delta,
                nodeID: node.id,
                timestamp: node.createdAt,
                to: &state
            )
            for amendment in node.amendments {
                StateReducer.apply(
                    delta: amendment,
                    nodeID: node.id,
                    timestamp: node.createdAt,
                    to: &state
                )
            }
        }
        return state
    }

    /// 向指定节点原地追加账本修订补丁。
    public mutating func amendNode(_ nodeID: String, delta: PlotNodeDelta) throws {
        guard var node = nodes[nodeID] else {
            throw StoryGraphError.nodeNotFound(nodeID)
        }
        guard !delta.isEmpty else { return }
        node.amendments.append(delta)
        nodes[nodeID] = node
    }

    /// 提取尚未绑定正文锚点的当前待写规划节拍，供提示词注入本幕创作目标。
    public func plannedBeatSummary(at targetNodeID: String? = nil) -> String? {
        let targetID = targetNodeID ?? headNodeID
        guard let node = nodes[targetID],
              node.origin == .planned,
              node.id != rootNodeID,
              node.manuscriptAnchor == nil else {
            return nil
        }
        let cleanSummary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty, cleanSummary != "故事起点" else { return nil }
        return cleanSummary
    }

    /// 生成从根节点到目标节点的线性深度索引，供记忆审计定位事实与认知的新旧关系。
    public func nodeDepthByID(to targetNodeID: String? = nil) -> [String: Int] {
        guard let ordered = try? lineage(to: targetNodeID ?? headNodeID) else { return [:] }
        var depths: [String: Int] = [:]
        depths.reserveCapacity(ordered.count)
        for (index, node) in ordered.enumerated() {
            depths[node.id] = index
        }
        return depths
    }

    /// 沿线性时间线提取目标节拍的祖先脉络摘要。
    public func causalAncestorSummaries(
        of targetNodeID: String? = nil,
        limit: Int = 8
    ) -> [String] {
        let targetID = targetNodeID ?? headNodeID
        guard limit > 0, let ordered = try? lineage(to: targetID) else {
            return []
        }
        var lines: [String] = []
        var seen = Set<String>()
        for node in ordered where node.id != rootNodeID && node.id != targetID {
            let cleanSummary = node.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSummary.isEmpty, cleanSummary != "故事起点" else { continue }
            let formatted: String
            if let quote = node.manuscriptAnchor?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
               !quote.isEmpty {
                let briefQuote = quote.count > 28 ? String(quote.prefix(28)) + "…" : quote
                formatted = "\(cleanSummary)（\(briefQuote)）"
            } else {
                formatted = cleanSummary
            }
            if seen.insert(formatted).inserted {
                lines.append(formatted)
            }
        }
        if lines.count <= limit { return lines }
        return Array(lines.suffix(limit))
    }

    /// 沿父指针检索指定节点的全部后代。
    public func descendants(of nodeID: String) -> [PlotNode] {
        guard nodes[nodeID] != nil else { return [] }
        var childrenByParent: [String: [String]] = [:]
        for node in nodes.values {
            guard let parentID = node.parentID else { continue }
            childrenByParent[parentID, default: []].append(node.id)
        }
        var visited: Set<String> = [nodeID]
        var queue = childrenByParent[nodeID] ?? []
        var head = 0
        var result: [PlotNode] = []
        while head < queue.count {
            let currentID = queue[head]
            head += 1
            guard visited.insert(currentID).inserted,
                  let child = nodes[currentID] else { continue }
            result.append(child)
            queue.append(contentsOf: childrenByParent[currentID] ?? [])
        }
        sortNodesDeterministically(&result)
        return result
    }

    private func sortNodesDeterministically(_ list: inout [PlotNode]) {
        list.sort(by: isOrderedBefore)
    }

    private func isOrderedBefore(_ lhs: PlotNode, _ rhs: PlotNode) -> Bool {
        if lhs.id == rootNodeID, rhs.id != rootNodeID { return true }
        if rhs.id == rootNodeID, lhs.id != rootNodeID { return false }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id < rhs.id
    }
}
