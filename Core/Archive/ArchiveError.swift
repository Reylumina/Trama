import Foundation

/// 存档层错误定义，供导入失败时在界面展示具体原因。
enum ArchiveError: LocalizedError {
    case emptyOrDamaged
    case fileTooLarge(isFull: Bool)
    case notAnArchive(isFull: Bool)
    case unsupportedFormat
    case unsupportedCompression
    case corrupted(isFull: Bool)
    /// 解码失败，附带具体原因（缺失键名或字段类型异常）。
    case corruptedDetail(isFull: Bool, detail: String)
    case payloadVersionUnsupported
    case projectVersionUnsupported
    case duplicateProjects(isFull: Bool)
    /// 项目 id 用作存储目录名，须拦截路径遍历字符。
    case invalidProjectID(String)
    case emptyProjectArchive
    case createFailed
    case writeFailed(String)
    /// 读不到用户选中的文件（权限、iCloud 未下载、文件提供方错误）。
    case importUnreadable(String)

    var errorDescription: String? {
        switch self {
        case .emptyOrDamaged:
            return "文件为空、损坏或超过 \(Archive.maxBytesText)"
        case .fileTooLarge(let isFull):
            return isFull
                ? "全量备份文件超过 \(Archive.maxBytesText)"
                : "书项目存档文件超过 \(Archive.maxBytesText)"
        case .notAnArchive(let isFull):
            return isFull ? "不是有效的全量备份文件" : "不是有效的备份文件"
        case .unsupportedFormat:
            return "不支持的备份文件格式"
        case .unsupportedCompression:
            return "备份压缩格式无效"
        case .corrupted(let isFull):
            return isFull ? "备份内容损坏" : "备份内容损坏或无法解析"
        case .corruptedDetail(_, let detail):
            return "备份内容无法解析：\(detail)"
        case .payloadVersionUnsupported:
            return "全量备份版本不受支持"
        case .projectVersionUnsupported:
            return "项目数据版本不受支持"
        case .duplicateProjects(let isFull):
            return isFull ? "全量备份含重复项目" : "书项目存档含重复项目"
        case .invalidProjectID(let id):
            return "备份中的项目 ID 无效：\(id)"
        case .emptyProjectArchive:
            return "书项目存档为空"
        case .createFailed:
            return "无法创建备份存档"
        case .writeFailed(let detail):
            return "存档写入失败：\(detail)"
        case .importUnreadable(let detail):
            return detail
        }
    }
}
