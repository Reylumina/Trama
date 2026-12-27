// 书封缩略图：后台解码 240×320 缩略图并缓存（容量 32）；无封面时绘制书脊占位。

import CoreModelKit
import SwiftUI
import UIKit

private struct CoverPayloadKey: Equatable {
    let count: Int
    let prefix: String
    let suffix: String

    init(_ payload: String?) {
        guard let payload else {
            count = 0
            prefix = ""
            suffix = ""
            return
        }
        count = payload.count
        prefix = String(payload.prefix(32))
        suffix = String(payload.suffix(32))
    }
}

struct LibraryCoverImage: View {
    /// `Project.coverImagePayload`，base64 编码的 PNG，可能为空。
    let payload: String?
    let title: String
    /// 基于书项目 ID 计算占位色，避免同名项目颜色重复。
    var seed: String = ""

    @State private var image: UIImage?

    /// 书封高度；宽度按 3:4 比例推导，支持 Dynamic Type 缩放。
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 70

    private var width: CGFloat {
        height * 3 / 4
    }

    /// 封面形状：iOS 26+ 与所在行容器保持同心圆角，iOS 18 回退至 8pt 圆角。
    private var shape: AnyShape {
        Theme.containerShape(minimum: Theme.Radius.small)
    }

    private var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Project.untitledTitle : trimmed
    }

    var body: some View {
        ZStack {
            shape.fill(placeholderColor)

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholderMark
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .task(id: CoverPayloadKey(payload)) { await loadThumbnail() }
        // 书名就在同一行，封面属于重复信息，VoiceOver 只读行内容。
        .accessibilityHidden(true)
    }

    /// 无封面时的书脊占位图标：按书 ID 固定映射一个预设符号。
    private var placeholderMark: some View {
        Image(systemName: symbol)
            // 图标宽度占比 46%，保证缩略图下书脊布局比例协调。
            .font(.system(size: width * 0.46, weight: .medium))
            // 占位底色在深浅色模式下均做暗化处理，图标固定为白色。
            .foregroundStyle(Color.white)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        ShelfCoverSymbols.symbol(for: seed.isEmpty ? displayTitle : seed)
    }

    private var placeholderColor: Color {
        Theme.Identity.color(for: seed.isEmpty ? displayTitle : seed)
    }

    @MainActor
    private func loadThumbnail() async {
        guard let payload, !payload.isEmpty else {
            image = nil
            return
        }

        image = nil
        let decoded = await LibraryCoverImage.decodeThumbnail(payload: payload)

        guard !Task.isCancelled else { return }
        image = decoded
    }

    /// 在后台完成空白修剪、内容哈希与 Base64 解码为 240×320 缩略图；失败返回 nil 并降级显示书脊占位。
    private nonisolated static func decodeThumbnail(payload: String) async -> UIImage? {
        let raw = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let key = ContentHash.of(raw)
        if let cached = await CoverThumbnailCache.shared.image(for: key) {
            return cached
        }

        // 兼容带前缀的格式（如 data:image/png;base64,...）。
        var base64 = raw
        if let marker = raw.range(of: "base64,") {
            base64 = String(raw[marker.upperBound...])
        }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let full = UIImage(data: data)
        else {
            return nil
        }

        let target = CGSize(width: 240, height: 320)
        let thumbnail = full.preparingThumbnail(of: target) ?? full
        await CoverThumbnailCache.shared.store(thumbnail, for: key)
        return thumbnail
    }
}

// MARK: - 缩略图缓存

/// 固定容量的封面缩略图缓存，由 actor 保证并发隔离。
private actor CoverThumbnailCache {
    static let shared = CoverThumbnailCache()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 32
        return cache
    }()

    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

// MARK: - 占位书脊符号

/// 占位封面符号集合：采用风格统一的书本与文稿类单色符号。
///
/// 根据书项目 ID 确定性获取，确保同一书项目图标固定。
/// 纸色定义于 Theme.Identity，与一级分类图标共用色盘。
private enum ShelfCoverSymbols {
    /// 仅使用纯书本轮廓符号，排除非书籍类图形以保持语义一致。
    ///
    private static let symbols: [String] = [
        "book",
        "book.closed",
        "book.pages",
        "books.vertical",
    ]

    static func symbol(for seed: String) -> String {
        // 采用加盐哈希：避免颜色与符号共用同一哈希导致相近 ID（如分支项目）同时出现颜色与图标冲突。
        symbols[Int(Theme.Identity.stableHash(seed + "#icon") % UInt64(symbols.count))]
    }
}
