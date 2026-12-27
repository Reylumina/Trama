import CoreTextKit
import CoreModelKit
import Foundation

/// 供状态归约器复用的槽位记录协议：统一事实与认知的归属、权威与撤回语义。
private protocol SlotLedgerRecord {
    var id: String { get set }
    var ownerID: String { get set }
    var slotKey: String { get }
    var authority: AuthorityRank { get }
    var supersedesID: String? { get set }
    var isRetracted: Bool { get }
    var recordValue: String { get }
    var warningAttribute: String { get }
    var recordDate: Date { get }

    static func normalized(
        _ record: Self,
        active: [String: Self]
    ) -> Self?
    static func existingCandidate(
        for record: Self,
        in active: [String: Self]
    ) -> (key: String, record: Self)?
    static func isConflicting(_ incoming: Self, against existing: Self) -> Bool
    static func keysToRemove(for incoming: Self, in active: [String: Self]) -> [String]
    static func conflictMessage(incoming: Self, existing: Self, attempted: String) -> String
}

extension WorldFactEvent: SlotLedgerRecord {
    fileprivate var ownerID: String {
        get { entityID }
        set { entityID = newValue }
    }

    fileprivate var supersedesID: String? {
        get { supersedesEventID }
        set { supersedesEventID = newValue }
    }

    fileprivate var recordValue: String { value }
    fileprivate var warningAttribute: String { attribute }
    fileprivate var recordDate: Date { createdAt }

    fileprivate static func normalized(
        _ record: WorldFactEvent,
        active: [String: WorldFactEvent]
    ) -> WorldFactEvent? {
        guard !record.attribute.isEmpty else { return nil }
        var event = record
        if event.isRetracted {
            if active[event.slotKey] == nil,
               let canonical = FactAttribute.canonical(event.attribute),
               active[SlotKey.make(ownerID: event.entityID, attribute: canonical)] != nil {
                event.attribute = canonical
            }
        } else if let canonical = FactAttribute.canonical(event.attribute) {
            event.attribute = canonical
        } else if event.authority < .authorDirective {
            return nil
        }
        return event
    }

    fileprivate static func existingCandidate(
        for record: WorldFactEvent,
        in active: [String: WorldFactEvent]
    ) -> (key: String, record: WorldFactEvent)? {
        active[record.slotKey].map { (key: record.slotKey, record: $0) }
    }

    fileprivate static func isConflicting(_ incoming: WorldFactEvent, against existing: WorldFactEvent) -> Bool {
        incoming.isRetracted || incoming.value != existing.value
    }

    fileprivate static func keysToRemove(
        for incoming: WorldFactEvent,
        in active: [String: WorldFactEvent]
    ) -> [String] {
        _ = active
        return [incoming.slotKey]
    }

    fileprivate static func conflictMessage(
        incoming: WorldFactEvent,
        existing: WorldFactEvent,
        attempted: String
    ) -> String {
        "「\(incoming.attribute)」保留高权威设定「\(existing.value)」，已拦截低权威变更为「\(attempted)」"
    }
}

extension EpistemicBelief: SlotLedgerRecord {
    fileprivate var ownerID: String {
        get { characterID }
        set { characterID = newValue }
    }

    fileprivate var supersedesID: String? {
        get { supersedesBeliefID }
        set { supersedesBeliefID = newValue }
    }

    fileprivate var recordValue: String { believedTruth }
    fileprivate var warningAttribute: String { "belief:\(topic)" }
    fileprivate var recordDate: Date { updatedAt }

    private static func supersededKey(
        for record: EpistemicBelief,
        in active: [String: EpistemicBelief]
    ) -> String? {
        guard let targetID = record.supersedesBeliefID, !targetID.isEmpty else { return nil }
        return active.first {
            $0.value.characterID == record.characterID && $0.value.id == targetID
        }?.key
    }

