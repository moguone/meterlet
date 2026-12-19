import Foundation

public enum CodexLimitsParser {
    private struct Response: Decodable {
        var rateLimits: Bucket?
        var rateLimitsByLimitId: [String: Bucket]?
    }
    private struct Bucket: Decodable {
        var limitId: String?
        var limitName: String?
        var primary: Window?
        var secondary: Window?
    }
    private struct Window: Decodable {
        var usedPercent: Double
        var windowDurationMins: Int?
        var resetsAt: Double?
    }

    public static func parse(_ data: Data, now: Date = .now) throws -> UsageSnapshot {
        let response: Response
        do { response = try JSONDecoder().decode(Response.self, from: data) }
        catch { throw UsageError.invalidResponse(.codex) }
        var buckets = response.rateLimitsByLimitId ?? [:]
        if buckets.isEmpty, let legacy = response.rateLimits {
            buckets[legacy.limitId ?? "codex"] = legacy
        }
        var windows: [UsageWindow] = []
        let keys = buckets.keys.sorted { a, b in
            if (a == "codex") != (b == "codex") { return a == "codex" }
            return a < b
        }
        for key in keys {
            guard let bucket = buckets[key] else { continue }
            guard ![key, bucket.limitId, bucket.limitName].compactMap({ $0 })
                .contains(where: { $0.lowercased().contains("spark") }) else { continue }
            for (name, value) in [("primary", bucket.primary), ("secondary", bucket.secondary)] {
                guard let value, value.usedPercent.isFinite, value.usedPercent >= 0 else { continue }
                let scope = key == "codex" ? nil : (bucket.limitName ?? key)
                windows.append(UsageWindow(
                    id: "\(key).\(name)", scope: scope,
                    durationMinutes: value.windowDurationMins.flatMap { $0 > 0 ? $0 : nil },
                    usedPercent: value.usedPercent,
                    resetsAt: value.resetsAt.flatMap { $0 > 0 && $0.isFinite ? Date(timeIntervalSince1970: $0) : nil },
                    isPrimary: key == "codex" && name == "primary"
                ))
            }
        }
        guard !windows.isEmpty else { throw UsageError.noUsage(.codex) }
        let (credits, freeResets) = extras(data, now: now)
        return UsageSnapshot(provider: .codex, windows: windows, fetchedAt: now,
                             credits: credits, freeResets: freeResets)
    }

    /// Read separately so an unexpected shape never hides the rate limits.
    static func extras(_ data: Data, now: Date) -> (CreditBalance?, FreeResets?) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        let bucket = ((root["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any])
            ?? (root["rateLimits"] as? [String: Any])
        var credits: CreditBalance?
        if let value = bucket?["credits"] as? [String: Any] {
            if value["unlimited"] as? Bool == true {
                credits = CreditBalance(balance: nil, unlimited: true)
            } else if value["hasCredits"] as? Bool == true, let balance = jsonNumber(value["balance"]), balance >= 0 {
                credits = CreditBalance(balance: balance)
            }
        }
        var resets: FreeResets?
        if let value = root["rateLimitResetCredits"] as? [String: Any] {
            // `credits` holds detail rows that the backend may cap, so `availableCount` is the total.
            // Details only supply the expiry date and exclude rows already known to be expired.
            let details = (value["credits"] as? [[String: Any]] ?? [])
                .filter { $0["status"] as? String == "available" }
                .map { jsonNumber($0["expiresAt"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }
            let expired = details.filter { $0.map { $0 <= now } ?? false }.count
            let upcoming = details.compactMap { $0 }.filter { $0 > now }
            let total = jsonNumber(value["availableCount"]).flatMap { $0 >= 0 ? Int($0) : nil } ?? details.count
            let count = total - expired
            if count > 0 { resets = FreeResets(count: count, expiresAt: upcoming.min()) }
        }
        return (credits, resets)
    }
}
