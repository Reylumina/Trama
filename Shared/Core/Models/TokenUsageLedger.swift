import Foundation

/// 单日 Token 用量分桶，按本地日期 `YYYY-MM-DD` 聚合。
struct TokenUsageDayBucket: Codable, Hashable, Identifiable {
    var dayKey: String
    var promptTokens: Int
    var completionTokens: Int
    var cachedTokens: Int
    var requestCount: Int

    var id: String { dayKey }
    var totalTokens: Int { promptTokens + completionTokens }
    var uncachedPromptTokens: Int { max(0, promptTokens - cachedTokens) }
}

/// 按服务商与模型聚合的 Token 用量分桶。
struct TokenUsageModelBucket: Codable, Hashable, Identifiable {
    var provider: String
    var model: String
    var promptTokens: Int
    var completionTokens: Int
    var cachedTokens: Int
    var requestCount: Int

    var id: String { "\(provider)|\(model)" }
    var totalTokens: Int { promptTokens + completionTokens }
    var displayModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider : trimmed
    }
    var cacheHitRate: Double {
        promptTokens > 0 ? Double(cachedTokens) / Double(promptTokens) : 0
    }
}

/// 持久化多维 Token 用量账本（落盘于 `token_usage.json`，不侵入跨端存档结构）。
struct TokenUsageLedger: Codable, Hashable {
    var daily: [TokenUsageDayBucket] = []
    var byModel: [TokenUsageModelBucket] = []
    var totalPromptTokens: Int = 0
    var totalCompletionTokens: Int = 0
    var totalCachedTokens: Int = 0
    var totalRequests: Int = 0

    var totalTokens: Int { totalPromptTokens + totalCompletionTokens }
    var uncachedPromptTokens: Int { max(0, totalPromptTokens - totalCachedTokens) }
    var cacheHitRate: Double {
        totalPromptTokens > 0 ? Double(totalCachedTokens) / Double(totalPromptTokens) : 0
    }

    /// 返回最近 `days` 天（含空日补零）的有序分桶，供折线/柱状图连续展示。
    func recentDays(_ days: Int, referenceDate: Date = Date()) -> [TokenUsageDayBucket] {
        guard days > 0 else { return [] }
        let cal = Calendar.current
        let lookup = Dictionary(uniqueKeysWithValues: daily.map { ($0.dayKey, $0) })
        let today = cal.startOfDay(for: referenceDate)
        return (0..<days).reversed().compactMap { offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = Self.dayKey(for: date)
            return lookup[key] ?? TokenUsageDayBucket(
                dayKey: key,
                promptTokens: 0,
                completionTokens: 0,
                cachedTokens: 0,
                requestCount: 0
            )
        }
    }

    func lastNDaysTotal(_ days: Int, referenceDate: Date = Date()) -> Int {
        recentDays(days, referenceDate: referenceDate).reduce(0) { $0 + $1.totalTokens }
    }

    var sortedModels: [TokenUsageModelBucket] {
        byModel.sorted { lhs, rhs in
            if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            return lhs.id < rhs.id
        }
    }

    mutating func record(
        provider: String,
        model: String,
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int,
        now: Date = Date()
    ) {
        let safePrompt = max(0, promptTokens)
        let safeCompletion = max(0, completionTokens)
        let safeCached = safePrompt > 0 ? min(safePrompt, max(0, cachedTokens)) : 0
        guard safePrompt + safeCompletion > 0 else { return }

        totalPromptTokens += safePrompt
        totalCompletionTokens += safeCompletion
        totalCachedTokens += safeCached
        totalRequests += 1

        let key = Self.dayKey(for: now)
        if let idx = daily.firstIndex(where: { $0.dayKey == key }) {
            daily[idx].promptTokens += safePrompt
            daily[idx].completionTokens += safeCompletion
            daily[idx].cachedTokens += safeCached
            daily[idx].requestCount += 1
        } else {
            daily.append(
                TokenUsageDayBucket(
                    dayKey: key,
                    promptTokens: safePrompt,
                    completionTokens: safeCompletion,
                    cachedTokens: safeCached,
                    requestCount: 1
                )
            )
            daily.sort { $0.dayKey < $1.dayKey }
            if daily.count > 30 {
                daily.removeFirst(daily.count - 30)
            }
        }

        let cleanProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelKey = "\(cleanProvider)|\(cleanModel)"
        if let idx = byModel.firstIndex(where: { $0.id == modelKey }) {
            byModel[idx].promptTokens += safePrompt
            byModel[idx].completionTokens += safeCompletion
            byModel[idx].cachedTokens += safeCached
            byModel[idx].requestCount += 1
        } else {
            byModel.append(
                TokenUsageModelBucket(
                    provider: cleanProvider,
                    model: cleanModel,
                    promptTokens: safePrompt,
                    completionTokens: safeCompletion,
                    cachedTokens: safeCached,
                    requestCount: 1
                )
            )
        }
    }

    static func dayKey(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    static func shortDayLabel(for dayKey: String) -> String {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3 else { return dayKey }
        return "\(Int(parts[1]) ?? 0)/\(Int(parts[2]) ?? 0)"
    }
}
