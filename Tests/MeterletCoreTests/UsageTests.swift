import Foundation
import Testing
@testable import MeterletCore

private let now = ISO8601DateFormatter().date(from: "2026-09-06T05:20:00Z")!

private func fixture(_ file: String) throws -> Data {
    try Data(contentsOf: Bundle.module.url(forResource: file, withExtension: nil, subdirectory: "Fixtures")!)
}

@Test func codexPrefersWeeklyBucketOverLegacyLimits() throws {
    let snapshot = try CodexLimitsParser.parse(fixture("codex.json"), now: now)
    #expect(snapshot.windows.count == 1)
    #expect(snapshot.primary?.usedPercent == 28)
    #expect(snapshot.primary?.durationMinutes == 10080)
    #expect(snapshot.windows.first?.id == "codex.primary")
    #expect(L10n(.en).windowTitle(snapshot.primary!) == "Weekly usage")
}

@Test func codexFallbackAndMissingValues() throws {
    let data = Data(#"{"rateLimits":{"primary":{"usedPercent":0,"resetsAt":null,"windowDurationMins":null}},"rateLimitsByLimitId":null}"#.utf8)
    let snapshot = try CodexLimitsParser.parse(data)
    #expect(snapshot.primary?.percentText == "0%")
    #expect(snapshot.primary?.resetsAt == nil)
    #expect(throws: UsageError.noUsage(.codex)) {
        try CodexLimitsParser.parse(Data(#"{"rateLimits":{"primary":null}}"#.utf8))
    }
    #expect(throws: UsageError.invalidResponse(.codex)) { try CodexLimitsParser.parse(Data("bad".utf8)) }
}

@Test func expiredAndStaleDataNeverLooksLive() {
    let window = UsageWindow(id: "codex.primary", durationMinutes: 10_080, usedPercent: 100, resetsAt: now, isPrimary: true)
    var snapshot = UsageSnapshot(provider: .codex, windows: [window], fetchedAt: now)
    #expect(snapshot.menuText(at: now) == "—")
    snapshot.windows[0].resetsAt = now.addingTimeInterval(10000)
    #expect(snapshot.menuText(at: now) == "100%")
    #expect(snapshot.menuText(at: now.addingTimeInterval(900)) == "—")
    #expect(L10n(.ja).countdown(to: now, now: now) == "最新の使用量を確認中")
}

@Test func refreshBackoffIsBoundedAndPowerAware() {
    let policy = RefreshPolicy()
    #expect(policy.delay(failures: 0, lowPower: false) == 300)
    #expect(policy.delay(failures: 0, lowPower: true) == 600)
    #expect(policy.delay(failures: 1, lowPower: false) == 600)
    #expect(policy.delay(failures: 100, lowPower: true) == 3600)
}

@Test func cachePersistsOnlyNormalizedUsageAndPreservesAge() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = SnapshotCache(directory: directory)
    let snapshot = try CodexLimitsParser.parse(fixture("codex.json"), now: now)
    try cache.save(snapshot)
    #expect(cache.load(.codex) == snapshot)
    #expect(cache.load(.claude) == nil)
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("codex.json").path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
}

@Test func languagesHaveMatchingTranslations() {
    for key in ["settings.menuWindow", "settings.menu", "usage.title", "status.fableMissing", "error.signIn", "settings.privacy", "window.weekly", "error.codexNotFound", "error.claudeNotFound", "error.claudeSignIn", "error.updateCLI", "credits.balance", "credits.freeResets", "credits.resetCountUntil", "extra.title", "extra.off"] {
        #expect(L10n(.en).text(key) != key)
        #expect(L10n(.ja).text(key) != key)
        #expect(L10n(.en).text(key) != L10n(.ja).text(key))
    }
    #expect(L10n(.ja).format("settings.minutes", 5) == "5分")
    #expect(L10n(.en).format("window.hours", 24) == "24-hour usage")
}

@Test func codexExcludesSparkByIDOrNameAndKeepsOtherBuckets() throws {
    let data = Data(#"{"rateLimitsByLimitId":{"codex_sPaRk":{"primary":{"usedPercent":1}},"other":{"limitName":"Codex SPARK","primary":{"usedPercent":2}},"alias":{"limitId":"SPARK_preview","primary":{"usedPercent":3}},"future":{"limitName":"Future","primary":{"usedPercent":4}}}}"#.utf8)
    let snapshot = try CodexLimitsParser.parse(data)
    #expect(snapshot.windows.map(\.id) == ["future.primary"])
    #expect(snapshot.windows.first?.scope == "Future")
}

@Test func menuWindowDefaultsToWeeklyAndRespectsProviderSelection() throws {
    let claude = try ClaudeUsageParser.parse(fixture("claude-usage.jsonl"), now: now)
    #expect(claude.primary?.id == "session")
    #expect(claude.menuWindow(preferring: nil)?.id == "weekly")
    #expect(claude.menuWindow(preferring: "session")?.id == "session")
    #expect(claude.menuWindow(preferring: "weekly.fable")?.id == "weekly.fable")
    #expect(claude.menuWindow(preferring: "missing")?.id == "weekly")
    #expect(claude.menuText(at: now) == "11%")
    #expect(claude.menuText(at: now, windowID: "session") == "6%")
    #expect(claude.menuText(at: now, windowID: "weekly.fable") == "19%")
    #expect(claude.menuText(at: now, windowID: "missing") == "11%")
    let codex = try CodexLimitsParser.parse(fixture("codex.json"), now: now)
    #expect(codex.menuWindow(preferring: nil)?.id == "codex.primary")
    #expect(codex.menuText(at: now) == "28%")
}

@Test func menuWindowFallbacksAndExpiryUseTheSelectedWindow() {
    let session = UsageWindow(id: "session", durationMinutes: 300, usedPercent: 10, isPrimary: true)
    let scoped = UsageWindow(id: "weekly.fable", scope: "Fable", durationMinutes: 10_080, usedPercent: 20)
    let weekly = UsageWindow(id: "weekly", durationMinutes: 10_080, usedPercent: 30, resetsAt: now)
    var snapshot = UsageSnapshot(provider: .claude, windows: [session, scoped, weekly], fetchedAt: now)
    #expect(snapshot.menuWindow(preferring: nil)?.id == "weekly")
    #expect(snapshot.menuText(at: now) == "—")
    #expect(snapshot.menuText(at: now, windowID: "session") == "10%")
    #expect(snapshot.menuText(at: now.addingTimeInterval(900), windowID: "session") == "—")
    snapshot.windows.removeLast()
    #expect(snapshot.menuWindow(preferring: "missing")?.id == "weekly.fable")
    snapshot.windows.removeLast()
    #expect(snapshot.menuWindow(preferring: nil)?.id == "session")
    snapshot.windows.removeAll()
    #expect(snapshot.menuWindow(preferring: nil) == nil)
    #expect(snapshot.menuText(at: now) == "—")
}

@Test func claudeParsesStructuredLimits() throws {
    let snapshot = try ClaudeUsageParser.parse(fixture("claude-usage.jsonl"), now: now)
    #expect(snapshot.fetchedAt == now)
    #expect(snapshot.windows.map(\.id) == ["session", "weekly", "weekly.fable"])
    #expect(snapshot.windows.map(\.scope) == [nil, nil, "Fable"])
    #expect(snapshot.windows.map(\.durationMinutes) == [300, 10080, 10080])
    #expect(snapshot.windows.map(\.usedPercent) == [6, 11, 19])
    #expect(snapshot.windows.map(\.isPrimary) == [true, false, false])
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    #expect(snapshot.windows.map(\.resetsAt) == [
        "2026-09-16T19:00:00.661315+00:00", "2026-09-20T08:00:00.661340+00:00", "2026-09-20T08:00:00.661585+00:00",
    ].map { formatter.date(from: $0) })
    #expect(snapshot.windows.allSatisfy { $0.resetDescription == nil })
}

