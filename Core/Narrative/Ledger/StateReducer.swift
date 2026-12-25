import Foundation

/// 确定性状态归约器：统一仲裁权威等级覆写、分离客观事实与角色认知，并推进伏笔状态机。
enum StateReducer {
    static func emptyState(rootNodeID: String) -> NarrativeSnapshot {
        NarrativeSnapshot(atNodeID: rootNodeID, pathNodeIDs: [])
    }

    @discardableResult
    static func apply(
        delta: PlotNodeDelta,
        nodeID: String,
        timestamp: Date = Date(),
        to state: inout NarrativeSnapshot
    ) -> [EntityMergeDirective] {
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
        applyFactEvents(
            delta.factEvents,
            nodeID: nodeID,
            affectedEntityIDs: &affectedEntityIDs,
            to: &state
        )
        recomputeCurrentFactIDs(for: affectedEntityIDs, in: &state)
        applyEpistemicBeliefs(delta.epistemicBeliefs, nodeID: nodeID, to: &state)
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
            existing.kind = incoming.kind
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
            existing.enabled = incoming.enabled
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

            let mergedTarget = EntityResolver.mergeEntityPage(
                into: targetPage,
                from: sourcePage,
                preferredName: merge.canonicalName.isEmpty ? nil : merge.canonicalName,
                extraAliases: merge.extraAliases,
                now: merge.mergedAt
            )
            state.entityPages[merge.targetID] = mergedTarget
            state.entityPages.removeValue(forKey: merge.sourceID)
            affected.insert(merge.targetID)
            accepted.append(merge)

            migrateFacts(from: merge.sourceID, to: merge.targetID, in: &state)
            migrateBeliefs(from: merge.sourceID, to: merge.targetID, in: &state)
            migrateEventsAndThreads(from: merge.sourceID, to: merge.targetID, in: &state)
            migrateConflictWarnings(from: merge.sourceID, to: merge.targetID, in: &state)
        }
        return (affected, accepted)
    }

    private static func migrateConflictWarnings(
        from sourceID: String,
        to targetID: String,
        in state: inout NarrativeSnapshot
    ) {
        for idx in state.conflictWarnings.indices where state.conflictWarnings[idx].entityID == sourceID {
            state.conflictWarnings[idx].entityID = targetID
        }
    }

    private static func migrateFacts(
        from sourceID: String,
        to targetID: String,
        in state: inout NarrativeSnapshot
    ) {
        for (oldKey, fact) in Array(state.activeFacts) where fact.entityID == sourceID {
            state.activeFacts.removeValue(forKey: oldKey)
            var migrated = fact
            migrated.entityID = targetID
            let targetSlot = migrated.slotKey
            if let existing = state.activeFacts[targetSlot],
               existing.authority > migrated.authority
                || (existing.authority == migrated.authority && existing.createdAt >= migrated.createdAt) {
                continue
            }
            state.activeFacts[targetSlot] = migrated
        }
        for idx in state.factHistory.indices where state.factHistory[idx].entityID == sourceID {
            state.factHistory[idx].entityID = targetID
        }
    }

    private static func migrateBeliefs(
        from sourceID: String,
        to targetID: String,
        in state: inout NarrativeSnapshot
    ) {
        for (oldKey, belief) in Array(state.epistemicBeliefs) where belief.characterID == sourceID {
            state.epistemicBeliefs.removeValue(forKey: oldKey)
            var migrated = belief
            migrated.characterID = targetID
            let targetSlot = migrated.slotKey
            if let existing = state.epistemicBeliefs[targetSlot],
               existing.authority > migrated.authority
                || (existing.authority == migrated.authority && existing.updatedAt >= migrated.updatedAt) {
                continue
            }
            state.epistemicBeliefs[targetSlot] = migrated
        }
        for idx in state.beliefHistory.indices where state.beliefHistory[idx].characterID == sourceID {
            state.beliefHistory[idx].characterID = targetID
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

    private static func applyFactEvents(
        _ events: [WorldFactEvent],
        nodeID: String,
        affectedEntityIDs: inout Set<String>,
        to state: inout NarrativeSnapshot
    ) {
        for rawEvent in events where !rawEvent.entityID.isEmpty && !rawEvent.attribute.isEmpty {
            guard state.entityPages[rawEvent.entityID] != nil else { continue }
            var event = rawEvent
            if event.isRetracted {
                if state.activeFacts[event.slotKey] == nil,
                   let canonicalAttr = WorldFactEvent.canonicalAttribute(
                       event.attribute,
                       entityKind: state.entityPages[event.entityID]?.kind
                   ),
                   state.activeFacts["\(event.entityID)\u{1F}\(canonicalAttr)"] != nil {
                    event.attribute = canonicalAttr
                }
            } else {
                let canonicalAttr = WorldFactEvent.canonicalAttribute(
                    event.attribute,
                    entityKind: state.entityPages[event.entityID]?.kind
                )
                if let canonicalAttr {
                    event.attribute = canonicalAttr
                } else if event.authority < .authorDirective {
                    continue
                }
            }
            state.factHistory.append(event)
            affectedEntityIDs.insert(event.entityID)

            if let current = state.activeFacts[event.slotKey], event.authority < current.authority {
                if event.isRetracted || event.value != current.value {
                    let attempted = event.isRetracted ? "<撤回>" : event.value
                    let warning = StateConflictWarning(
                        entityID: event.entityID,
                        attribute: event.attribute,
                        existingEventID: current.id,
                        existingAuthority: current.authority,
                        existingValue: current.value,
                        rejectedEventID: event.id,
                        rejectedAuthority: event.authority,
                        rejectedValue: attempted,
                        nodeID: nodeID,
                        message: "「\(event.attribute)」保留高权威设定「\(current.value)」，已拦截低权威变更为「\(attempted)」"
                    )
                    recordWarning(warning, entityID: event.entityID, in: &state)
                }
                continue
            }

            let previousID = state.activeFacts[event.slotKey]?.id
            if event.isRetracted {
                state.activeFacts.removeValue(forKey: event.slotKey)
            } else {
                var accepted = event
                if accepted.supersedesEventID == nil {
                    accepted.supersedesEventID = previousID
                }
                state.activeFacts[event.slotKey] = accepted
            }
        }
    }

    private static func recomputeCurrentFactIDs(
        for entityIDs: Set<String>,
        in state: inout NarrativeSnapshot
    ) {
        for entityID in entityIDs {
            guard var page = state.entityPages[entityID] else { continue }
            page.currentFactIDs = state.facts(for: entityID).map(\.id)
            state.entityPages[entityID] = page
        }
    }

    private static func applyEpistemicBeliefs(
        _ beliefs: [EpistemicBelief],
        nodeID: String,
        to state: inout NarrativeSnapshot
    ) {
        for belief in beliefs where !belief.characterID.isEmpty && !belief.topic.isEmpty {
            guard state.entityPages[belief.characterID] != nil else { continue }
            state.beliefHistory.append(belief)

            // 若显式指向被覆盖的旧认知 ID，仅限同一角色内按 ID 定位原槽位，防止跨角色误删或换措辞残留双份。
            let supersededEntry: (key: String, value: EpistemicBelief)?
            if let targetID = belief.supersedesBeliefID, !targetID.isEmpty {
                supersededEntry = state.epistemicBeliefs.first {
                    $0.value.characterID == belief.characterID && $0.value.id == targetID
                }
            } else {
                supersededEntry = nil
            }
            let targetSlotCurrent = state.epistemicBeliefs[belief.slotKey]
            let candidates = [supersededEntry?.value, targetSlotCurrent].compactMap { $0 }
            let current = candidates.max { lhs, rhs in
                if lhs.authority != rhs.authority { return lhs.authority < rhs.authority }
                return lhs.updatedAt < rhs.updatedAt
            }

            if let current, belief.authority < current.authority {
                if belief.isRetracted
                    || belief.believedTruth != current.believedTruth
                    || belief.knowsSecret != current.knowsSecret {
                    let attempted = belief.isRetracted ? "<撤回>" : belief.believedTruth
                    let warning = StateConflictWarning(
                        entityID: belief.characterID,
                        attribute: "belief:\(belief.topic)",
                        existingEventID: current.id,
                        existingAuthority: current.authority,
                        existingValue: current.believedTruth,
                        rejectedEventID: belief.id,
                        rejectedAuthority: belief.authority,
                        rejectedValue: attempted,
                        nodeID: nodeID,
                        message: "角色认知「\(belief.topic)」保留高权威记录「\(current.believedTruth)」，已拦截低权威修改"
                    )
                    recordWarning(warning, entityID: belief.characterID, in: &state)
                }
                continue
            }

            if let oldKey = supersededEntry?.key, oldKey != belief.slotKey {
                state.epistemicBeliefs.removeValue(forKey: oldKey)
            }
            if belief.isRetracted {
                state.epistemicBeliefs.removeValue(forKey: supersededEntry?.key ?? belief.slotKey)
            } else {
                var accepted = belief
                if accepted.supersedesBeliefID == nil {
                    accepted.supersedesBeliefID = current?.id
                }
                state.epistemicBeliefs[accepted.slotKey] = accepted
            }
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

    static func deduplicatedStrings(_ items: [String]) -> [String] {
        EntityResolver.deduplicatedNonEmptyStrings(items)
    }
}