    fileprivate static func normalized(
        _ record: EpistemicBelief,
        active: [String: EpistemicBelief]
    ) -> EpistemicBelief? {
        _ = active
        return record.topic.isEmpty ? nil : record
    }

    fileprivate static func existingCandidate(
        for record: EpistemicBelief,
        in active: [String: EpistemicBelief]
    ) -> (key: String, record: EpistemicBelief)? {
        let superseded: (key: String, record: EpistemicBelief)?
        if let key = supersededKey(for: record, in: active), let value = active[key] {
            superseded = (key: key, record: value)
        } else {
            superseded = nil
        }
        let slot = active[record.slotKey].map {
            (key: record.slotKey, record: $0)
        }
        let candidates: [(key: String, record: EpistemicBelief)] = [superseded, slot].compactMap { $0 }
        return candidates.max { lhs, rhs in
            if lhs.record.authority != rhs.record.authority {
                return lhs.record.authority < rhs.record.authority
            }
            return lhs.record.updatedAt < rhs.record.updatedAt
        }
    }

    fileprivate static func isConflicting(_ incoming: EpistemicBelief, against existing: EpistemicBelief) -> Bool {
        incoming.isRetracted
            || incoming.believedTruth != existing.believedTruth
            || incoming.knowsSecret != existing.knowsSecret
    }

    fileprivate static func keysToRemove(
        for incoming: EpistemicBelief,
        in active: [String: EpistemicBelief]
    ) -> [String] {
        let superseded = supersededKey(for: incoming, in: active)
        var keys: [String] = []
        if let superseded, superseded != incoming.slotKey {
            keys.append(superseded)
        }
        if incoming.isRetracted {
            let target = superseded ?? incoming.slotKey
            if !keys.contains(target) {
                keys.append(target)
            }
        }
        return keys
    }

    fileprivate static func conflictMessage(
        incoming: EpistemicBelief,
        existing: EpistemicBelief,
        attempted: String
    ) -> String {
        _ = attempted
        return "角色认知「\(incoming.topic)」保留高权威记录「\(existing.believedTruth)」，已拦截低权威修改"
    }
}

/// 确定性状态归约器：统一仲裁权威等级覆写、分离客观事实与角色认知，并推进伏笔状态机。
public enum StateReducer {
    public static func emptyState(rootNodeID: String) -> NarrativeSnapshot {
        NarrativeSnapshot(atNodeID: rootNodeID, pathNodeIDs: [])
    }

    @discardableResult
    public static func apply(
        delta: PlotNodeDelta,
        nodeID: String,
        timestamp: Date = Date(),
        to state: inout NarrativeSnapshot
    ) -> [EntityMergeDirective] {
        _ = timestamp
        applyDeletedEntityPages(delta.deletedEntityIDs, to: &state)

        var affectedEntityIDs = mergeEntityPages(delta.entityPageUpserts, into: &state)
        affectedEntityIDs.formUnion(
            replaceEntityPages(
                delta.entityPageReplacements,
                allowLockedOverwrite: delta.allowLockedEntityOverwrite,
                into: &state
            )
        )
        let mergeResult = applyEntityMerges(delta.entityMerges, to: &state)
        affectedEntityIDs.formUnion(mergeResult.affected)
        affectedEntityIDs.formUnion(
            applySlotRecords(
                delta.factEvents,
                nodeID: nodeID,
                to: &state,
                activePath: \.activeFacts
            )
        )
        recomputeCurrentFactIDs(for: affectedEntityIDs, in: &state)
        _ = applySlotRecords(
            delta.epistemicBeliefs,
            nodeID: nodeID,
            to: &state,
            activePath: \.epistemicBeliefs
        )
        applyThreadEvents(delta.threadEvents, to: &state)
        applyEpisodicEvents(
            delta.episodicEvents,
            removedIDs: delta.removedEpisodicEventIDs,
            nodeID: nodeID,
            to: &state
        )
        if let patch = delta.pyramidPatch {
            applyPyramidPatch(patch, to: &state.pyramid)
        }
        state.atNodeID = nodeID
        state.pathNodeIDs.append(nodeID)
        return mergeResult.accepted
    }

