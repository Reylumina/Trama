@testable import CoreLLMKit
import CoreModelKit
import Foundation

enum TestHelpers {
    static func makeIsolatedThinkingCache(
        prefix: String = "model-thinking-cache"
    ) throws -> (cache: ModelThinkingCache, directory: URL, fileURL: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("trama_model_thinking_specs.json")
        return (ModelThinkingCache(fileURL: fileURL), directory, fileURL)
    }

    static func decodeJSONObject(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }
}
