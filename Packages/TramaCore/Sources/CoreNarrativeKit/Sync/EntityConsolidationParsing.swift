import CoreModelKit
import CoreTextKit
import Foundation

extension EntityExtractor {

    public static func parseConsolidationResult(
        from raw: String,
        targetPages: [EntityPage],
        factsByEntity: [String: [WorldFactEvent]],
        idMapping: EntityResolver.ExtractionIDMapping,
        nodeID: String,
        now: Date = Date()
    ) throws -> PlotNodeDelta {
        let dto = try ExtractionSchema.decode(
            ExtractionSchema.EntityExtractionResponseDTO.self,
            from: raw,
            invalidMessage: "无法解析为整理结果 JSON 字典"
        )

        let targetByID = Dictionary(uniqueKeysWithValues: targetPages.map { ($0.id, $0) })
        var replacements: [EntityPage] = []

        for item in dto.entities {
            if item.changed == false {
                continue
            }
            let shortToken = EntityResolver.parseShortIDToken(item.id, prefix: "E")
            guard let resolvedID = shortToken.flatMap({ idMapping.entities.realID(for: $0) })
                    ?? (targetByID[item.id] != nil ? item.id : nil),
                  let baseline = targetByID[resolvedID],
                  !baseline.isLocked else {
                continue
            }

            var updated = baseline
            let candidateIdentity = item.identity.isEmpty ? baseline.identity : item.identity
            updated.identity = cleanField(
                candidateIdentity,
                maxLength: NarrativeConfig.EntityFieldLimit.identity,
                referenceTexts: []
            )
            let candidateSummary = item.summary.isEmpty ? baseline.summary : item.summary
            updated.summary = cleanField(
                candidateSummary,
                maxLength: NarrativeConfig.EntityFieldLimit.summary,
                referenceTexts: [updated.identity]
            )

            if updated.kind == .character {
                let candidateVoice = item.voiceProfile.isEmpty ? baseline.voiceProfile : item.voiceProfile
                updated.voiceProfile = cleanField(
                    candidateVoice,
                    maxLength: NarrativeConfig.EntityFieldLimit.voiceProfile,
                    referenceTexts: [updated.identity, updated.summary]
                )
            } else {
                updated.voiceProfile = ""
            }

            if !item.hardBoundaries.isEmpty {
                updated.hardBoundaries = NarrativeTextUtilities.deduplicatedNonEmptyStrings(item.hardBoundaries)
            }

            let changed = updated.identity != baseline.identity
                || updated.summary != baseline.summary
                || updated.voiceProfile != baseline.voiceProfile
                || updated.hardBoundaries != baseline.hardBoundaries
            if changed {
                updated.updatedAt = now
                replacements.append(updated)
            }
        }

        let retractedFacts = parseNegatedFactIDs(
            dto.negatedFactIDs,
            nodeID: nodeID,
            existingFactsByEntity: factsByEntity,
            idMapping: idMapping,
            now: now
        )

        return PlotNodeDelta(
            entityPageReplacements: replacements,
            factEvents: retractedFacts
        )
    }

    public static func parseNegatedFactIDs(
        _ rawNegated: [String],
        nodeID: String,
        existingFactsByEntity: [String: [WorldFactEvent]],
        idMapping: EntityResolver.ExtractionIDMapping?,
        now: Date = Date()
    ) -> [WorldFactEvent] {
        var factByID: [String: WorldFactEvent] = [:]
        for facts in existingFactsByEntity.values {
            for fact in facts where !fact.id.isEmpty {
                factByID[fact.id] = fact
            }
        }
        let targets = DeltaExtractor.resolveNegatedTargets(
            rawNegated,
            prefix: "F",
            mapping: idMapping?.facts,
            existingByID: factByID,
            id: \.id
        )
        return targets.map { entry in
            let target = entry.target
            return WorldFactEvent(
                id: "\(nodeID)_retract_\(entry.index)_\(ContentHash.of(target.id).prefix(8))",
                entityID: target.entityID,
                attribute: target.attribute,
                value: target.value,
                nodeID: nodeID,
                authority: .canonProseQuote,
                supersedesEventID: target.id,
                quoteAnchor: nil,
                isRetracted: true,
                createdAt: now
            )
        }
    }

    static func cleanField(
        _ text: String,
        maxLength: Int,
        referenceTexts: [String]
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let deduped = NarrativeTextUtilities.deduplicateCrossFieldText(
            primary: trimmed,
            referenceTexts: referenceTexts
        )
        return NarrativeTextUtilities.trimToSentenceBoundary(deduped, maxLength: maxLength)
    }

    static func isEntityMentionedInGrounding(
        name: String,
        aliases: [String],
        text: String
    ) -> Bool {
        let candidates = ([name] + aliases)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !EntityResolver.isGenericRoleTerm($0) }
        guard !candidates.isEmpty else { return false }
        let normalizedText = NarrativeTextUtilities.normalizeName(text)
        return candidates.contains { candidate in
            if text.localizedCaseInsensitiveContains(candidate) {
                return true
            }
            let normCandidate = NarrativeTextUtilities.normalizeName(candidate)
            return normCandidate.count >= 2 && normalizedText.contains(normCandidate)
        }
    }

    public static func parseKind(_ raw: String) -> EntityKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "character", "人物":
            return .character
        case "location", "地点":
            return .location
        case "artifact", "物件":
            return .artifact
        case "lore", "世界观":
            return .lore
        default:
            return nil
        }
    }
}
