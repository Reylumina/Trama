import Foundation

/// 正文分页共享常量，供持久化层与领域锚点定位共用同一事实源。
public enum ManuscriptPaging {
    /// 单页 UTF-16 长度。56 万字约 18 页，编辑器/阅读器只需解密用到的页。
    public static let bodyPageSize = 32_000
}
