import Foundation

extension StateReducer {

    static func applyThreadEvents(
        _ events: [ProspectiveThreadEvent],
        to state: inout NarrativeSnapshot
    ) {
        for event in events where !event.threadID.isEmpty {
            switch event.kind {
            case .plant:
                guard var existing = state.threads[event.threadID] else {
                    let goalText = (event.goal?.isEmpty == false)
                        ? (event.goal ?? event.threadID)
                        : event.threadID
                    let created = ProspectiveThread(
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
                    state.threads[event.threadID] = created
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .promoteReady:
                guard var existing = state.threads[event.threadID] else { continue }
                if existing.state.isTerminal, event.authority < .authorDirective {
                    continue
                }
                // 一次性伏笔进入 enacted 后加锁，防止被低权威事件重复激活。
                if existing.state == .enacted,
                   existing.recurrence == .once,
                   event.authority < .authorDirective {
                    let warning = StateConflictWarning(
                        entityID: existing.relatedEntityIDs.first ?? existing.id,
                        attribute: "thread:\(existing.id)",
                        existingEventID: existing.id,
                        existingAuthority: existing.authority,
                        existingValue: existing.state.rawValue,
                        rejectedEventID: event.id,
                        rejectedAuthority: event.authority,
                        rejectedValue: ThreadLifecycle.ready.rawValue,
                        nodeID: event.nodeID,
                        message: "一次性伏笔「\(existing.goal)」已处于 enacted 锁定态，已阻止重复激活"
                    )
                    state.conflictWarnings.append(warning)
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                existing.state = .ready
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .markEnacted:
                guard var existing = state.threads[event.threadID] else { continue }
                if existing.state.isTerminal, event.authority < .authorDirective {
                    continue
                }
                guard event.authority >= existing.authority else { continue }
                existing.state = .enacted
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .markSatisfied:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                existing.state = .satisfied
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .invalidate:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                existing.state = .invalidated
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing

            case .updateMetadata:
                guard var existing = state.threads[event.threadID] else { continue }
                guard event.authority >= existing.authority else { continue }
                mergeThreadMetadata(from: event, into: &existing)
                state.threads[event.threadID] = existing
            }
        }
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

    static func applyEpisodicEvents(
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
        return events.keys.sorted().first { key in
            guard let candidate = events[key] else { return false }
            return candidate.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmedTitle) == .orderedSame
        }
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
            target = EntityResolver.appendUniqueSentences(target, clean, separator: "")
        }
    }

    static func applyPyramidPatch(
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
}