private func structuredUsage(_ limits: String) -> Data {
    Data(#"{"type":"assistant","usage_report":{"rate_limits":{"limits":\#(limits.replacingOccurrences(of: "\n", with: ""))}}}"#.utf8)
}

@Test func claudeKeepsUnknownKindsAndOptionalDates() throws {
    let snapshot = try ClaudeUsageParser.parse(structuredUsage("""
    [
      {"kind":"monthly_all","group":"monthly","percent":3,"resets_at":null},
      {"kind":"monthly_scoped","group":"monthly","percent":4,"scope":{"model":{"display_name":"Future"}},"resets_at":"bad"},
      {"kind":"weekly_scoped","group":"weekly","percent":5,"scope":{"model":{"display_name":""}},"resets_at":"2026-09-20T08:00:00Z"}
    ]
    """))
    #expect(snapshot.windows.map(\.id) == ["monthly_all", "monthly_scoped.future", "weekly.scoped"])
    #expect(snapshot.windows.map(\.durationMinutes) == [nil, nil, 10080])
    #expect(snapshot.windows.map(\.resetsAt) == [nil, nil, ISO8601DateFormatter().date(from: "2026-09-20T08:00:00Z")])
    #expect(!snapshot.windows.contains { $0.isFable })
}

@Test func claudeUsesLastReportAndLastDuplicateInFirstSeenOrder() throws {
    var data = try fixture("claude-usage.jsonl")
    data.append(structuredUsage("""
    [
      {"kind":"weekly_all","group":"weekly","percent":1,"scope":{"model":{"display_name":"ignored"}}},
      {"kind":"session","group":"session","percent":2},
      {"kind":"weekly_all","group":"weekly","percent":3},
      {"kind":"weekly_scoped","group":"weekly","percent":"19"},
      {"kind":"weekly_scoped","group":"weekly","percent":true}
    ]
    """.replacingOccurrences(of: "\n", with: "")))
    let snapshot = try ClaudeUsageParser.parse(data)
    #expect(snapshot.windows.map(\.id) == ["weekly", "session"])
    #expect(snapshot.windows.map(\.usedPercent) == [3, 2])
    #expect(snapshot.windows.first?.scope == nil)
}

@Test(arguments: ["[]", #"[{"kind":"session","percent":"invalid"}]"#])
func claudeMissingLimitsAreUnavailable(limits: String) throws {
    let data = structuredUsage(limits)
    #expect(throws: UsageError.unavailable(.claude)) { try ClaudeUsageParser.parse(data) }
    var withError = data
    withError.append(Data("\n".utf8))
    withError.append(Data(#"{"type":"result","result":"Failed to load usage data","is_error":true}"#.utf8))
    #expect(throws: UsageError.unavailable(.claude)) { try ClaudeUsageParser.parse(withError) }
}

@Test func claudeIgnoresNonJSONNoiseAndInitMetadata() throws {
    var data = Data("arbitrary hook output\n".utf8)
    data.append(try fixture("claude-usage.jsonl"))
    #expect(try ClaudeUsageParser.parse(data).windows.count == 3)
    let initOnly = Data(#"{"type":"system","slash_commands":["not logged in","unknown option"],"cwd":"/error fetching"}"#.utf8)
    #expect(throws: UsageError.noUsage(.claude)) { try ClaudeUsageParser.parse(initOnly) }
    var oldCLI = initOnly
    oldCLI.append(Data("\n{\"type\":\"assistant\"}".utf8))
    #expect(throws: UsageError.unsupportedCLI(.claude)) { try ClaudeUsageParser.parse(oldCLI) }
}

@Test(arguments: [
    ("Not logged in", UsageError.signInRequired(.claude)),
    ("Choose the text style", UsageError.setupRequired(.claude)),
    ("Error: 429 Too many requests", UsageError.rateLimited(.claude)),
    ("error: unknown option", UsageError.unsupportedCLI(.claude)),
    ("Failed to load usage data", UsageError.unavailable(.claude)),
])
func claudeErrorsDoNotBecomeZeroUsage(text: String, error: UsageError) throws {
    #expect(throws: error) { try ClaudeUsageParser.parse(Data(text.utf8)) }
    let result = try JSONSerialization.data(withJSONObject: ["type": "result", "is_error": true, "result": text] as [String: Any])
    #expect(throws: error) { try ClaudeUsageParser.parse(result) }
    let assistant = try JSONSerialization.data(withJSONObject: ["type": "assistant", "message": ["content": [["text": text]]]])
    #expect(throws: error) { try ClaudeUsageParser.parse(assistant) }
}

@Test func codexReadsCreditBalanceAndAvailableFreeResets() throws {
    let data = Data(#"""
    {"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":100,"windowDurationMins":10080},
      "credits":{"hasCredits":true,"unlimited":false,"balance":"57746.6589858334"}}},
     "rateLimitResetCredits":{"availableCount":2,"credits":[
      {"status":"available","expiresAt":1789500000},
      {"status":"available","expiresAt":1789000000}]}}
    """#.utf8)
    let snapshot = try CodexLimitsParser.parse(data, now: now)
    #expect(snapshot.windows.map(\.usedPercent) == [100])
    #expect(snapshot.credits == CreditBalance(balance: 57746.6589858334))
    #expect(snapshot.freeResets == FreeResets(count: 2, expiresAt: Date(timeIntervalSince1970: 1789000000)))
    #expect(L10n(.ja).credits(snapshot.credits!) == "57,747")
    #expect(L10n(.en).credits(snapshot.credits!) == "57,747")
    #expect(L10n(.en).freeResets(FreeResets(count: 1)) == "1 left")
    #expect(L10n(.ja).freeResets(FreeResets(count: 1)) == "1回")
}

@Test func codexFreeResetCountTrustsTotalOverCappedDetails() throws {
    func resets(_ summary: String) throws -> FreeResets? {
        try CodexLimitsParser.parse(Data(#"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":5}}},"rateLimitResetCredits":\#(summary)}"#.utf8), now: now).freeResets
    }
    // The backend may cap the detail rows below the total.
    #expect(try resets(#"{"availableCount":3,"credits":[{"status":"available","expiresAt":1789000000}]}"#)
            == FreeResets(count: 3, expiresAt: Date(timeIntervalSince1970: 1789000000)))
    #expect(try resets(#"{"availableCount":3,"credits":null}"#) == FreeResets(count: 3))
    #expect(try resets(#"{"availableCount":2,"credits":[]}"#) == FreeResets(count: 2))
    // A detail row already known to be expired is not counted, and its date is not shown.
    #expect(try resets(#"{"availableCount":3,"credits":[{"status":"available","expiresAt":1700000000},{"status":"available","expiresAt":1789000000},{"status":"redeemed","expiresAt":1600000000}]}"#)
            == FreeResets(count: 2, expiresAt: Date(timeIntervalSince1970: 1789000000)))
    #expect(try resets(#"{"availableCount":1,"credits":[{"status":"available","expiresAt":1700000000}]}"#) == nil)
    // Rows without an expiry never expire.
    #expect(try resets(#"{"availableCount":1,"credits":[{"status":"available","expiresAt":null}]}"#) == FreeResets(count: 1))
    // Without a usable total, fall back to the unexpired detail rows.
    #expect(try resets(#"{"availableCount":"x","credits":[{"status":"available","expiresAt":1789000000},{"status":"available","expiresAt":1700000000}]}"#)
            == FreeResets(count: 1, expiresAt: Date(timeIntervalSince1970: 1789000000)))
    #expect(try resets(#"{"availableCount":0,"credits":[]}"#) == nil)
}

@Test func codexCreditsAreOptionalAndNeverBreakLimits() throws {
    let base = #"{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":5},"credits":CREDITS}},"rateLimitResetCredits":RESETS}"#
    func parse(_ credits: String, _ resets: String = "null") throws -> UsageSnapshot {
        try CodexLimitsParser.parse(Data(base.replacingOccurrences(of: "CREDITS", with: credits)
            .replacingOccurrences(of: "RESETS", with: resets).utf8), now: now)
    }
    #expect(try CodexLimitsParser.parse(fixture("codex.json"), now: now).credits == nil)
    #expect(try parse(#"{"hasCredits":false,"unlimited":false,"balance":"0"}"#).credits == nil)
    #expect(try parse(#"{"hasCredits":true,"unlimited":false,"balance":null}"#).credits == nil)
    #expect(try parse(#"{"hasCredits":true,"unlimited":false,"balance":12.5}"#).credits == CreditBalance(balance: 12.5))
    let unlimited = try parse(#"{"hasCredits":true,"unlimited":true,"balance":null}"#)
    #expect(unlimited.credits == CreditBalance(balance: nil, unlimited: true))
    #expect(L10n(.ja).credits(unlimited.credits!) == "無制限")
    let odd = try parse(#""unexpected""#, #"{"availableCount":"x","credits":"y"}"#)
    #expect(odd.windows.count == 1)
    #expect(odd.credits == nil && odd.freeResets == nil)
    #expect(try parse("null", #"{"availableCount":2}"#).freeResets == FreeResets(count: 2))
    #expect(try parse("null", #"{"availableCount":0,"credits":[]}"#).freeResets == nil)
}

@Test func claudeReadsExtraUsageInMajorUnits() throws {
    let snapshot = try ClaudeUsageParser.parse(fixture("claude-usage.jsonl"), now: now)
    #expect(snapshot.extraUsage == ExtraUsage(isEnabled: false, used: 0, limit: 200, currency: "USD"))
    #expect(L10n(.en).extraUsage(snapshot.extraUsage!) == "$0.00 / $200.00")
    #expect(L10n(.ja).extraUsage(snapshot.extraUsage!) == "$0.00 / $200.00")
    let custom = ClaudeUsageParser.extraUsage(["is_enabled": true, "used_credits": 1234, "monthly_limit": NSNull(),
                                               "currency": "usd", "decimal_places": 2])
    #expect(custom == ExtraUsage(isEnabled: true, used: 12.34, limit: nil, currency: "USD"))
    #expect(L10n(.en).extraUsage(custom!) == "$12.34")
    #expect(ClaudeUsageParser.extraUsage(["is_enabled": true, "used_credits": true, "currency": "USD"]) == nil)
    #expect(ClaudeUsageParser.extraUsage(["used_credits": 1]) == nil)
    #expect(ClaudeUsageParser.extraUsage(nil) == nil)
}

@Test func cacheReadsSnapshotsWithoutBalancesAndKeepsNewOnes() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let legacy = #"{"provider":"codex","fetchedAt":0,"windows":[{"id":"codex.primary","durationMinutes":10080,"usedPercent":5,"isPrimary":true}]}"#
    try Data(legacy.utf8).write(to: directory.appendingPathComponent("codex.json"))
    let cache = SnapshotCache(directory: directory)
    #expect(cache.load(.codex)?.windows.count == 1)
    #expect(cache.load(.codex)?.credits == nil)
    var snapshot = try CodexLimitsParser.parse(fixture("codex.json"), now: now)
    snapshot.credits = CreditBalance(balance: 10)
    snapshot.freeResets = FreeResets(count: 1, expiresAt: now)
    try cache.save(snapshot)
    #expect(cache.load(.codex) == snapshot)
}
