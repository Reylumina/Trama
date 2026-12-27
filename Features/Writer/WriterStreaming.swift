import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension WriterController {

    // MARK: - 流式调度（Trama）

    func run(
        client: any LLMClient,
        provider: ProviderSetting,
        plan: PromptBudget,
        prepared: WriterPreparedPrompt,
        session: ProjectSession,
        store: AppStore,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?
    ) {
        let messages = prepared.messages
        let engine = session.streaming
        engine.beginGeneration(messageID: messageID)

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

        session.conversation.recordRequestSnapshot(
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
            toolHistory: prepared.toolHistory,
            session: session,
            store: store,
            messageID: messageID,
            isNewMessage: isNewMessage,
            fallbackVariant: fallbackVariant,
            model: model
        )
        let runTask = Task { @MainActor in
            await self.runGeneration(context)
        }
        engine.attachTask(runTask)
    }

    private struct GenerationRunContext {
        let request: LLMRequest
        let client: any LLMClient
        let useStreaming: Bool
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
        let engine = context.session.streaming
        var failure: Error?
        do {
            if context.useStreaming {
                try await runStreamingToolLoop(
                    request: context.request,
                    client: context.client,
                    toolHistory: context.toolHistory,
                    session: context.session,
                    store: context.store,
                    messageID: context.messageID
                )
            } else {
                try await engine.runNonStreamingCompletion(
                    context.request,
                    client: context.client,
                    messageID: context.messageID
                )
            }
        } catch {
            failure = error
        }
        let produced = engine.finish(
            failure: failure,
            feedback: context.store.feedback,
            messageID: context.messageID,
            isNewMessage: context.isNewMessage,
            fallbackVariant: context.fallbackVariant,
            model: context.model
        )
        #if DEBUG
        if let produced, LaunchArguments.mockStream {
            print("[MOCK STREAM DONE] chars=\(produced.count)")
        }
        #else
        _ = produced
        #endif
    }

    @MainActor
    private func runStreamingToolLoop(
        request: LLMRequest,
        client: any LLMClient,
        toolHistory: [LLMMessage],
        session: ProjectSession,
        store: AppStore,
        messageID: String
    ) async throws {
        let engine = session.streaming
        defer { engine.setActiveToolStatus(nil) }
        var currentRequest = request
        var round = 0
        while round <= NarrativeReadTools.maxStepsPerTurn {
            if round == NarrativeReadTools.maxStepsPerTurn {
                currentRequest.tools = nil
                currentRequest.toolChoiceName = nil
            }
            guard let outcome = try await engine.streamSingleRound(
                currentRequest,
                round: round,
                client: client,
                messageID: messageID
            ) else {
                return
            }
            guard !Task.isCancelled, !engine.isStopRequested else { return }
            guard !outcome.toolCalls.isEmpty,
                  round < NarrativeReadTools.maxStepsPerTurn else {
                if let finishReason = outcome.finishReason {
                    engine.handleStreamEvent(.finished(reason: finishReason), messageID: messageID)
                }
                return
            }

            if !outcome.text.isEmpty {
                engine.resetRoundBuffers(messageID: messageID)
            }
            engine.setActiveToolStatus(toolStatusDescription(for: outcome.toolCalls))
            let executions = await executeReadToolsInBackground(
                outcome.toolCalls,
                toolHistory: toolHistory,
                session: session,
                store: store
            )
            guard !Task.isCancelled, !engine.isStopRequested else { return }
            appendToolRoundMessages(to: &currentRequest, outcome: outcome, executions: executions)
            currentRequest.attemptId = UUID().uuidString
            round += 1
        }
    }

    private func appendToolRoundMessages(
        to request: inout LLMRequest,
        outcome: StreamRoundOutcome,
        executions: [NarrativeToolExecution]
    ) {
        request.hasContinuationTailTuple = false
        request.messages.append(
            .assistantToolCalls(
                outcome.toolCalls,
                content: outcome.text,
                reasoningContent: outcome.reasoning.isEmpty ? nil : outcome.reasoning,
                reasoningSignature: outcome.reasoningSignature
            )
        )
        for exec in executions {
            request.messages.append(.toolResult(callID: exec.callID, content: exec.output))
        }
    }

    private func toolStatusDescription(for calls: [LLMToolCall]) -> String {
        guard let first = calls.first else { return "正在查阅设定…" }
        switch first.functionName {
        case NarrativeReadTools.grepManuscriptName:
            return "正在回查前文…"
        case NarrativeReadTools.readEntityPageName:
            return "正在查阅设定档案…"
        case NarrativeReadTools.restoreTurnName:
            return "正在回看前文对话…"
        default:
            return "正在检索前文…"
        }
    }

    private func executeReadToolsInBackground(
        _ calls: [LLMToolCall],
        toolHistory: [LLMMessage],
        session: ProjectSession,
        store: AppStore
    ) async -> [NarrativeToolExecution] {
        let needsBodyPages = calls.contains { $0.functionName == NarrativeReadTools.grepManuscriptName }
        let workspace = session.narrative.ensureState()
        let materializedState = workspace.currentState()
        let povCharacterID = workspace.activePOVCharacterID
        let causalLimit = session.continuationAnchor
        let losslessHistory = calls.contains { $0.functionName == NarrativeReadTools.restoreTurnName }
            ? toolHistory
            : []

        let canReadByPage = session.canReadByPage
        let pageCount = session.bodyPageCount
        let fileStore = store.fileStore
        let projectID = session.project.id
        let fallbackManuscript = (!needsBodyPages || (canReadByPage && pageCount > 0)) ? nil : session.manuscript
        let cachedBM25 = needsBodyPages ? session.narrative.incrementalBM25 : nil

        return await Self.performReadToolCalls(
            calls,
            needsBodyPages: needsBodyPages,
            projectID: projectID,
            canReadByPage: canReadByPage,
            pageCount: pageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript,
            causalLimit: causalLimit,
            materializedState: materializedState,
            losslessHistory: losslessHistory,
            cachedBM25: cachedBM25,
            povCharacterID: povCharacterID
        )
    }

    private nonisolated static func performReadToolCalls(
        _ calls: [LLMToolCall],
        needsBodyPages: Bool,
        projectID: String,
        canReadByPage: Bool,
        pageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        causalLimit: Int?,
        materializedState: NarrativeSnapshot,
        losslessHistory: [LLMMessage],
        cachedBM25: ManuscriptIndex.IncrementalBM25Index?,
        povCharacterID: String?
    ) async -> [NarrativeToolExecution] {
        let pages: [String] = needsBodyPages
            ? ProjectSession.loadManuscriptPages(
                projectID: projectID,
                canReadByPage: canReadByPage,
                bodyPageCount: pageCount,
                fileStore: fileStore,
                fallbackManuscript: fallbackManuscript
            )
            : []
        let context = NarrativeToolContext(
            pages: pages,
            causalLimit: causalLimit,
            materializedState: materializedState,
            losslessHistory: losslessHistory,
            bm25Index: cachedBM25,
            povCharacterID: povCharacterID
        )
        return calls.map { call in
            if Task.isCancelled {
                return NarrativeToolExecution(callID: call.id, toolName: call.functionName, output: "")
            }
            return NarrativeReadTools.execute(call: call, context: context)
        }
    }
}
