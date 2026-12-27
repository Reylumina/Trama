import CoreLLMKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 项目负载的持久化契约：只暴露存储层直接读写的字段。
protocol StorableProjectPayload: Codable, Sendable {
    init()
    var manuscript: String { get set }
    var chapters: [Chapter] { get set }
    var messages: [ChatMessage] { get set }
    var composerDraft: String { get set }
    var generatingMessageID: String? { get set }
    var interruptedMessageIDs: [String]? { get set }
}

/// 应用设置的持久化契约：只暴露存储层直接读写的字段。
protocol StorableAppSettings: Codable {
    init()
    var providers: [ProviderSetting] { get set }
}
