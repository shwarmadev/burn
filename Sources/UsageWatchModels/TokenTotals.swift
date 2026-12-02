import Foundation

public struct TokenTotals: Codable, Equatable, Sendable {
    public let uncachedInput: Int64
    public let cachedInput: Int64
    public let cacheCreation: Int64
    public let output: Int64
    public let reasoning: Int64

    public init(
        uncachedInput: Int64 = 0,
        cachedInput: Int64 = 0,
        cacheCreation: Int64 = 0,
        output: Int64 = 0,
        reasoning: Int64 = 0
    ) {
        self.uncachedInput = uncachedInput
        self.cachedInput = cachedInput
        self.cacheCreation = cacheCreation
        self.output = output
        self.reasoning = reasoning
    }

    public var processed: Int64 {
        uncachedInput + cachedInput + cacheCreation + output
    }

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            uncachedInput: lhs.uncachedInput + rhs.uncachedInput,
            cachedInput: lhs.cachedInput + rhs.cachedInput,
            cacheCreation: lhs.cacheCreation + rhs.cacheCreation,
            output: lhs.output + rhs.output,
            reasoning: lhs.reasoning + rhs.reasoning
        )
    }
}
