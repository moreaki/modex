import Foundation

/// Number of retained requests reporting each counter. Missing values do not
/// count toward coverage, and a reported zero does.
public struct GeminiUsageCoverage: Equatable, Sendable {
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedInputTokens: Int
    public let thinkingTokens: Int
    public let toolUseTokens: Int
    public let totalTokens: Int
}

/// Usage from locally imported Gemini API responses for a single project.
/// Each total sums only the requests that reported that field.
public struct GeminiProjectUsage: Equatable, Sendable, Identifiable {
    public var id: String { project }
    public let project: String
    public let requestCount: Int
    public let firstObservedAt: Date
    public let observedAt: Date
    public let models: [String]
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedInputTokens: Int?
    public let thinkingTokens: Int?
    public let toolUseTokens: Int?
    public let totalTokens: Int?
    public let coverage: GeminiUsageCoverage
}
