#if DEBUG
import CoreLLMKit
import CoreModelKit
import Foundation

/// Trama 与 Muse 共用的存档设置合并与损坏回退自检辅助。
///
/// 通过泛型与闭包注入宿主类型，保持 `Shared/Core/Store` 不反向依赖宿主层的 `AppSettings` 与 `Archive`。
enum SelfCheckArchiveHelpers {
    struct SettingsMergeExpectation {
        let providerIDs: [String]
        let activeProviderID: String
        let theme: AppTheme
        let lightPaperTheme: LightPaperTheme
        let bodyFontSize: Double
        let streamByDefault: Bool
        let globalPreset: String
    }

    static func verifyMergeSettingsPreservesLocal<Settings>(
        localProviderID: String = "local-ds",
        foreignProviderID: String = "foreign-provider",
        makeSettings: (_ providers: [ProviderSetting], _ activeProviderID: String?, _ theme: AppTheme, _ lightPaperTheme: LightPaperTheme, _ bodyFontSize: Double, _ streamByDefault: Bool, _ globalPreset: String) -> Settings,
        merge: (_ imported: Settings, _ local: Settings) -> Settings,
        extract: (Settings) -> SettingsMergeExpectation,
        assertLocalExtras: ((_ merged: Settings) throws(SelfCheckRunner.Failure) -> Void)? = nil
    ) throws(SelfCheckRunner.Failure) {
        let localProvider = ProviderSetting(id: localProviderID, kind: .deepseek)
        let local = makeSettings([localProvider], localProvider.id, .dark, .ochreGazette, 22, false, "LOCAL_PRESET")
        let imported = makeSettings([], nil, .system, .oatPaper, 18, true, "ARCHIVE_PRESET")

        let merged = merge(imported, local)
        let mergedView = extract(merged)
        try SelfCheckRunner.expectEqual(
            mergedView.providerIDs,
            [localProvider.id],
            "合并后本机 providers 丢失（保护 Keychain 索引）"
        )
        try SelfCheckRunner.expectEqual(mergedView.theme, .dark, "合并后本机 theme 被覆盖")
        try SelfCheckRunner.expectEqual(mergedView.lightPaperTheme, .ochreGazette, "合并后本机 lightPaperTheme 被覆盖")
        try SelfCheckRunner.expectEqual(mergedView.bodyFontSize, 22, "合并后本机 bodyFontSize 被覆盖")
        try SelfCheckRunner.expect(mergedView.streamByDefault, "存档 streamByDefault 应生效")
        try SelfCheckRunner.expectEqual(mergedView.globalPreset, "ARCHIVE_PRESET", "存档显式包含的 globalPreset 应生效")

        let foreignProvider = ProviderSetting(id: foreignProviderID, kind: .openRouter)
        let importedWithForeign = makeSettings([foreignProvider], foreignProvider.id, .system, .oatPaper, 18, true, "ARCHIVE_PRESET")
        let mergedForeign = extract(merge(importedWithForeign, local))
        try SelfCheckRunner.expectEqual(
            mergedForeign.providerIDs,
            [localProvider.id],
            "存档非空 providers 不得覆盖本机供应方"
        )
        try SelfCheckRunner.expectEqual(
            mergedForeign.activeProviderID,
            localProvider.id,
            "合并后 activeProviderID 应保持在本机供应方集合内"
        )

        try assertLocalExtras?(merged)
    }

    struct LoadedSettingsExpectation {
        let providerIDs: [String]
        let providerKinds: [ProviderKind]
        let activeProviderID: String
        let globalPreset: String
    }

    static func verifyLoadSettingsFallsBackOnCorrupt<Settings: Encodable>(
        prefix: String = "settings-selfcheck",
        defaultPreset: String,
        makeActiveEmptyBaseline: (_ providers: [ProviderSetting]) -> Settings,
        loadSettings: (FileStore) -> Settings,
        extract: (Settings) -> LoadedSettingsExpectation
    ) throws {
        try SelfCheckRunner.withTempDirectory(prefix) { root in
            let files = FileStore(root: root)
            let settingsURL = root.appendingPathComponent("settings.json")
            let goodID = "provider-good"
            let badID = "provider-bad"
            let goodProvider = ProviderSetting(id: goodID, kind: .deepseek)
            let badProvider = ProviderSetting(id: badID, kind: .openRouter)

            // 单条类型错误：整份设置解码失败，回落默认设置。
            let partialCorruptJSON = """
            {"providers":[{"id":"\(badID)","kind":"openRouter","temperature":"hot"},{"id":"\(goodID)","kind":"deepseek","temperature":0.2}],"activeProviderID":"\(badID)","globalPreset":"自检预订单条损坏"}
            """
            try files.write(Data(partialCorruptJSON.utf8), to: settingsURL)
            let partial = extract(loadSettings(files))
            try SelfCheckRunner.expectEqual(partial.providerKinds, ProviderKind.allCases, "单条坏供应方应回退出厂默认供应方")
            try SelfCheckRunner.expectEqual(partial.globalPreset, defaultPreset, "畸形设置不应保留存档中的 globalPreset")
            try SelfCheckRunner.expectEqual(partial.activeProviderID, partial.providerIDs.first ?? "", "回退后 activeProviderID 应指向首个默认供应方")

            // 全部损坏：同样回退出厂默认设置。
            let allCorruptJSON = """
            {"providers":[{"id":"\(badID)","kind":"openRouter","temperature":"hot"},{"id":"\(goodID)","kind":"deepseek","temperature":"hot"}],"activeProviderID":"\(badID)","globalPreset":"自检预设全部损坏"}
            """
            try files.write(Data(allCorruptJSON.utf8), to: settingsURL)
            let allBroken = extract(loadSettings(files))
            try SelfCheckRunner.expectEqual(allBroken.providerKinds, ProviderKind.allCases, "全部供应方损坏应回退出厂默认供应方")
            try SelfCheckRunner.expectEqual(allBroken.globalPreset, defaultPreset, "畸形设置不应保留存档中的 globalPreset")
            try SelfCheckRunner.expectEqual(allBroken.activeProviderID, allBroken.providerIDs.first ?? "", "回退后 activeProviderID 应指向首个默认供应方")

            // providers 有效但 activeProviderID 为空串：规范化为首个供应方 ID。
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let baselineData = try encoder.encode(makeActiveEmptyBaseline([badProvider, goodProvider]))
            try files.write(baselineData, to: settingsURL)
            let normalized = extract(loadSettings(files))
            try SelfCheckRunner.expectEqual(normalized.providerIDs, [badID, goodID], "有效供应方列表应完整保留")
            try SelfCheckRunner.expectEqual(normalized.activeProviderID, badID, "空 activeProviderID 应规范化为首个供应方")
        }
    }
}
#endif
