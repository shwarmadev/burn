import CoreFoundation
import Foundation
import UsageWatchModels

public struct ModelRate: Codable, Equatable, Sendable {
    public let input: Double
    public let output: Double
    public let cacheRead: Double
    public let cacheCreation: Double

    public init(input: Double, output: Double, cacheRead: Double, cacheCreation: Double) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheCreation = cacheCreation
    }

    enum CodingKeys: String, CodingKey {
        case input = "input_cost"
        case output = "output_cost"
        case cacheRead = "cache_read_cost"
        case cacheCreation = "cache_creation_cost"
    }
}

public enum UsageRateTable {
    public static func parse(_ data: Data) throws -> [String: ModelRate] {
        guard
            let document = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        var rates: [String: ModelRate] = [:]
        for (rawName, rawValue) in document {
            guard
                let value = rawValue as? [String: Any],
                let input = finiteNumber(value["input_cost_per_token"]),
                let output = finiteNumber(value["output_cost_per_token"])
            else {
                continue
            }
            let normalized = normalize(rawName)
            rates[normalized] = ModelRate(
                input: input,
                output: output,
                cacheRead: finiteNumber(value["cache_read_input_token_cost"]) ?? input,
                cacheCreation: finiteNumber(value["cache_creation_input_token_cost"]) ?? input
            )
        }
        var aliases: [String: ModelRate?] = [:]
        for (name, rate) in rates {
            let alias = bare(name)
            guard alias != name, rates[alias] == nil else {
                continue
            }
            if let existing = aliases[alias] {
                if existing != rate {
                    aliases[alias] = nil
                }
            } else if !aliases.keys.contains(alias) {
                aliases[alias] = rate
            }
        }
        for (alias, rate) in aliases {
            if let rate {
                rates[alias] = rate
            }
        }
        return rates
    }

    public static func rate(in rates: [String: ModelRate], model: String) -> ModelRate? {
        let normalized = normalize(model)
        let name = bare(normalized)
        guard !name.isEmpty, !unpriceableModels.contains(name) else {
            return nil
        }
        return rates[normalized] ?? rates[name]
    }

    private static let unpriceableModels: Set<String> = [
        "<synthetic>", "synthetic", "opus", "sonnet", "haiku", "fable",
    ]

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func bare(_ value: String) -> String {
        value.split(separator: "/").last.map(String.init) ?? value
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard
            let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID()
        else {
            return nil
        }
        let result = number.doubleValue
        return result.isFinite && result >= 0 ? result : nil
    }
}

public struct PricedUsage: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case providerReported
        case modelRate
        case unpriced
    }

    public let costUSD: Double
    public let source: Source

    public init(costUSD: Double, source: Source) {
        self.costUSD = costUSD
        self.source = source
    }
}

public enum UsagePricer {
    public static func price(
        tokens: TokenTotals,
        rate: ModelRate?,
        providerReportedCost: Double?
    ) -> PricedUsage {
        if let cost = finiteNonnegative(providerReportedCost) {
            return PricedUsage(costUSD: cost, source: .providerReported)
        }
        guard let rate else {
            return PricedUsage(costUSD: 0, source: .unpriced)
        }
        return PricedUsage(
            costUSD: Double(tokens.uncachedInput) * rate.input
                + Double(tokens.cachedInput) * rate.cacheRead
                + Double(tokens.cacheCreation) * rate.cacheCreation
                + Double(tokens.output) * rate.output,
            source: .modelRate
        )
    }

    public static func cacheSavings(tokens: TokenTotals, rate: ModelRate?) -> Double {
        guard let rate else {
            return 0
        }
        return Double(tokens.cachedInput) * max(0, rate.input - rate.cacheRead)
    }

    private static func finiteNonnegative(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else {
            return nil
        }
        return value
    }
}
