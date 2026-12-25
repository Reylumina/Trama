import Foundation

/// 章节标题在正文中的 UTF-16 偏移索引。
public struct Chapter: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// 在正文中的 UTF-16 偏移。
    public var location: Int

    public init(id: String = UUID().uuidString, title: String, location: Int) {
        self.id = id
        self.title = title
        self.location = location
    }
}
