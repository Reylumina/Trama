import Foundation

/// 单日 Token 用量分桶，按本地日期 `YYYY-MM-DD` 聚合。
public struct TokenUsageDayBucket: Codable, Hashable, Identifiable, Sendable {
    public var dayKey: String
    public var promptTokens: Int
    public var completionTokens: Int
    public var cachedTokens: Int
    public var requestCount: Int

    public init(
        dayKey: String,
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int,
        requestCount: Int
    ) {
        self.dayKey = dayKey
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.requestCount = requestCount
    }

    public var id: String { dayKey }
    public var totalTokens: Int { promptTokens + completionTokens }
    public var uncachedPromptTokens: Int { max(0, promptTokens - cachedTokens) }
}

/// 按服务商与模型聚合的 Token 用量分桶。
public struct TokenUsageModelBucket: Codable, Hashable, Identifiable, Sendable {
    public var provider: String
    public var model: String
    public var promptTokens: Int
    public var completionTokens: Int
    public var cachedTokens: Int
    public var requestCount: Int

    public init(
        provider: String,
        model: String,
        promptTokens: Int,
        completionTokens: Int,
        cachedTokens: Int,
        requestCount: Int
    ) {
        self.provider = provider
        self.model = model
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.requestCount = requestCount
    }

    public var id: String { "\(provider)|\(model)" }
    public var totalTokens: Int { promptTokens + completionTokens }
    public var displayModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider : trimmed
    }
    public var cacheHitRate: Double {
        promptTokens > 0 ? Double(cachedTokens) / Double(promptTokens) : 0
    }
}

/// 持久化多维 Token 用量账本。
public struct TokenUsageLedger: Codable, Hashable, Sendable {
    public var daily: [TokenUsageDayBucket]
    public var byModel: [TokenUsageModelBucket]
    public var totalPromptTokens: Int
    public var totalCompletionTokens: Int
    public var totalCachedTokens: Int
    public var totalRequests: Int

    public init(
        daily: [TokenUsageDayBucket] = [],
        byModel: [TokenUsageModelBucket] = [],
        totalPromptTokens: Int = 0,
        totalCompletionTokens: Int = 0,
        totalCachedTokens: Int = 0,
        totalRequests: Int = 0
    ) {
        self.daily = daily
        self.byModel = byModel
        self.totalPromptTokens = totalPromptTokens
        self.totalCompletionTokens = totalCompletionTokens
        self.totalCachedTokens = totalCachedTokens
        self.totalRequests = totalRequests
    }

    public var totalTokens: Int { totalPromptTokens + totalCompletionTokens }
    public var uncachedPromptTokens: Int { max(0, totalPromptTokens - totalCachedTokens) }
    public var cacheHitRate: Double {
        totalPromptTokens > 0 ? Double(totalCachedTokens) / Double(totalPromptTokens) : 0
    }

    public func recentDays(_ days: Int, referenceDate: Date = Date()) -> [TokenUsageDayBucket] {
        guard days > 0 else { return [] }
        let cal = Calendar.current
        let lookup = Dictionary(
            daily.map { ($0.dayKey, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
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

    public func lastNDaysTotal(_ days: Int, referenceDate: Date = Date()) -> Int {
        recentDays(days, referenceDate: referenceDate).reduce(0) { $0 + $1.totalTokens }
    }

    public var sortedModels: [TokenUsageModelBucket] {
        byModel.sorted { lhs, rhs in
            if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
            return lhs.id < rhs.id
        }
    }

    public mutating func record(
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

    public static func dayKey(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public static func shortDayLabel(for dayKey: String) -> String {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3 else { return dayKey }
        return "\(Int(parts[1]) ?? 0)/\(Int(parts[2]) ?? 0)"
    }
}
