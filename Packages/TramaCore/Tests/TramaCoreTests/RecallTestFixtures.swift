import CoreRecallKit
import Foundation

enum RecallTestFixtures {
    static let manuscript = """
    第一章 雨夜
    暴雨敲打着旧车站的玻璃窗，林澈握紧那枚生锈的铜钥匙。

    站台尽头亮着一盏昏黄的灯，影子在水洼里摇晃。

    他握紧铜钥匙，想起父亲留下的那句话。

    铜钥匙的齿痕硌着掌心，北岸钟楼的门仿佛就在眼前。

    他把铜钥匙放回口袋，沿着湿漉漉的站台慢慢向前走。

    夜风穿过空荡的候车室，带走了最后一点暖意。

    第二章 归途
    清晨的雾散开，林澈沿着铁轨向北岸走去。

    钟楼在雾中露出一角，砖墙上刻着模糊的记号。

    他再次摸了摸口袋里的铜钥匙，知道答案就在前面。
    """

    static func makeManyHitsManuscript() -> String {
        "第一章 信号\n" + (1...20).map { "第\($0)段：信号词出现在这里。" }.joined(separator: "\n\n")
    }

    static func makeBridgeManuscript() -> String {
        let filler = String(repeating: "山谷里的风吹过长街。", count: 28)
        let paragraphs = (1...12).map { number in
            number == 5 || number == 10
                ? "第\(number)段：铜钥匙藏在旧木匣里。" + filler
                : "第\(number)段：" + filler
        }
        return "第一章 桥接\n" + paragraphs.joined(separator: "\n\n")
    }

    static func makeSceneSegmentedManuscript() -> String {
        """
        第一章 分隔
        场景一第一段：铜钥匙落在石阶上。

        场景一第二段：风把灯吹灭。

        …………

        场景二第一段：铜钥匙挂在门后。

        场景二第二段：脚步声停在廊下。

        ***

        场景三第一段：铜钥匙压着旧信。

        场景三第二段：纸页微微发潮。

        ---

        场景四第一段：铜钥匙沉进水底。

        场景四第二段：水面恢复平静。
        """
    }

    static func makeLongDialogueSceneManuscript() -> String {
        var paragraphs: [String] = ["序场：雨落在窗外。"]
        for number in 1...25 {
            let key = number == 1 || number == 25 ? "铜钥匙" : "雨声"
            paragraphs.append("对话第\(number)段：\(key)在长桌旁。" + String(repeating: "风从门缝穿过。", count: 2))
        }
        paragraphs.append("…………")
        paragraphs.append("下一场第1段：灯影落在墙壁。")
        paragraphs.append("下一场第2段：脚步声渐渐远去。")
        return "第一章 长对话\n" + paragraphs.joined(separator: "\n\n")
    }

    static func makeClusterRankingManuscript() -> String {
        """
        第一章 聚类
        聚类场景甲：铜钥匙风穿过长廊。

        聚类场景乙：旧木匣风穿过长廊。

        聚类场景丙：铜钥匙风穿过长廊。

        …………

        孤立场景甲：旧铜灯风穿过长廊。

        孤立场景乙：铜钥匙风穿过长廊。

        孤立场景丙：旧木窗风穿过长廊。
        """
    }

    static func makeLongParagraphManuscript() -> String {
        let paragraphs = (1...24).map { number in
            "第\(number)段开头" + String(repeating: "山川湖海风起云涌", count: 50) + "第\(number)段结尾"
        }
        return "第一章 长章\n" + paragraphs.joined(separator: "\n\n")
    }
}
