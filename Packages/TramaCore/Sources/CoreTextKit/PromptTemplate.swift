import Foundation

/// 单遍 `{{key}}` 模板渲染器：仅扫描原始模板占位符，避免已替换内容中的 `{{...}}` 被二次展开。
public enum PromptTemplate {
    public static func render(_ template: String, _ values: [String: String]) -> String {
        guard !values.isEmpty, template.contains("{{") else { return template }
        var output = ""
        output.reserveCapacity(template.count)
        var cursor = template.startIndex

        while cursor < template.endIndex {
            guard let openRange = template.range(of: "{{", range: cursor..<template.endIndex) else {
                output.append(contentsOf: template[cursor...])
                break
            }
            output.append(contentsOf: template[cursor..<openRange.lowerBound])
            guard let closeRange = template.range(of: "}}", range: openRange.upperBound..<template.endIndex) else {
                output.append(contentsOf: template[openRange.lowerBound...])
                break
            }
            let key = String(template[openRange.upperBound..<closeRange.lowerBound])
            if let replacement = values[key] {
                output.append(replacement)
            } else {
                output.append(contentsOf: template[openRange.lowerBound..<closeRange.upperBound])
            }
            cursor = closeRange.upperBound
        }
        return output
    }
}
