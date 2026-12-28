#if DEBUG
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runWorldAndWriterChecks() {
        // 草稿未改时采纳外部新值，已改时保留草稿
        SelfCheckRunner.check("world.ruleDraftSync") {
            try SelfCheckRunner.expect(
                StyleTemplateDraftSync.decision(draft: "旧", baseline: "旧") == .adoptExternal,
                "没动过草稿时应收下外部新值"
            )
            try SelfCheckRunner.expect(
                StyleTemplateDraftSync.decision(draft: "旧", baseline: "改过") == .keepDraft,
                "用户改过草稿时不应被外部新值覆盖"
            )
            return "规则草稿同步判定 ok"
        }

        // 正文尾部窗口保存：保留窗口前各页，替换窗口页后可拼回全文。
        SelfCheckRunner.check("store.windowSave") {
            let files = FileStore()
            let projectID = "selfcheck-window-\(UUID().uuidString)"
            let prefix = String(repeating: "甲", count: 32_000)
            let oldTail = String(repeating: "旧", count: 8_000)
            let newTail = String(repeating: "乙", count: 100)
            try files.saveBody(prefix + oldTail, chapters: [], projectID: projectID)
            try files.saveBodyWindow(
                newTail,
                startPage: 1,
                windowStart: 32_000,
                prefixCharacterCount: 32_000,
                chapters: [],
                projectID: projectID
            )
            guard case .loaded(let loaded) = files.loadBodyResult(projectID) else {
                throw SelfCheckRunner.Failure(message: "窗口保存后正文无法读取")
            }
            try SelfCheckRunner.expect(
                loaded.text == prefix + newTail,
                "窗口保存后拼回的正文不对"
            )
            try SelfCheckRunner.expect(
                files.loadBodyMeta(projectID)?.pageCount == 2,
                "窗口保存后的页数不对"
            )
            try? FileManager.default.removeItem(
                at: files.projectDirectory(projectID)
            )
            return "窗口页替换 / 全文拼回 ok"
        }

        SelfCheckRunner.check("stream.window") {
            var window = StreamingTextWindow(maxCharacters: 8, trimStep: 4)
            let first = window.rendered(String(repeating: "a", count: 10))
            try SelfCheckRunner.expect(first.reset, "首次超窗应重置")
            try SelfCheckRunner.expect(first.text.hasPrefix("…\n"), "超窗应带省略标记")
            let second = window.rendered(String(repeating: "a", count: 11))
            try SelfCheckRunner.expect(!second.reset, "窗口未满前应纯追加")
            try SelfCheckRunner.expect(second.text.hasPrefix(first.text), "追加结果应保留旧前缀")
            let trimmed = window.rendered(String(repeating: "b", count: 40))
            try SelfCheckRunner.expect(trimmed.reset, "超过 max+trimStep 应重置")
            try SelfCheckRunner.expect(
                trimmed.text == "…\n" + String(repeating: "b", count: 8),
                "重置后只保留窗口大小"
            )
            let shrunk = window.rendered(String(repeating: "c", count: 10))
            try SelfCheckRunner.expect(shrunk.reset, "文本缩短后应重置窗口")
            try SelfCheckRunner.expect(
                shrunk.text == "…\n" + String(repeating: "c", count: 8),
                "缩短后仍保留末尾窗口"
            )
            return "\(second.text.count) 字追加 / \(trimmed.text.count) 字重置 ok"
        }

        SelfCheckRunner.check("reader.pageSource") {
            let pages = ["0123456789", "abcdefghij", "KLMNOPQRST"]
            let source = ReaderPageSource(
                pageCount: pages.count,
                pageSize: 10,
                loader: { pages[$0] }
            )
            try SelfCheckRunner.expect(
                source.text(in: NSRange(location: 8, length: 6)) == "89abcd",
                "跨页切片不对"
            )
            try SelfCheckRunner.expect(source.fullText == pages.joined(), "整本读取不对")

            let blocks = BodyBlockIndex.blocks(from: "第一段\n\n第二段")
            try SelfCheckRunner.expect(blocks.count == 2, "块数不对：应 2，实际 \(blocks.count)")
            return "跨页切片 / 块索引 ok"
        }

        // 提示词回看：大型快照按 token 总量控制，小型快照仍保留 30 条上限
        SelfCheckRunner.check("writer.snapshotBudget") {
            try SelfCheckRunner.withTempDirectory("snapshot") { root in
                let files = FileStore(root: root)
                let project = Project(id: "snapshot-book", title: "快照测试")
                let session = ProjectSession(
                    project: project,
                    payload: ProjectPayload(),
                    store: files
                )
                let big = String(repeating: "字", count: 120_000)
                for _ in 0..<4 {
                    session.conversation.recordRequestSnapshot(
                        model: "deepseek-flash",
                        messages: [.user(big)],
                        sourceIds: [],
                        omittedHistoryMessages: 0,
                        maxTokens: 4_096,
                        inputBudgetTokens: 32_768,
                        contextWindow: 64_000
                    )
                }
                try SelfCheckRunner.expect(
                    session.conversation.requestSnapshots.count <= 2,
                    "大快照没有按 token 上限裁剪：\(session.conversation.requestSnapshots.count)"
                )
                for index in 0..<40 {
                    session.conversation.recordRequestSnapshot(
                        model: "deepseek-flash",
                        messages: [.user("短消息 \(index)")],
                        sourceIds: [],
                        omittedHistoryMessages: 0,
                        maxTokens: 4_096,
                        inputBudgetTokens: 32_768,
                        contextWindow: 64_000
                    )
                }
                try SelfCheckRunner.expect(
                    session.conversation.requestSnapshots.count <= 30,
                    "小快照没有按条数封顶：\(session.conversation.requestSnapshots.count)"
                )
                return "\(session.conversation.requestSnapshots.count) 条快照 ok"
            }
        }

        // saveNowAndWait 返回后磁盘必须已是最新内容
        SelfCheckRunner.checkAsync("archive.saveNowAndWait") {
            try await SelfCheckRunner.withTempDirectory("wait") { root in
                let files = FileStore(root: root)
                let project = Project(id: "wait-book", title: "等待写盘")
                try files.saveProject(project)
                try files.savePayload(ProjectPayload(), projectID: project.id)
                let session = ProjectSession(
                    project: project,
                    payload: ProjectPayload(),
                    store: files
                )
                session.updateManuscript("落盘标记：等写盘结束")
                await session.saveNowAndWait()
                let reloaded = try FileStore(root: root).loadVerifiedFullPayload(project.id)
                try SelfCheckRunner.expect(
                    reloaded.manuscript == "落盘标记：等写盘结束",
                    "saveNowAndWait 返回后磁盘还是旧内容：\(reloaded.manuscript)"
                )
                return "saveNowAndWait 后读盘一致"
            }
        }

    }
}
#endif
