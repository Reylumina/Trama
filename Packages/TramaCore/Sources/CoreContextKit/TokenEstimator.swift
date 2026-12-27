import CoreModelKit
import Foundation

/// Token 估算与上下文预算推导。
public enum TokenEstimator {

    public static func weight(of scalar: Unicode.Scalar) -> Double {
        let value = scalar.value
        if isHan(value) || isKana(value) || isHangul(value) {
            return 1.0
        }
        if isWhitespaceOrNewline(value) {
            return 0.2
        }
        if value >= 128 || !isASCIISafe(value) {
            return 0.6
        }
        return 0.28
    }

    private static func isASCIISafe(_ v: UInt32) -> Bool {
        (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }

    private static func isWhitespaceOrNewline(_ v: UInt32) -> Bool {
        v == 0x20
            || (v >= 0x09 && v <= 0x0D)
            || v == 0x0085 || v == 0x00A0 || v == 0x1680
            || (v >= 0x2000 && v <= 0x200A)
            || v == 0x2028 || v == 0x2029 || v == 0x202F || v == 0x205F || v == 0x3000
    }

    private static func isHan(_ v: UInt32) -> Bool {
        (0x3400...0x4DBF).contains(v)
            || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2FA1F).contains(v)
    }

    private static func isKana(_ v: UInt32) -> Bool {
        (0x3040...0x309F).contains(v)
            || (0x30A0...0x30FF).contains(v)
            || (0x31F0...0x31FF).contains(v)
    }

    private static func isHangul(_ v: UInt32) -> Bool {
        (0x1100...0x11FF).contains(v)
            || (0x3130...0x318F).contains(v)
            || (0xA960...0xA97F).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }

    /// `tokens(text) = ceil(sum(weights) * 1.2) + 6`
    public static func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 6 }
        var sum = 0.0
        for scalar in text.unicodeScalars {
            sum += weight(of: scalar)
        }
        return Int((sum * 1.2).rounded(.up)) + 6
    }

    /// 一组消息的估算 = 每条消息正文、推理链与工具调用 token 之和。
    public static func estimate<C: Collection>(messages: C) -> Int where C.Element == LLMMessage {
        messages.reduce(0) { total, msg in
            var count = estimate(msg.content)
            if let reasoning = msg.reasoningContent, !reasoning.isEmpty {
                count += estimate(reasoning)
            }
            if let calls = msg.toolCalls, !calls.isEmpty {
                for call in calls {
                    count += estimate(call.functionName + "\n" + call.arguments)
                }
            }
            return total + count
        }
    }

    /// 从正文末尾向前截断至指定 token 预算。单遍 O(N) 反向累加码点权重，避免反复切片。
    public static func trimTail(_ text: String, toTokens budget: Int) -> String {
        guard budget > 0 else { return "" }
        guard !text.isEmpty else { return "" }
        guard estimate(text) > budget else { return text }

        let maxWeight = Double(max(0, budget - 6)) / 1.2
        guard maxWeight > 0 else { return "" }

        let scalars = text.unicodeScalars
        var idx = scalars.endIndex
        var acc = 0.0
        while idx > scalars.startIndex {
            let prev = scalars.index(before: idx)
            let w = weight(of: scalars[prev])
            if acc + w > maxWeight {
                break
            }
            acc += w
            idx = prev
        }
        let safeStart: String.Index
        if idx < text.endIndex {
            let composed = text.rangeOfComposedCharacterSequence(at: idx)
            safeStart = composed.lowerBound < idx ? composed.upperBound : composed.lowerBound
        } else {
            safeStart = idx
        }
        return String(text[safeStart...])
    }
}

/// 一次请求的上下文预算推导。
public struct PromptBudget: Equatable, Sendable {
    public let inputBudget: Int
    public let outputBudget: Int
    public let effectiveInputBudget: Int
    public let contextWindow: Int?

    public init(
        inputBudget: Int,
        outputBudget: Int,
        effectiveInputBudget: Int,
        contextWindow: Int?
    ) {
        self.inputBudget = inputBudget
        self.outputBudget = outputBudget
        self.effectiveInputBudget = effectiveInputBudget
        self.contextWindow = contextWindow
    }

    /// 预算不足时抛出的错误。
    public struct BudgetError: LocalizedError, Equatable, Sendable {
        public init() {}

        public var errorDescription: String? {
            "模型上下文窗不足以同时预留输出和安全空间；没有发送请求。"
        }
    }

    public static func make(
        inputBudgetTokens: Int,
        reservedOutputTokens: Int,
        contextWindow: Int? = nil
    ) throws -> PromptBudget {
        let rawWindow = contextWindow ?? 128_000
        let window = rawWindow > 0 ? min(max(rawWindow, 1024), 1_000_000) : 0
        var outputBudget = min(max(reservedOutputTokens, 1024), 100_000)
        let inputBudget: Int
        if inputBudgetTokens <= 0 {
            inputBudget = window > 0
                ? max(1024, window - outputBudget - 1024)
                : 32_768
        } else {
            inputBudget = min(max(inputBudgetTokens, 1024), 1_000_000)
        }

        var effective = inputBudget
        if window > 0 {
            let avail = window - (outputBudget + 1024)
            if avail < 1024 {
                throw BudgetError()
            }
            effective = min(inputBudget, avail)
            outputBudget = min(outputBudget, max(0, window))
        }

        return PromptBudget(
            inputBudget: inputBudget,
            outputBudget: outputBudget,
            effectiveInputBudget: effective,
            contextWindow: window > 0 ? window : nil
        )
    }
}
