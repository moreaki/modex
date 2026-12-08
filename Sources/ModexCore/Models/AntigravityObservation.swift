import Foundation

public enum AntigravitySource: String, Codable, CaseIterable, Sendable {
    case cli, desktop
}

public struct AntigravityObservation: Codable, Sendable, Equatable, Identifiable {
    public struct Quota: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let remainingFraction: Double?
        public let remainingAmount: Double?
        public let resetAt: Date?
        public let disabled: Bool?
    }

    public let conversationID: UUID
    public let source: AntigravitySource
    public internal(set) var observedAt: Date
    public var title: String?
    public var workspace: String?
    public var model: String?
    public var effort: String?
    public var state: String?
    public var plan: String?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var contextCapacity: Int?
    public var contextUsedPercent: Double?
    public var lastInputTokens: Int?
    public var lastOutputTokens: Int?
    public var lastCacheReadTokens: Int?
    public var lastCacheWriteTokens: Int?
    public var quotas: [Quota] = []

    public var id: UUID { conversationID }

    public init(conversationID: UUID, source: AntigravitySource, observedAt: Date) {
        self.conversationID = conversationID
        self.source = source
        self.observedAt = observedAt
    }

    public func isStale(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(observedAt) > 120
    }
}
