import Foundation

public struct UsageHistorySummary: Codable, Equatable, Sendable {
    public let totalCostUSD: Double
    public let sessions: Int
    public let unpricedRecords: Int
    public let totals: TokenTotals
    public let cacheSavingsUSD: Double
    public let providers: [ProviderUsageSummary]
    public let dailyCosts: [DailyUsageCost]
    public let models: [ModelUsageSummary]

    public init(
        totalCostUSD: Double,
        sessions: Int,
        unpricedRecords: Int,
        totals: TokenTotals,
        cacheSavingsUSD: Double,
        providers: [ProviderUsageSummary] = [],
        dailyCosts: [DailyUsageCost] = [],
        models: [ModelUsageSummary] = []
    ) {
        self.totalCostUSD = totalCostUSD
        self.sessions = sessions
        self.unpricedRecords = unpricedRecords
        self.totals = totals
        self.cacheSavingsUSD = cacheSavingsUSD
        self.providers = providers
        self.dailyCosts = dailyCosts
        self.models = models
    }
}

public struct ProviderUsageSummary: Codable, Equatable, Sendable {
    public let provider: UsageProvider
    public let costUSD: Double
    public let sessions: Int
    public let tokens: Int64

    public init(provider: UsageProvider, costUSD: Double, sessions: Int, tokens: Int64) {
        self.provider = provider
        self.costUSD = costUSD
        self.sessions = sessions
        self.tokens = tokens
    }
}

public struct DailyUsageCost: Codable, Equatable, Hashable, Sendable {
    public let day: String
    public let provider: UsageProvider
    public let costUSD: Double
    public let tokens: Int64

    public init(day: String, provider: UsageProvider, costUSD: Double, tokens: Int64) {
        self.day = day
        self.provider = provider
        self.costUSD = costUSD
        self.tokens = tokens
    }
}

public struct ModelUsageSummary: Codable, Equatable, Sendable {
    public let provider: UsageProvider
    public let model: String
    public let costUSD: Double
    public let tokens: Int64

    public init(provider: UsageProvider, model: String, costUSD: Double, tokens: Int64) {
        self.provider = provider
        self.model = model
        self.costUSD = costUSD
        self.tokens = tokens
    }
}