    private static func applyDeletedEntityPages(
        _ ids: [String],
        to state: inout NarrativeSnapshot
    ) {
        var removed = Set<String>()
        for id in ids where !id.isEmpty {
            if state.entityPages.removeValue(forKey: id) != nil {
                removed.insert(id)
            }
        }
        guard !removed.isEmpty else { return }
        state.activeFacts = state.activeFacts.filter { !removed.contains($0.value.entityID) }
        state.epistemicBeliefs = state.epistemicBeliefs.filter { !removed.contains($0.value.characterID) }
        for key in Array(state.episodicEvents.keys) {
            state.episodicEvents[key]?.participantEntityIDs.removeAll { removed.contains($0) }
        }
        for key in Array(state.threads.keys) {
            state.threads[key]?.relatedEntityIDs.removeAll { removed.contains($0) }
        }
        state.conflictWarnings.removeAll { removed.contains($0.entityID) }
    }

    private static func mergeEntityPages(
        _ upserts: [EntityPage],
        into state: inout NarrativeSnapshot
    ) -> Set<String> {
        var affected = Set<String>()
        for incoming in upserts where !incoming.id.isEmpty {
            affected.insert(incoming.id)
            guard var existing = state.entityPages[incoming.id] else {
                state.entityPages[incoming.id] = incoming
                continue
            }
            // 已人工锁定的档案跳过自动增量覆写，保留作者手改的基础设定字段。
            if existing.isLocked {
                continue
            }
            if !incoming.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.name = incoming.name
            }
            existing.aliases = deduplicatedStrings(existing.aliases + incoming.aliases)
            existing.triggerKeywords = deduplicatedStrings(
                existing.triggerKeywords + incoming.triggerKeywords
            )
            if existing.kind == .lore, incoming.activationMode == .always {
                existing.activationMode = .always
            } else if existing.kind != .lore {
                existing.activationMode = .mentioned
            }
            if !incoming.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.summary = incoming.summary
            }
            if !incoming.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.identity = incoming.identity
            }
            if existing.kind == .character,
               !incoming.voiceProfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.voiceProfile = incoming.voiceProfile
            }
            existing.hardBoundaries = deduplicatedStrings(
                existing.hardBoundaries + incoming.hardBoundaries
            )
            existing.conflictWarnings = deduplicatedStrings(
                existing.conflictWarnings + incoming.conflictWarnings
            )
            if incoming.updatedAt > existing.updatedAt {
                existing.updatedAt = incoming.updatedAt
            }
            state.entityPages[incoming.id] = existing
        }
        return affected
    }

    private static func replaceEntityPages(
        _ replacements: [EntityPage],
        allowLockedOverwrite: Bool,
        into state: inout NarrativeSnapshot
    ) -> Set<String> {
        var affected = Set<String>()
        for incoming in replacements where !incoming.id.isEmpty {
            if let existing = state.entityPages[incoming.id],
               existing.isLocked,
               !allowLockedOverwrite {
                continue
            }
            var clean = incoming
            clean.aliases = deduplicatedStrings(incoming.aliases)
            clean.triggerKeywords = deduplicatedStrings(incoming.triggerKeywords)
            if clean.kind != .lore {
                clean.activationMode = .mentioned
            }
            if clean.kind != .character {
                clean.voiceProfile = ""
            }
            clean.hardBoundaries = deduplicatedStrings(incoming.hardBoundaries)
            clean.conflictWarnings = deduplicatedStrings(incoming.conflictWarnings)
            state.entityPages[clean.id] = clean
            affected.insert(clean.id)
        }
        return affected
    }

    private static func applyEntityMerges(
        _ merges: [EntityMergeDirective],
        to state: inout NarrativeSnapshot
    ) -> (affected: Set<String>, accepted: [EntityMergeDirective]) {
        var affected = Set<String>()
        var accepted: [EntityMergeDirective] = []
        for merge in merges where !merge.sourceID.isEmpty && !merge.targetID.isEmpty && merge.sourceID != merge.targetID {
            guard let sourcePage = state.entityPages[merge.sourceID],
                  let targetPage = state.entityPages[merge.targetID],
                  sourcePage.kind == targetPage.kind,
                  !sourcePage.isLocked,
                  !targetPage.isLocked else {
                continue
            }

            let mergedTarget = targetPage.merged(
                with: sourcePage,
                preferredName: merge.canonicalName.isEmpty ? nil : merge.canonicalName,
                extraAliases: merge.extraAliases,
                now: merge.mergedAt,
                aliasSanitizer: { aliases, canonicalName in
                    NarrativeAliasRules.sanitizedAliases(aliases, canonicalName: canonicalName)
                }
            )
            state.entityPages[merge.targetID] = mergedTarget
            state.entityPages.removeValue(forKey: merge.sourceID)
            affected.insert(merge.targetID)
            accepted.append(merge)

            migrateRecords(
                from: merge.sourceID,
                to: merge.targetID,
                active: \.activeFacts,
                in: &state.ledger
            )
            migrateRecords(
                from: merge.sourceID,
                to: merge.targetID,
                active: \.epistemicBeliefs,
                in: &state.ledger
            )
            migrateEventsAndThreads(from: merge.sourceID, to: merge.targetID, in: &state)
            migrateConflictWarnings(from: merge.sourceID, to: merge.targetID, in: &state)
        }
        return (affected, accepted)
    }

    private static func migrateRecords<T: SlotLedgerRecord>(
        from sourceID: String,
        to targetID: String,
        active activePath: WritableKeyPath<NarrativeLedger, [String: T]>,
        in ledger: inout NarrativeLedger
    ) {
        let matchingKeys = ledger[keyPath: activePath].compactMap { key, record in
            record.ownerID == sourceID ? key : nil
        }
        for oldKey in matchingKeys {
            guard let original = ledger[keyPath: activePath].removeValue(forKey: oldKey) else { continue }
            var migrated = original
            migrated.ownerID = targetID
            let targetSlot = migrated.slotKey
            if let existing = ledger[keyPath: activePath][targetSlot],
               existing.authority > migrated.authority
                || (existing.authority == migrated.authority && existing.recordDate >= migrated.recordDate) {
                continue
            }
            ledger[keyPath: activePath][targetSlot] = migrated
        }
    }

    private static func applySlotRecords<T: SlotLedgerRecord>(
        _ records: [T],
        nodeID: String,
        to state: inout NarrativeSnapshot,
        activePath: WritableKeyPath<NarrativeLedger, [String: T]>
    ) -> Set<String> {
        var affected = Set<String>()

        for raw in records where !raw.ownerID.isEmpty {
            guard state.entityPages[raw.ownerID] != nil else { continue }
            guard var incoming = T.normalized(raw, active: state.ledger[keyPath: activePath]) else {
                continue
            }

            let candidate = T.existingCandidate(for: incoming, in: state.ledger[keyPath: activePath])
            if let candidate, incoming.authority < candidate.record.authority {
                if T.isConflicting(incoming, against: candidate.record) {
                    let attempted = incoming.isRetracted ? "<撤回>" : incoming.recordValue
                    let warning = StateConflictWarning(
                        entityID: incoming.ownerID,
                        attribute: incoming.warningAttribute,
                        existingEventID: candidate.record.id,
                        existingAuthority: candidate.record.authority,
                        existingValue: candidate.record.recordValue,
                        rejectedEventID: incoming.id,
                        rejectedAuthority: incoming.authority,
                        rejectedValue: attempted,
                        nodeID: nodeID,
                        message: T.conflictMessage(
                            incoming: incoming,
                            existing: candidate.record,
                            attempted: attempted
                        )
                    )
                    recordWarning(warning, entityID: incoming.ownerID, in: &state)
                }
                continue
            }

            let keysToRemove = T.keysToRemove(for: incoming, in: state.ledger[keyPath: activePath])
            if incoming.isRetracted {
                for key in keysToRemove {
                    state.ledger[keyPath: activePath].removeValue(forKey: key)
                }
            } else {
                for key in keysToRemove where key != incoming.slotKey {
                    state.ledger[keyPath: activePath].removeValue(forKey: key)
                }
                if incoming.supersedesID == nil {
                    incoming.supersedesID = candidate?.record.id
                }
                state.ledger[keyPath: activePath][incoming.slotKey] = incoming
            }
            affected.insert(incoming.ownerID)
        }

        return affected
    }

    private static func migrateConflictWarnings(
        from sourceID: String,
        to targetID: String,
        in state: inout NarrativeSnapshot
    ) {
        for index in state.conflictWarnings.indices where state.conflictWarnings[index].entityID == sourceID {
            state.conflictWarnings[index].entityID = targetID
        }
    }

    private static func migrateEventsAndThreads(
        from sourceID: String,
        to targetID: String,
        in state: inout NarrativeSnapshot
    ) {
        for eventID in Array(state.episodicEvents.keys) {
            guard var event = state.episodicEvents[eventID],
                  event.participantEntityIDs.contains(sourceID) else { continue }
            event.participantEntityIDs = deduplicatedStrings(
                event.participantEntityIDs.map { $0 == sourceID ? targetID : $0 }
            )
            state.episodicEvents[eventID] = event
        }
        for threadID in Array(state.threads.keys) {
            guard var thread = state.threads[threadID],
                  thread.relatedEntityIDs.contains(sourceID) else { continue }
            thread.relatedEntityIDs = deduplicatedStrings(
                thread.relatedEntityIDs.map { $0 == sourceID ? targetID : $0 }
            )
            state.threads[threadID] = thread
        }
    }

    private static func recomputeCurrentFactIDs(
        for entityIDs: Set<String>,
        in state: inout NarrativeSnapshot
    ) {
        guard !entityIDs.isEmpty else { return }
        var factIDsByEntity: [String: [String]] = [:]
        for fact in state.activeFacts.values where !fact.isRetracted && entityIDs.contains(fact.entityID) {
            factIDsByEntity[fact.entityID, default: []].append(fact.id)
        }
        for entityID in entityIDs {
            guard var page = state.entityPages[entityID] else { continue }
            page.currentFactIDs = (factIDsByEntity[entityID] ?? []).sorted()
            state.entityPages[entityID] = page
        }
    }

    private static func recordWarning(
        _ warning: StateConflictWarning,
        entityID: String,
        in state: inout NarrativeSnapshot
    ) {
        state.conflictWarnings.append(warning)
        if var page = state.entityPages[entityID],
           !page.conflictWarnings.contains(warning.message) {
            page.conflictWarnings.append(warning.message)
            state.entityPages[entityID] = page
        }
    }

    private static func applyThreadEvents(
        _ events: [ProspectiveThreadEvent],
        to state: inout NarrativeSnapshot
    ) {
        for event in events where !event.threadID.isEmpty {
            applyThreadEvent(event, to: &state)
        }
    }

    private static func applyThreadEvent(
        _ event: ProspectiveThreadEvent,
        to state: inout NarrativeSnapshot
    ) {
        switch event.kind {
        case .plant:
            applyThreadPlant(event, to: &state)
        case .promoteReady:
            applyThreadPromoteReady(event, to: &state)
        case .markEnacted:
            applyThreadLifecycle(event, target: .enacted, respectsTerminalLock: true, to: &state)
        case .markSatisfied:
            applyThreadLifecycle(event, target: .satisfied, respectsTerminalLock: false, to: &state)
        case .invalidate:
            applyThreadLifecycle(event, target: .invalidated, respectsTerminalLock: false, to: &state)
        case .updateMetadata:
            applyThreadMetadataUpdate(event, to: &state)
        }
    }

    private static func applyThreadPlant(
        _ event: ProspectiveThreadEvent,
        to state: inout NarrativeSnapshot
    ) {
        guard var existing = state.threads[event.threadID] else {
            state.threads[event.threadID] = makePlantedThread(from: event)
            return
        }
        guard event.authority >= existing.authority else { return }
        mergeThreadMetadata(from: event, into: &existing)
        state.threads[event.threadID] = existing
    }

    private static func makePlantedThread(from event: ProspectiveThreadEvent) -> ProspectiveThread {
        let goalText = (event.goal?.isEmpty == false)
            ? (event.goal ?? event.threadID)
            : event.threadID
        return ProspectiveThread(
            id: event.threadID,
            goal: goalText,
            activationCue: event.activationCue ?? "",
            recurrence: event.recurrence ?? .once,
            relatedEntityIDs: deduplicatedStrings(event.relatedEntityIDs ?? []),
            intendedHorizonNodeOffset: event.intendedHorizonNodeOffset,
            evidenceAnchors: event.evidenceAnchor.map { [$0] } ?? [],
            state: .pending,
            authority: event.authority,
            plantedAtNodeID: event.nodeID,
            updatedAtNodeID: event.nodeID,
            updatedAt: event.createdAt
        )
    }

    private static func applyThreadPromoteReady(
        _ event: ProspectiveThreadEvent,
        to state: inout NarrativeSnapshot
    ) {
        guard var existing = state.threads[event.threadID] else { return }
        if existing.state.isTerminal, event.authority < .authorDirective {
            return
        }
        // 一次性伏笔进入 enacted 后加锁，防止被低权威事件重复激活。
        if existing.state == .enacted,
           existing.recurrence == .once,
           event.authority < .authorDirective {
            state.conflictWarnings.append(enactedLockWarning(for: event, thread: existing))
            return
        }
        guard event.authority >= existing.authority else { return }
        existing.state = .ready
        mergeThreadMetadata(from: event, into: &existing)
        state.threads[event.threadID] = existing
    }

    private static func enactedLockWarning(
        for event: ProspectiveThreadEvent,
        thread: ProspectiveThread
    ) -> StateConflictWarning {
        StateConflictWarning(
            entityID: thread.relatedEntityIDs.first ?? thread.id,
            attribute: "thread:\(thread.id)",
            existingEventID: thread.id,
            existingAuthority: thread.authority,
            existingValue: thread.state.rawValue,
            rejectedEventID: event.id,
            rejectedAuthority: event.authority,
            rejectedValue: ThreadLifecycle.ready.rawValue,
            nodeID: event.nodeID,
            message: "一次性伏笔「\(thread.goal)」已处于 enacted 锁定态，已阻止重复激活"
        )
    }

    private static func applyThreadLifecycle(
        _ event: ProspectiveThreadEvent,
        target: ThreadLifecycle,
        respectsTerminalLock: Bool,
        to state: inout NarrativeSnapshot
    ) {
        guard var existing = state.threads[event.threadID] else { return }
        if respectsTerminalLock, existing.state.isTerminal, event.authority < .authorDirective {
            return
        }
        guard event.authority >= existing.authority else { return }
        existing.state = target
        mergeThreadMetadata(from: event, into: &existing)
        state.threads[event.threadID] = existing
    }

    private static func applyThreadMetadataUpdate(
        _ event: ProspectiveThreadEvent,
        to state: inout NarrativeSnapshot
    ) {
        guard var existing = state.threads[event.threadID],
              event.authority >= existing.authority else { return }
        mergeThreadMetadata(from: event, into: &existing)
        state.threads[event.threadID] = existing
    }

    private static func mergeThreadMetadata(
        from event: ProspectiveThreadEvent,
        into thread: inout ProspectiveThread
    ) {
        if let goal = event.goal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            thread.goal = goal
        }
        if let cue = event.activationCue, !cue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            thread.activationCue = cue
        }
        if let recurrence = event.recurrence {
            thread.recurrence = recurrence
        }
        if let related = event.relatedEntityIDs {
            thread.relatedEntityIDs = deduplicatedStrings(thread.relatedEntityIDs + related)
        }
        if let horizon = event.intendedHorizonNodeOffset {
            thread.intendedHorizonNodeOffset = horizon
        }
        if let anchor = event.evidenceAnchor, !thread.evidenceAnchors.contains(anchor) {
            thread.evidenceAnchors.append(anchor)
        }
        if event.authority > thread.authority {
            thread.authority = event.authority
        }
        thread.updatedAtNodeID = event.nodeID
        thread.updatedAt = event.createdAt
    }

    private static func applyEpisodicEvents(
        _ events: [EpisodicEvent],
        removedIDs: [String],
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        for removedID in removedIDs where !removedID.isEmpty {
            state.episodicEvents.removeValue(forKey: removedID)
        }

        for incoming in events {
            let trimmedTitle = incoming.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { continue }

            let resolvedNodeID = incoming.nodeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nodeID
                : incoming.nodeID
            let incomingParticipants = deduplicatedStrings(incoming.participantEntityIDs)

            guard let targetKey = findMatchingEpisodicEventKey(
                id: incoming.id,
                trimmedTitle: trimmedTitle,
                in: state.episodicEvents
            ), var merged = state.episodicEvents[targetKey] else {
                let created = makeEpisodicEvent(
                    from: incoming,
                    trimmedTitle: trimmedTitle,
                    participants: incomingParticipants,
                    nodeID: resolvedNodeID
                )
                state.episodicEvents[created.id] = created
                continue
            }

            merged.participantEntityIDs = deduplicatedStrings(merged.participantEntityIDs + incomingParticipants)
            if let incomingOffset = incoming.firstSeenUTF16Offset ?? incoming.quoteAnchor?.utf16Start {
                merged.firstSeenUTF16Offset = merged.firstSeenUTF16Offset.map { min($0, incomingOffset) } ?? incomingOffset
            }
            if incoming.authority < merged.authority {
                mergeLowAuthorityEpisodicEvent(incoming, into: &merged)
            } else {
                mergeAuthorizedEpisodicEvent(
                    incoming,
                    trimmedTitle: trimmedTitle,
                    resolvedNodeID: resolvedNodeID,
                    into: &merged
                )
            }
            state.episodicEvents[targetKey] = merged
        }
    }

    private static func findMatchingEpisodicEventKey(
        id: String,
        trimmedTitle: String,
        in events: [String: EpisodicEvent]
    ) -> String? {
        if !id.isEmpty, events[id] != nil {
            return id
        }
        var bestKey: String?
        for (key, candidate) in events {
            guard candidate.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmedTitle) == .orderedSame else {
                continue
            }
            if let currentBest = bestKey {
                if key < currentBest {
                    bestKey = key
                }
            } else {
                bestKey = key
            }
        }
        return bestKey
    }

    private static func makeEpisodicEvent(
        from incoming: EpisodicEvent,
        trimmedTitle: String,
        participants: [String],
        nodeID: String
    ) -> EpisodicEvent {
        let assignedID = incoming.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "evt_\(ContentHash.of(trimmedTitle).prefix(12))"
            : incoming.id
        return EpisodicEvent(
            id: assignedID,
            title: trimmedTitle,
            arcTitle: incoming.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines),
            scene: incoming.scene.trimmingCharacters(in: .whitespacesAndNewlines),
            participantEntityIDs: participants,
            cause: incoming.cause.trimmingCharacters(in: .whitespacesAndNewlines),
            development: incoming.development.trimmingCharacters(in: .whitespacesAndNewlines),
            outcome: incoming.outcome.trimmingCharacters(in: .whitespacesAndNewlines),
            status: incoming.status,
            authority: incoming.authority,
            quoteAnchor: incoming.quoteAnchor,
            firstSeenUTF16Offset: incoming.firstSeenUTF16Offset ?? incoming.quoteAnchor?.utf16Start,
            nodeID: nodeID,
            updatedAt: incoming.updatedAt
        )
    }

    private static func mergeLowAuthorityEpisodicEvent(
        _ incoming: EpisodicEvent,
        into merged: inout EpisodicEvent
    ) {
        fillIfEmpty(&merged.arcTitle, from: incoming.arcTitle)
        fillIfEmpty(&merged.scene, from: incoming.scene)
        fillIfEmpty(&merged.cause, from: incoming.cause)
        fillIfEmpty(&merged.development, from: incoming.development)
        fillIfEmpty(&merged.outcome, from: incoming.outcome)
        if merged.quoteAnchor == nil {
            merged.quoteAnchor = incoming.quoteAnchor
        }
    }

    private static func mergeAuthorizedEpisodicEvent(
        _ incoming: EpisodicEvent,
        trimmedTitle: String,
        resolvedNodeID: String,
        into merged: inout EpisodicEvent
    ) {
        // 仅作者显式编辑或旧标题为空时才覆写标题，防止后台抽取误标 EV 编号洗掉原事件标题。
        if incoming.authority == .authorDirective
            || merged.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.title = trimmedTitle
        }
        replaceIfNonEmpty(&merged.arcTitle, from: incoming.arcTitle)
        replaceIfNonEmpty(&merged.scene, from: incoming.scene)
        appendFieldIfNonEmpty(&merged.cause, from: incoming.cause)
        appendFieldIfNonEmpty(&merged.development, from: incoming.development)
        appendFieldIfNonEmpty(&merged.outcome, from: incoming.outcome)
        if merged.status != .resolved || incoming.authority == .authorDirective || incoming.status == .resolved {
            merged.status = incoming.status
        }
        if incoming.authority > merged.authority {
            merged.authority = incoming.authority
        }
        if let anchor = incoming.quoteAnchor {
            merged.quoteAnchor = anchor
        }
        merged.nodeID = resolvedNodeID
        if incoming.updatedAt >= merged.updatedAt {
            merged.updatedAt = incoming.updatedAt
        }
    }

    private static func fillIfEmpty(_ target: inout String, from raw: String) {
        if target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func replaceIfNonEmpty(_ target: inout String, from raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { target = clean }
    }

    private static func appendFieldIfNonEmpty(_ target: inout String, from raw: String) {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty {
            target = NarrativeText.appendUniqueSentences(target, clean, separator: "")
        }
    }

    public static func applyPyramidPatch(
        _ patch: NarrativePyramidPatch,
        to pyramid: inout NarrativePyramid
    ) {
        if patch.consumedRecentSceneCardsCount > 0 {
            let removeCount = min(patch.consumedRecentSceneCardsCount, pyramid.recentSceneCards.count)
            if removeCount > 0 {
                pyramid.recentSceneCards.removeFirst(removeCount)
            }
        }
        if patch.consumedClosedPlotlinesCount > 0 {
            let removeCount = min(patch.consumedClosedPlotlinesCount, pyramid.closedPlotlines.count)
            if removeCount > 0 {
                pyramid.closedPlotlines.removeFirst(removeCount)
            }
        }
        pyramid.volumeOneLiners = deduplicatedStrings(
            pyramid.volumeOneLiners + patch.addedVolumeOneLiners
        )
        pyramid.closedPlotlines = deduplicatedStrings(
            pyramid.closedPlotlines + patch.addedClosedPlotlines
        )
        pyramid.recentSceneCards = deduplicatedStrings(
            pyramid.recentSceneCards + patch.addedRecentSceneCards
        )
        if let version = patch.anchorIndexVersion, version > pyramid.anchorIndexVersion {
            pyramid.anchorIndexVersion = version
        }
    }

    public static func deduplicatedStrings(_ items: [String]) -> [String] {
        NarrativeText.deduplicatedNonEmptyStrings(items)
    }
}
