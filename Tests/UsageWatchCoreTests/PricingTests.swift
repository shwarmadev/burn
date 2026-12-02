import Foundation
import Testing
import UsageWatchModels
@testable import UsageWatchCore

@Suite("API-equivalent pricing")
struct PricingTests {
    @Test("provider-reported cost takes precedence over model rates")
    func prefersProviderCost() {
        let price = UsagePricer.price(
            tokens: .init(uncachedInput: 100, cachedInput: 20, cacheCreation: 10, output: 5),
            rate: .init(input: 1, output: 1, cacheRead: 1, cacheCreation: 1),
            providerReportedCost: 4.25
        )

        #expect(price == .init(costUSD: 4.25, source: .providerReported))
    }

    @Test("prices disjoint token categories and calculates cache savings")
    func pricesTokenCategories() {
        let tokens = TokenTotals(
            uncachedInput: 100,
            cachedInput: 200,
            cacheCreation: 50,
            output: 25
        )
        let rate = ModelRate(
            input: 0.01,
            output: 0.04,
            cacheRead: 0.001,
            cacheCreation: 0.0125
        )

        let price = UsagePricer.price(
            tokens: tokens,
            rate: rate,
            providerReportedCost: nil
        )

        #expect(abs(price.costUSD - 2.825) < 0.000_001)
        #expect(price.source == .modelRate)
        #expect(abs(UsagePricer.cacheSavings(tokens: tokens, rate: rate) - 1.8) < 0.000_001)
    }

    @Test("parses LiteLLM rates and creates an unambiguous bare model alias")
    func parsesRateTable() throws {
        let data = Data(
            #"{"anthropic/claude-opus-4-1":{"input_cost_per_token":0.000015,"output_cost_per_token":0.000075,"cache_read_input_token_cost":0.0000015,"cache_creation_input_token_cost":0.00001875},"synthetic":{"input_cost_per_token":true,"output_cost_per_token":1}}"#.utf8
        )

        let rates = try UsageRateTable.parse(data)

        #expect(rates["anthropic/claude-opus-4-1"]?.input == 0.000015)
        #expect(rates["claude-opus-4-1"] == rates["anthropic/claude-opus-4-1"])
        #expect(rates["synthetic"] == nil)
    }
}
