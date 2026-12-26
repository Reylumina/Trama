import CoreContextKit
import CoreModelKit
import Foundation
import CoreLLMKit
import CoreRecallKit

extension WriterController {

    // MARK: - 流式调度（Muse）

    func run(
        client: any LLMClient,
        provider: ProviderSetting,
        plan: PromptBudget,
        prepared: MusePreparedPrompt,
        session: ProjectSession,
        store: AppStore,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?
    ) {
        let messages = prepared.messages
        prepareForGeneration(session: session, messageID: messageID)

        let useStreaming = store.settings.streamByDefault && provider.stream
        let model = provider.resolvedModel
        let request = LLMRequest(
            model: model,
            messages: messages,
            stream: useStreaming,
            temperature: provider.temperature,
            maxTokens: plan.outputBudget,
            attemptId: UUID().uuidString,
            tools: prepared.tools.isEmpty ? nil : prepared.tools,
            ephemeralTailInstruction: prepared.ephemeralTailInstruction,
            promptCacheKey: prepared.promptCacheKey,
            extendedCacheTTL: true,
            hasContinuationTailTuple: prepared.hasContinuationTailTuple
        )

        // 记录本次实际发出的提示词，供「提示词回看」。
        session.recordRequestSnapshot(
            model: model,
            messages: messages,
            sourceIds: prepared.sourceIds,
            omittedHistoryMessages: prepared.omittedHistoryMessages,
            maxTokens: request.maxTokens,
            inputBudgetTokens: plan.effectiveInputBudget,
            contextWindow: plan.contextWindow
                ?? ModelContextCatalog.contextWindow(for: model),
            estimatedInputTokens: prepared.estimatedInputTokens
        )

        let context = GenerationRunContext(
            request: request,
            client: client,
            useStreaming: useStreaming,
            toolManuscript: prepared.toolManuscript,
            toolCausalLimit: prepared.toolCausalLimit,
            toolIndex: prepared.toolIndex,
            deliveredParagraphNumbers: prepared.deliveredParagraphNumbers,
            toolHistory: prepared.toolHistory,
            session: session,
            store: store,
            messageID: messageID,
            isNewMessage: isNewMessage,
            fallbackVariant: fallbackVariant,
            model: model
        )
        task = Task { @MainActor in
            await runGeneration(context)
        }
    }

    private struct GenerationRunContext {
        let request: LLMRequest
        let client: any LLMClient
        let useStreaming: Bool
        let toolManuscript: String
        let toolCausalLimit: Int?
        let toolIndex: ManuscriptRecallIndex?
        let deliveredParagraphNumbers: Set<Int>
        let toolHistory: [LLMMessage]
        let session: ProjectSession
        let store: AppStore
        let messageID: String
        let isNewMessage: Bool
        let fallbackVariant: Int?
        let model: String
    }

    @MainActor
    private func runGeneration(_ context: GenerationRunContext) async {
        var failure: Error?
        do {
            if context.useStreaming {
                try await runStreamingToolLoop(
                    request: context.request,
                    client: context.client,
                    toolManuscript: context.toolManuscript,
                    toolCausalLimit: context.toolCausalLimit,
                    toolIndex: context.toolIndex,
                    deliveredParagraphNumbers: context.deliveredParagraphNumbers,
                    toolHistory: context.toolHistory,
                    session: context.session,
                    messageID: context.messageID
                )
            } else {
                try await runNonStreamingCompletion(
                    context.request,
                    client: context.client,
                    session: context.session,
                    messageID: context.messageID
                )
            }
        } catch {
            failure = error
        }
        finish(
            failure: failure,
            session: context.session,
            store: context.store,
            messageID: context.messageID,
            isNewMessage: context.isNewMessage,
            fallbackVariant: context.fallbackVariant,
            model: context.model
        )
    }

