#if DEBUG
import CoreContextKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    static func narrativeStoreCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证分文件 AES-256-GCM 加密写盘、单实体孤立更新及密文篡改拦截。
            .concurrent("narrative.encryptedStoreRoundTrip") {
                try SelfCheckRunner.withTempDirectory("narrative") { root in
                    let files = FileStore(root: root)
                    let projectID = "book-enc"
                    let t0 = Date(timeIntervalSince1970: 1_795_300_000)

                    let e1 = EntityPage(id: "实体/测试:A", kind: .character, name: "林昭", summary: "初版摘要")
                    let e2 = EntityPage(id: "loc_tower", kind: .location, name: "洛阳古塔", summary: "九层废塔")
                    let delta = PlotNodeDelta(
                        entityPageUpserts: [e1, e2],
                        factEvents: [
                            WorldFactEvent(
                                id: "f1",
                                entityID: "实体/测试:A",
                                attribute: FactAttribute.Key.location,
                                value: "洛阳古塔",
                                nodeID: "root",
                                createdAt: t0
                            )
                        ]
                    )
                    let graph = StoryGraph.makeInitial(rootID: "root", initialDelta: delta, now: t0)
                    let anchorIndex = AnchorIndex(
                        version: 1,
                        anchors: [
                            MechanicalAnchor(
                                id: "anc_past",
                                kind: .location,
                                surfaceText: "雾港旧书店",
                                span: TextSpanAnchor.make(utf16Start: 10, utf16Length: 5, quote: "雾港旧书店")
                            ),
                            MechanicalAnchor(
                                id: "anc_future",
                                kind: .location,
                                surfaceText: "未来皇城",
                                span: TextSpanAnchor.make(utf16Start: 120, utf16Length: 4, quote: "未来皇城")
                            ),
                        ],
                        indexedUTF16Length: 140
                    )
                    var workspace = NarrativeState(
                        storyGraph: graph,
                        anchorIndex: anchorIndex,
                        reFoldBoundary: ReFoldBoundary(
                            boundaryTurnIndex: 3,
                            stride: 3,
                            foldedStepNotes: [0: "开篇设定完成"]
                        ),
                        preservedStyle: StyleDistillation(styleTemplate: "短句冷峻")
                    )
                    try workspace.synchronizeMaterializedHead()

                    try files.narrative.saveWorkspace(workspace, projectID: projectID)

                    let storeDir = files.narrative.narrativeDirectory(projectID)
                    let entityFiles = [
                        files.narrative.entityFileURL(entityID: e1.id, projectID: projectID),
                        files.narrative.entityFileURL(entityID: e2.id, projectID: projectID),
                    ]
                    let allEncryptedURLs = [
                        storeDir.appendingPathComponent("manifest.json"),
                        storeDir.appendingPathComponent("story_graph.json"),
                        storeDir.appendingPathComponent("pyramid.json"),
                    ] + entityFiles

                    for url in allEncryptedURLs {
                        let raw = try Data(contentsOf: url)
                        try SelfCheckRunner.expect(
                            PayloadCipher.isEncrypted(raw),
                            "叙事状态文件必须经过 AES-256-GCM 加密：\(url.lastPathComponent)"
                        )
                    }

                    // 单实体孤立写盘后，确认兄弟实体密文未被重写。
                    let towerRawBefore = try Data(contentsOf: entityFiles[1])
                    var updatedE1 = e1
                    updatedE1.summary = "修订后摘要"
                    try files.narrative.saveEntityPage(updatedE1, projectID: projectID)
                    let towerRawAfter = try Data(contentsOf: entityFiles[1])
                    try SelfCheckRunner.expectEqual(towerRawBefore, towerRawAfter, "单实体独立更新不得重写兄弟实体文件")
                    try SelfCheckRunner.expectEqual(
                        files.narrative.loadEntityPage(id: e1.id, projectID: projectID)?.summary,
                        "修订后摘要",
                        "孤立读取单实体页应返回最新修订"
                    )

                    try files.narrative.saveEntityPage(e1, projectID: projectID)
                    guard case .loaded(let loaded) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                        throw SelfCheckRunner.Failure(message: "叙事状态落盘后未能加载")
                    }
                    try SelfCheckRunner.expectEqual(loaded.entityPages.count, 2, "实体页往返数量应为 2")
                    try SelfCheckRunner.expectEqual(loaded.reFoldBoundary.foldedStepNotes[0], "开篇设定完成", "折叠边界信息丢失")
                    try SelfCheckRunner.expectEqual(
                        loaded.anchorIndex.anchors(beforeUTF16: 50).map(\.id),
                        ["anc_past"],
                        "机械索引查询必须遵循因果偏移截断"
                    )
                    let loadedState = try loaded.materializedState()
                    try SelfCheckRunner.expectEqual(
                        loadedState.facts(for: e1.id).first?.value,
                        "洛阳古塔",
                        "落盘读回后重放剧情图应保持一致"
                    )

                    // 破坏密文字节时必须明确报损坏，不可静默回退空白工作区。
                    var tampered = try Data(contentsOf: entityFiles[0])
                    tampered[tampered.count - 1] ^= 0xFF
                    try tampered.write(to: entityFiles[0])
                    guard case .corrupted = files.narrative.loadWorkspaceState(projectID: projectID) else {
                        throw SelfCheckRunner.Failure(message: "密文损坏时必须返回 .corrupted")
                    }

                    return "分文件加密 + 孤立实体读写 + 损坏拦截 ok"
                }
            },

            // 验证 JSON 全量存档导入可完整恢复叙事状态与独立实体页。
            .concurrent("narrative.archiveImportAndRestore") {
                try SelfCheckRunner.withTempDirectory("trama-import") { root in
                    let files = FileStore(root: root)
                    let fullData = try ArchiveFixture.tramaFullBackup()
                    let opened = try Archive.openAny(fullData)
                    let imported = try Archive.restore(opened.projects, into: files)
                    try SelfCheckRunner.expectEqual(imported.count, 2, "全量备份样本应导入 2 本书")
                    guard case .loaded(let firstWS) = files.narrative.loadWorkspaceState(projectID: ArchiveFixture.firstProjectID) else {
                        throw SelfCheckRunner.Failure(message: "导入后应能加载首本书的叙事状态")
                    }
                    let state = try firstWS.materializedState()
                    try SelfCheckRunner.expectEqual(state.entityPages.count, 3, "恢复后的叙事状态应保留全部独立档案页")
                    try SelfCheckRunner.expect(state.bookIndexLines(maxLines: 200).count <= 200, "目录索引行数不得越界")
                    return "JSON 存档叙事恢复 ok"
                }
            },
        ]
    }
}
#endif
