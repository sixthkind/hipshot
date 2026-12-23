import Foundation

/// API list prices, USD per million tokens, used to put a dollar value on
/// the tokens an agent used. A subscription user does not pay these: the
/// Agents page calls the result "API value".
///
/// Kept in code (no network fetch). When a model is missing, its responses
/// count as unpriced and totals show as a lower bound ("≥ $X").
struct AgentRate {
    var input: Double
    var output: Double
    var cacheRead: Double
    /// Short-lived (5-minute) cache write.
    var cacheWrite: Double
    /// Long-lived (1-hour) cache write.
    var cacheWriteLong: Double

    /// Anthropic's usual cache multipliers: write 1.25×, 1-hour write 2×, read 0.1×.
    static func anthropic(_ input: Double, _ output: Double, cacheRead: Double? = nil) -> AgentRate {
        AgentRate(input: input, output: output, cacheRead: cacheRead ?? input * 0.1,
                  cacheWrite: input * 1.25, cacheWriteLong: input * 2)
    }

    /// OpenAI-style: cached input at a fraction, cache writes at 1.25×.
    static func openAI(_ input: Double, _ output: Double, cached: Double) -> AgentRate {
        AgentRate(input: input, output: output, cacheRead: cached, cacheWrite: input * 1.25, cacheWriteLong: input * 1.25)
    }
}

enum AgentPricing {
    /// Model families by normalized name prefix. The longest matching prefix
    /// wins, so "claude-opus-5-5" beats "claude-opus-5".
    ///
    /// Claude: Anthropic list prices (Nov 2026). OpenAI: third-party listings,
    /// which disagree in places; treat those as estimates.
    static let table: [String: AgentRate] = [
        // Anthropic
        "claude-fable-5-2": .anthropic(8, 40, cacheRead: 0.20),
        "claude-mythos-5-2": .anthropic(8, 40, cacheRead: 0.20),
        "claude-fable-5-1": .anthropic(10, 50),
        "claude-mythos-5-1": .anthropic(10, 50),
        "claude-fable-5": .anthropic(10, 50),
        "claude-opus-5-5": .anthropic(4, 20, cacheRead: 0.20),
        "claude-opus-5": .anthropic(5, 25),
        "claude-opus-4-8": .anthropic(5, 25),
        "claude-opus-4-7": .anthropic(5, 25),
        "claude-opus-4-6": .anthropic(5, 25),
        "claude-opus-4-5": .anthropic(5, 25),
        "claude-opus-4-1": .anthropic(15, 75),
        "claude-opus-4": .anthropic(15, 75),
        "claude-sonnet-5-5": .anthropic(2, 10, cacheRead: 0.10),
        "claude-sonnet-5": .anthropic(2, 10),
        "claude-sonnet-4-6": .anthropic(3, 15),
        "claude-sonnet-4-5": .anthropic(3, 15),
        "claude-sonnet-4": .anthropic(3, 15),
        "claude-haiku-5-5": .anthropic(0.10, 0.50),
        "claude-haiku-4-5": .anthropic(1, 5),
        // OpenAI (estimates)
        "gpt-6-astra": .openAI(8, 40, cached: 0.80),
        "gpt-6-sol": .openAI(2, 10, cached: 0.10),
        "gpt-6-terra": .openAI(1, 5, cached: 0.05),
        "gpt-6-luna": .openAI(0.10, 0.50, cached: 0.01),
        "gpt-5-codex": .openAI(1.25, 10, cached: 0.125),
        "gpt-5-1-codex": .openAI(1.25, 10, cached: 0.125),
        "gpt-5-1": .openAI(1.25, 10, cached: 0.125),
        "gpt-5": .openAI(1.25, 10, cached: 0.125),
        "gpt-5-mini": .openAI(0.25, 2, cached: 0.025),
        "gpt-5-nano": .openAI(0.05, 0.40, cached: 0.005),
    ]

    /// Words that name a different (cheaper or dearer) sibling of a family:
    /// "gpt-5-mini" must not borrow "gpt-5"'s price.
    private static let siblingWords: Set<String> = ["mini", "nano", "pro", "max", "lite", "flash", "turbo", "fast"]

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: AgentRate?] = [:]

    static func rate(for model: String) -> AgentRate? {
        cacheLock.lock()
        if let hit = cache[model] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let found = lookup(normalize(model))
        cacheLock.lock()
        cache[model] = found
        cacheLock.unlock()
        return found
    }

    /// lowercased, provider prefix and "[…]" / "@…" suffixes dropped, dots to dashes.
    static func normalize(_ model: String) -> String {
        var name = model.lowercased()
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        if let cut = name.firstIndex(where: { $0 == "[" || $0 == "@" }) { name = String(name[..<cut]) }
        name = name.replacingOccurrences(of: ".", with: "-")
        // Bedrock / Vertex forms: "anthropic.claude-…", "us.anthropic.claude-…".
        if let range = name.range(of: "claude-") { name = String(name[range.lowerBound...]) }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static func lookup(_ name: String) -> AgentRate? {
        var best: (key: String, rate: AgentRate)?
        for (key, rate) in table where name.hasPrefix(key) {
            let rest = name.dropFirst(key.count)
            if !rest.isEmpty {
                // A word boundary, and what follows may only be a date or a
                // version tag, never a sibling's name.
                guard rest.first == "-" else { continue }
                let words = rest.split(separator: "-").map(String.init)
                if words.contains(where: { siblingWords.contains($0) }) { continue }
            }
            if best == nil || key.count > best!.key.count { best = (key, rate) }
        }
        return best?.rate
    }

    static func cost(_ tokens: AgentTokens, model: String) -> Double? {
        guard let r = rate(for: model) else { return nil }
        let shortWrite = max(0, tokens.cacheWrite - tokens.cacheWriteLong)
        let sum = Double(tokens.input) * r.input
            + Double(shortWrite) * r.cacheWrite
            + Double(tokens.cacheWriteLong) * r.cacheWriteLong
            + Double(tokens.cacheRead) * r.cacheRead
            + Double(tokens.written) * r.output
        return sum / 1_000_000
    }
}
