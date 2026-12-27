import CoreLLMKit
import Foundation
import Observation

@Observable
@MainActor
final class WriterModelSheetViewModel {
    private(set) var metadataRevision = 0
    private var fetchGeneration = 0
    private(set) var models: [String] = []
    private(set) var isFetchingModels = false
    var showingModelPicker = false
    var errorMessage: String?
    private var fetchTask: Task<Void, Never>?

    func configuredProviders(in store: AppStore) -> [ProviderSetting] {
        store.settings.providers.filter { store.credentials.isProviderConfigured($0) }
    }

    func activeProvider(in store: AppStore) -> ProviderSetting? {
        if let provider = store.settings.activeProvider,
           store.credentials.isProviderConfigured(provider) {
            return provider
        }
        return configuredProviders(in: store).first
    }

    func thinkingCapability(for provider: ProviderSetting, in store: AppStore) -> ThinkingCapability {
        _ = metadataRevision
        return provider.thinkingCapability(cache: store.credentials.environment.thinkingCache)
    }

    func resetAndPrefetch(in store: AppStore) async {
        fetchTask?.cancel()
        fetchTask = nil
        fetchGeneration &+= 1
        let generation = fetchGeneration
        let expectedID = activeProvider(in: store)?.id
        models = []
        isFetchingModels = false
        await prefetchSpecsIfNeeded(expectedID: expectedID, generation: generation, in: store)
    }

    func fetchModels(for provider: ProviderSetting, in store: AppStore) {
        guard !isFetchingModels else { return }
        fetchTask?.cancel()
        let expectedID = provider.id
        fetchGeneration &+= 1
        let generation = fetchGeneration
        isFetchingModels = true
        fetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFetchModels(
                provider: provider,
                expectedID: expectedID,
                generation: generation,
                in: store
            )
            if self.fetchGeneration == generation {
                self.fetchTask = nil
            }
        }
    }

    func applyModel(_ model: String, providerID: String, in store: AppStore) {
        let cache = store.credentials.environment.thinkingCache
        store.updateProvider(id: providerID) { provider in
            provider.model = model
            provider.thinkingLevel = provider.effectiveThinkingLevel(cache: cache)
        }
    }

    func cancelTasks() {
        fetchTask?.cancel()
        fetchTask = nil
        fetchGeneration &+= 1
        isFetchingModels = false
    }

    private func prefetchSpecsIfNeeded(
        expectedID: String?,
        generation: Int,
        in store: AppStore
    ) async {
        guard let expectedID,
              let provider = activeProvider(in: store),
              provider.id == expectedID,
              store.credentials.isProviderConfigured(provider),
              !store.credentials.environment.thinkingCache.hasCachedSpecs(providerID: provider.id),
              let client = try? store.makeClient(for: provider) else { return }
        _ = try? await client.listModels()
        guard !Task.isCancelled,
              generation == fetchGeneration,
              activeProvider(in: store)?.id == expectedID else { return }
        metadataRevision += 1
    }

    private func performFetchModels(
        provider: ProviderSetting,
        expectedID: String,
        generation: Int,
        in store: AppStore
    ) async {
        do {
            let client = try store.makeClient(for: provider)
            let list = try await client.listModels()
            guard generation == fetchGeneration,
                  activeProvider(in: store)?.id == expectedID else { return }
            isFetchingModels = false
            guard !Task.isCancelled else { return }
            metadataRevision += 1
            guard !list.isEmpty else {
                errorMessage = "服务端没有返回任何模型"
                return
            }
            models = list
            showingModelPicker = true
        } catch {
            guard generation == fetchGeneration,
                  activeProvider(in: store)?.id == expectedID else { return }
            isFetchingModels = false
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = "读取模型失败：\(error.localizedDescription)"
        }
    }
}
