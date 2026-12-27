import Foundation

/// 当前激活叙事视角的认知盲区过滤器。
///
/// 统一判断任意文本、世界事实与角色认知是否会越过 POV 角色的已知边界，
/// 供预检、查询锥与按需读取工具共用，统一盲区过滤规则。
public struct POVBlindSpotFilter: Equatable, Sendable {
    public let povCharacterID: String?
    public let blindSpots: [EpistemicBelief]

    public static let none = POVBlindSpotFilter(povCharacterID: nil, blindSpots: [])

    public init(povCharacterID: String?, blindSpots: [EpistemicBelief]) {
        self.povCharacterID = povCharacterID
        self.blindSpots = blindSpots
    }

    public init(povCharacterID: String?, state: NarrativeSnapshot) {
        let resolvedID = povCharacterID.flatMap { id -> String? in
            guard state.entityPages[id]?.enabled == true else { return nil }
            return id
        }
        let spots = resolvedID.map { id in
            state.beliefs(for: id).filter { !$0.knowsSecret }
        } ?? []
        self.init(povCharacterID: resolvedID, blindSpots: spots)
    }

    /// 是否命中任一 POV 盲区主题。
    public func masks(text: String) -> Bool {
        guard !text.isEmpty, !blindSpots.isEmpty else { return false }
        let lowerText = text.lowercased()
        return blindSpots.contains { belief in
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            return lowerText.contains(topic.lowercased())
        }
    }

    /// 世界事实是否与 POV 盲区冲突：同槽位直接遮蔽，同主体且属性或值命中盲区主题时遮蔽。
    public func masks(fact: WorldFactEvent, page: EntityPage) -> Bool {
        guard !blindSpots.isEmpty else { return false }
        let rawAttr = fact.attribute.trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedAttr = FactAttribute.localized(rawAttr)
        let attrBody = FactAttribute.body(of: rawAttr)
        let pageName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)

        let lowerRawAttr = rawAttr.lowercased()
        let lowerLocalizedAttr = localizedAttr.lowercased()
        let lowerAttrBody = attrBody.lowercased()
        let lowerValue = fact.value.lowercased()
        let lowerPageName = pageName.lowercased()

        return blindSpots.contains { belief in
            if belief.slotKey == fact.slotKey {
                return true
            }
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            let lowerTopic = topic.lowercased()
            let attributeMatches = lowerRawAttr.contains(lowerTopic)
                || lowerLocalizedAttr.contains(lowerTopic)
                || (localizedAttr.count >= 2 && lowerTopic.contains(lowerLocalizedAttr))
                || (!lowerAttrBody.isEmpty && lowerAttrBody.contains(lowerTopic))
                || (attrBody.count >= 2 && lowerTopic.contains(lowerAttrBody))
            let valueMatches = lowerValue.contains(lowerTopic)
            let sameSubject = belief.characterID == fact.entityID
                || (!lowerPageName.isEmpty && lowerTopic.contains(lowerPageName))

            // 跨实体事实若值或属性直接提及盲区主题，同样遮蔽以防旁路泄露。
            if sameSubject {
                return attributeMatches || valueMatches
            }
            return valueMatches || lowerRawAttr.contains(lowerTopic) || lowerLocalizedAttr.contains(lowerTopic)
        }
    }

    /// 页面事实中未被 POV 盲区遮蔽的条目。
    public func visibleFacts(for page: EntityPage, in state: NarrativeSnapshot) -> [WorldFactEvent] {
        state.facts(for: page.id).filter { !masks(fact: $0, page: page) }
    }

    /// 角色认知是否对当前 POV 可见：视角角色自身全可见，其余角色仅公开且不触及 POV 盲区主题的误认。
    public func isBeliefVisible(_ belief: EpistemicBelief, pageID: String) -> Bool {
        guard let povCharacterID else { return true }
        if pageID == povCharacterID { return true }
        return !belief.knowsSecret && !masks(text: belief.topic)
    }

    /// 返回剔除了命中 POV 盲区文本字段的只读档案副本。
    public func redactedPage(for page: EntityPage) -> EntityPage {
        guard !blindSpots.isEmpty else { return page }
        var copy = page
        if masks(text: copy.identity) { copy.identity = "" }
        if masks(text: copy.summary) { copy.summary = "" }
        copy.hardBoundaries = copy.hardBoundaries.filter { !masks(text: $0) }
        copy.conflictWarnings = copy.conflictWarnings.filter { !masks(text: $0) }
        return copy
    }

    /// 页面认知中当前 POV 可见的条目。
    public func visibleBeliefs(for page: EntityPage, in state: NarrativeSnapshot) -> [EpistemicBelief] {
        state.beliefs(for: page.id).filter { isBeliefVisible($0, pageID: page.id) }
    }
}