    @MainActor
    private func runStreamingToolLoop(
        request: LLMRequest,
        client: any LLMClient,
        toolManuscript: String,
        toolCausalLimit: Int?,
        toolIndex: ManuscriptRecallIndex?,
        deliveredParagraphNumbers: Set<Int>,
        toolHistory: [LLMMessage],
        session: ProjectSession,
        messageID: String
    ) async throws {
        defer { activeToolStatus = nil }
        let toolContext = MuseRecallToolContext(
            manuscript: toolManuscript,
            continuationAnchor: toolCausalLimit
        )
        let resolvedToolIndex = await resolveToolIndex(
            existing: toolIndex,
            manuscript: toolManuscript,
            causalLimit: toolCausalLimit,
            session: session
        )
        var deliveredParagraphs = deliveredParagraphNumbers
        var currentRequest = request
        var round = 0
        while round <= MuseRecallTools.maxStepsPerTurn {
            guard let outcome = try await streamSingleRound(
                currentRequest,
                round: round,
                client: client,
                session: session,
                messageID: messageID
            ) else {
                return
            }
            guard !Task.isCancelled, !stopRequested else { return }
            guard !outcome.toolCalls.isEmpty,
                  round < MuseRecallTools.maxStepsPerTurn else {
                if let finishReason = outcome.finishReason {
                    handleStreamEvent(.finished(reason: finishReason), session: session, messageID: messageID)
                }
                return
            }

            if !outcome.text.isEmpty {
                resetRoundStreamingBuffers(session: session, messageID: messageID)
            }
            activeToolStatus = toolStatusDescription(for: outcome.toolCalls)
            guard let activeIndex = resolvedToolIndex else { return }
            let executions = await executeReadToolsInBackground(
                outcome.toolCalls,
                index: activeIndex,
                context: toolContext,
                toolHistory: toolHistory,
                deliveredParagraphs: deliveredParagraphs
            )
            guard !Task.isCancelled, !stopRequested else { return }
            for execution in executions {
                deliveredParagraphs.formUnion(execution.newlyDeliveredParagraphs)
            }
            appendRecallToolRoundMessages(
                to: &currentRequest,
                outcome: outcome,
                executions: executions,
                round: round
            )
            currentRequest.attemptId = UUID().uuidString
            round += 1
        }
    }

    private func resolveToolIndex(
        existing: ManuscriptRecallIndex?,
        manuscript: String,
        causalLimit: Int?,
        session: ProjectSession
    ) async -> ManuscriptRecallIndex? {
        if let existing { return existing }
        guard !manuscript.isEmpty else { return nil }
        let cache = session.recallIndexCache
        return await Self.buildRecallIndex(
            cache: cache,
            manuscript: manuscript,
            causalLimit: causalLimit
        )
    }

    private nonisolated static func buildRecallIndex(
        cache: RecallIndexCache,
        manuscript: String,
        causalLimit: Int?
    ) async -> ManuscriptRecallIndex? {
        cache.index(manuscript: manuscript, continuationAnchor: causalLimit)
    }

    private func appendRecallToolRoundMessages(
        to request: inout LLMRequest,
        outcome: WriterStreamRoundOutcome,
        executions: [MuseRecallToolExecution],
        round: Int
    ) {
        request.messages.append(
            .assistantToolCalls(
                outcome.toolCalls,
                content: outcome.text,
                reasoningContent: outcome.reasoning.isEmpty ? nil : outcome.reasoning
            )
        )
        let appendsFinalConstraint = round == MuseRecallTools.maxStepsPerTurn - 1
        for (execIndex, exec) in executions.enumerated() {
            let content = (appendsFinalConstraint && execIndex == executions.count - 1)
                ? exec.output + MuseRecallTools.finalRoundConstraint
                : exec.output
            request.messages.append(.toolResult(callID: exec.callID, content: content))
        }
    }

    private func toolStatusDescription(for calls: [LLMToolCall]) -> String {
        guard let first = calls.first else { return "正在精读原文…" }
        switch first.functionName {
        case MuseRecallTools.searchManuscriptName:
            return "正在检索前文…"
        case MuseRecallTools.readManuscriptName:
            return "正在精读原文…"
        case MuseRecallTools.restoreTurnName:
            return "正在回看前文对话…"
        default:
            return "正在检索前文…"
        }
    }

    private func executeReadToolsInBackground(
        _ calls: [LLMToolCall],
        index: ManuscriptRecallIndex,
        context: MuseRecallToolContext,
        toolHistory: [LLMMessage],
        deliveredParagraphs: Set<Int>
    ) async -> [MuseRecallToolExecution] {
        var roundContext = context
        roundContext.losslessHistory = calls.contains {
            $0.functionName == MuseRecallTools.restoreTurnName
        } ? toolHistory : []
        return await Self.performRecallToolCalls(
            calls,
            index: index,
            context: roundContext,
            deliveredParagraphs: deliveredParagraphs
        )
    }

    private nonisolated static func performRecallToolCalls(
        _ calls: [LLMToolCall],
        index: ManuscriptRecallIndex,
        context: MuseRecallToolContext,
        deliveredParagraphs: Set<Int>
    ) async -> [MuseRecallToolExecution] {
        var currentDelivered = deliveredParagraphs
        var results: [MuseRecallToolExecution] = []
        results.reserveCapacity(calls.count)
        for call in calls {
            if Task.isCancelled {
                results.append(MuseRecallToolExecution(
                    callID: call.id,
                    toolName: call.functionName,
                    output: ""
                ))
                continue
            }
            let execution = MuseRecallTools.execute(
                call: call,
                context: context,
                index: index,
                deliveredParagraphs: currentDelivered
            )
            currentDelivered.formUnion(execution.newlyDeliveredParagraphs)
            results.append(execution)
        }
        return results
    }
}
