import CoreNarrativeKit
#if DEBUG
import CoreModelKit
import Foundation

/// JSON 存档编解码的最小冒烟自检。
enum ArchiveSelfTest {
    static func run() -> String {
        do {
            try runAll()
            return "JSON 存档编解码自检通过"
        } catch {
            return "自检失败：\(error.localizedDescription)"
        }
    }

    static func runAll() throws {
        let project = Project(id: "self-test-book", title: "测试书稿")
        let payload = ProjectPayload(
            manuscript: "第一章 起点\n\n夜色沉沉。",
            messages: [ChatMessage(role: .user, content: "继续写")]
        )
        let narrative = NarrativeState(storyGraph: StoryGraph.makeInitial())
        let backup = Archive.ProjectBackup(
            project: project,
            payload: payload,
            universeEntries: [],
            narrative: narrative
        )

        let data = try Archive.makeProjectArchive([backup])
        let opened = try Archive.openAny(data)
        guard case .projects(let decoded) = opened,
              decoded.projects.count == 1,
              decoded.projects[0].project.id == project.id,
              decoded.projects[0].payload.manuscript == payload.manuscript,
              decoded.projects[0].narrative != nil
        else {
            throw ArchiveError.corrupted(isFull: false)
        }
    }
}
#endif
