import CoreModelKit
import Foundation
import Testing

@Suite("CoreModelKit", .tags(.model))
struct CoreModelKitTests {

    private struct SampleConfig: Codable, Equatable {
        @DefaultTrue var enabled: Bool
        @DefaultEmptyString var label: String
        @LossyArray var tags: [String]
        @DelimitedStringList var aliases: [String]
    }

    @Test("Codable 属性包装器提供默认值并容忍损毁数组项")
    func codableWrappersDefaultsAndLossyDecoding() throws {
        let json = Data(#"{"tags":["a", 123, "b"], "aliases":"阿渊、林师兄，阿渊"}"#.utf8)
        let decoded = try JSONDecoder().decode(SampleConfig.self, from: json)
        #expect(decoded.enabled)
        #expect(decoded.label.isEmpty)
        #expect(decoded.tags == ["a", "b"])
        #expect(decoded.aliases == ["阿渊", "林师兄"])
    }

    @Test("JSONValue 严格区分布尔值与整数")
    func jsonValueDistinguishesBoolFromInt() {
        let parsed = JSONValue.parse(#"{"flag":true,"count":42,"ratio":1.5,"name":"muse"}"#)
        #expect(parsed?["flag"]?.boolValue == true)
        #expect(parsed?["flag"]?.intValue == nil)
        #expect(parsed?["count"]?.intValue == 42)
        #expect(parsed?["count"]?.boolValue == nil)
        #expect(parsed?["ratio"]?.doubleValue == 1.5)
        #expect(parsed?["name"]?.stringValue == "muse")
    }

    @Test("TokenUsageLedger 汇总用量并钳制 cachedTokens 上限")
    func tokenUsageLedgerAggregatesAndClampsCachedTokens() {
        var ledger = TokenUsageLedger()
        ledger.record(
            provider: "deepseek",
            model: "deepseek-flash",
            promptTokens: 1_000,
            completionTokens: 200,
            cachedTokens: 1_500
        )
        #expect(ledger.totalPromptTokens == 1_000)
        #expect(ledger.totalCompletionTokens == 200)
        #expect(ledger.totalCachedTokens == 1_000)
        #expect(ledger.totalRequests == 1)
    }

    @Test("ContentHash 匹配标准 SHA-256 向量")
    func contentHashMatchesSHA256Vector() {
        #expect(
            ContentHash.of("abc")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    @Test("LockedState 在并发任务下保持原子递增")
    func lockedStatePreservesAtomicIncrementsAcrossConcurrentTasks() async {
        let counter = LockedState(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<250 {
                        counter.withLock { $0 += 1 }
                    }
                }
            }
        }
        #expect(counter.withLock { $0 } == 2_000)
    }

    @Test("TokenUsageLedger 对重复 dayKey 取后值合并")
    func tokenUsageLedgerHandlesDuplicateDayKey() throws {
        let ledger = TokenUsageLedger(
            daily: [
                TokenUsageDayBucket(dayKey: "2026-12-27", promptTokens: 10, completionTokens: 5, cachedTokens: 0, requestCount: 1),
                TokenUsageDayBucket(dayKey: "2026-12-27", promptTokens: 20, completionTokens: 10, cachedTokens: 2, requestCount: 2),
            ]
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let ref = try #require(formatter.date(from: "2026-12-27"))
        let days = ledger.recentDays(1, referenceDate: ref)
        #expect(days.count == 1)
        #expect(days[0].promptTokens == 20)
    }
}
