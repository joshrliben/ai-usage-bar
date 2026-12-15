// AIUsageBar — menu bar app showing Claude and Codex (ChatGPT) plan-limit usage.
//
// Data sources (both undocumented; they are what Claude Code's /usage and Codex's /status use):
//   Claude: GET https://api.anthropic.com/api/oauth/usage, token from Keychain "Claude Code-credentials"
//   Codex:  GET https://chatgpt.com/backend-api/wham/usage, token from ~/.codex/auth.json
// Tokens are read fresh each refresh and never refreshed or written here, so Claude Code and
// Codex stay the owners of their sign-ins.

import AppKit
import SwiftUI

let refreshInterval: TimeInterval = 120
let claudeRefreshInterval: TimeInterval = 5 * 60

struct Window: Codable {
    var percent: Double
    var resetsAt: Date?
    var length: TimeInterval
    // % per hour over the last `recentSpan`, once the app has watched for at least 5 minutes.
    var recentRate: Double?

    // % per hour averaged since the window started; available immediately.
    var averageRate: Double? {
        guard let resetsAt else { return nil }
        let elapsed = length - resetsAt.timeIntervalSinceNow
        return elapsed > 60 ? percent / (elapsed / 3600) : nil
    }
}

let recentSpan: TimeInterval = 30 * 60

struct ServiceUsage: Codable {
    var fiveHour: Window?
    var weekly: Window?
    var error: String?
    var updated: Date?
}

enum FetchError: LocalizedError {
    case message(String)
    case rateLimited(retryAt: Date?)

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .rateLimited: return "Usage requests are rate limited."
        }
    }
}

// MARK: - Fetching

func getJSON(_ url: String, headers: [String: String]) async throws -> [String: Any] {
    var req = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
    let (data, response) = try await URLSession.shared.data(for: req)
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 0
    if status == 401 || status == 403 {
        throw FetchError.message("Sign-in expired. Open the app once to refresh it.")
    }
    if status == 429 {
        throw FetchError.rateLimited(retryAt: retryAfterDate(http?.value(forHTTPHeaderField: "Retry-After")))
    }
    guard status == 200, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw FetchError.message("HTTP \(status)")
    }
    return obj
}

func retryAfterDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    if let seconds = Int(value), seconds >= 0 {
        return Date().addingTimeInterval(TimeInterval(seconds))
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter.date(from: value)
}

func parseISO(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

func fetchClaude() async throws -> ServiceUsage {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = Pipe()
    try p.run()
    let raw = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let creds = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
          let oauth = creds["claudeAiOauth"] as? [String: Any],
          let token = oauth["accessToken"] as? String else {
        throw FetchError.message("No Claude Code sign-in found in Keychain.")
    }
    let obj = try await getJSON("https://api.anthropic.com/api/oauth/usage", headers: [
        "Authorization": "Bearer \(token)",
        "anthropic-beta": "oauth-2025-04-20",
    ])
    func window(_ key: String) -> Window? {
        guard let w = obj[key] as? [String: Any], let u = w["utilization"] as? Double else { return nil }
        return Window(percent: u, resetsAt: parseISO(w["resets_at"] as? String), length: key == "five_hour" ? 5 * 3600 : 7 * 86400)
    }
    let usage = ServiceUsage(fiveHour: window("five_hour"), weekly: window("seven_day"), updated: Date())
    guard usage.fiveHour != nil || usage.weekly != nil else {
        throw FetchError.message("Claude usage is unavailable.")
    }
    return usage
}

func fetchCodex() async throws -> ServiceUsage {
    let path = NSString(string: "~/.codex/auth.json").expandingTildeInPath
    guard let data = FileManager.default.contents(atPath: path),
          let auth = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tokens = auth["tokens"] as? [String: Any],
          let token = tokens["access_token"] as? String else {
        throw FetchError.message("No Codex sign-in found in ~/.codex/auth.json.")
    }
    let obj = try await getJSON("https://chatgpt.com/backend-api/wham/usage", headers: [
        "Authorization": "Bearer \(token)",
        "ChatGPT-Account-Id": tokens["account_id"] as? String ?? "",
        "User-Agent": "codex_cli_rs",
    ])
    let limits = obj["rate_limit"] as? [String: Any]
    func window(_ key: String) -> Window? {
        guard let w = limits?[key] as? [String: Any], let u = w["used_percent"] as? Double else { return nil }
        let reset = (w["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
        let fallback: TimeInterval = key == "primary_window" ? 5 * 3600 : 7 * 86400
        return Window(percent: u, resetsAt: reset, length: w["limit_window_seconds"] as? Double ?? fallback)
    }
    return ServiceUsage(fiveHour: window("primary_window"), weekly: window("secondary_window"), updated: Date())
}

// MARK: - Model

@MainActor
final class UsageModel: ObservableObject {
    @Published var claude = ServiceUsage()
    @Published var codex = ServiceUsage()
    @Published var refreshing = false
    var onChange: (() -> Void)?
    private var refreshTimer: Timer?
    private var nextClaudeRefresh = Date.distantPast
    private static let claudeCacheKey = "lastClaudeUsage"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.claudeCacheKey),
           let cached = try? JSONDecoder().decode(ServiceUsage.self, from: data) {
            claude = cached
            claude.error = "Showing saved usage while Claude refreshes."
        }
    }

    func startRefreshing() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let shouldRefreshClaude = Date() >= nextClaudeRefresh
        Task {
            async let c = shouldRefreshClaude ? capture { try await fetchClaude() } : nil
            async let x = capture { try await fetchCodex() }
            if let result = await c {
                nextClaudeRefresh = Date().addingTimeInterval(claudeRefreshInterval)
                var failureMessage: String?
                if case .failure(let error) = result,
                   case .rateLimited(let retryAt)? = error as? FetchError {
                    nextClaudeRefresh = max(nextClaudeRefresh, retryAt ?? .distantPast)
                    if let firstCheck = refreshTimer?.fireDate {
                        let checksToSkip = max(0, ceil(nextClaudeRefresh.timeIntervalSince(firstCheck) / refreshInterval))
                        let nextAttempt = firstCheck.addingTimeInterval(checksToSkip * refreshInterval)
                        let dateStyle: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(nextAttempt) ? .omitted : .abbreviated
                        let time = nextAttempt.formatted(date: dateStyle, time: .shortened)
                        failureMessage = "\(error.localizedDescription) Next automatic attempt around \(time)."
                    }
                }
                if case .success(let usage) = result,
                   let data = try? JSONEncoder().encode(usage) {
                    UserDefaults.standard.set(data, forKey: Self.claudeCacheKey)
                }
                apply(result, to: \.claude, name: "claude", failureMessage: failureMessage)
            }
            apply(await x, to: \.codex, name: "codex")
            refreshing = false
            onChange?()
        }
    }

    // On failure keep the last good numbers and attach the error, so a blip doesn't blank the bar.
    private func apply(
        _ r: Result<ServiceUsage, Error>,
        to key: ReferenceWritableKeyPath<UsageModel, ServiceUsage>,
        name: String,
        failureMessage: String? = nil
    ) {
        switch r {
        case .success(var u):
            track("\(name)-5h", &u.fiveHour)
            track("\(name)-weekly", &u.weekly)
            self[keyPath: key] = u
        case .failure(let e): self[keyPath: key].error = failureMessage ?? e.localizedDescription
        }
    }

    // In-memory (time, percent) history per window, used for the recent burn rate.
    private var samples: [String: [(Date, Double)]] = [:]

    private func track(_ key: String, _ window: inout Window?) {
        guard var w = window else { return }
        let now = Date()
        var s = samples[key, default: []]
        if let last = s.last, w.percent < last.1 { s.removeAll() }  // the window reset
        s.append((now, w.percent))
        s.removeAll { now.timeIntervalSince($0.0) > recentSpan }
        samples[key] = s
        if let first = s.first, now.timeIntervalSince(first.0) >= 5 * 60 {
            w.recentRate = (w.percent - first.1) / (now.timeIntervalSince(first.0) / 3600)
        }
        window = w
    }
}

// One line for the popover, e.g. "12%/h last 30m · 100% in ~1h40m". `warn` is set when the
// limit is projected to run out before it resets.
func burnSummary(_ w: Window) -> (text: String, warn: Bool)? {
    if w.percent >= 100 { return ("Limit reached", true) }
    let (rate, source) = w.recentRate.map { ($0, "last 30m") } ?? w.averageRate.map { ($0, "avg") } ?? (nil, "")
    guard let rate else { return nil }
    // Weekly windows read better per day.
    let rateText = w.length > 86400
        ? String(format: "%.1f%%/day", rate * 24)
        : String(format: "%.0f%%/h", rate)
    guard rate > 0.05 else { return ("\(rateText) \(source) · idle", false) }
    let runsOut = Date().addingTimeInterval((100 - w.percent) / rate * 3600)
    if let reset = w.resetsAt, runsOut >= reset {
        return ("\(rateText) \(source) · lasts to reset", false)
    }
    return ("\(rateText) \(source) · 100% in ~\(compactUntil(runsOut))", true)
}

func capture<T>(_ body: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}

func severityColor(_ p: Double?) -> NSColor {
    guard let p else { return .secondaryLabelColor }
    if p >= 90 { return .systemRed }
    if p >= 70 { return .systemOrange }
    return .labelColor
}

func untilString(_ d: Date?) -> String {
    guard let d else { return "" }
    let s = max(0, Int(d.timeIntervalSinceNow))
    let days = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if days > 0 { return "resets in \(days)d \(h)h" }
    if h > 0 { return "resets in \(h)h \(m)m" }
    return "resets in \(m)m"
}

func compactUntil(_ d: Date?) -> String {
    guard let d else { return "" }
    let s = max(0, Int(d.timeIntervalSinceNow))
    let days = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if days > 0 { return "\(days)d\(h)h" }
    if h > 0 { return "\(h)h\(m)m" }
    return "\(m)m"
}

// MARK: - Popover UI

struct LimitRow: View {
    let label: String
    let window: Window?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.system(size: 12))
                Spacer()
                Text(window.map { "\(Int($0.percent.rounded()))%" } ?? "—")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundColor(Color(severityColor(window?.percent)))
            }
            ProgressView(value: min(window?.percent ?? 0, 100), total: 100)
                .tint(Color(severityColor(window?.percent) == .labelColor ? .controlAccentColor : severityColor(window?.percent)))
            Text(untilString(window?.resetsAt)).font(.system(size: 10)).foregroundColor(.secondary)
            if let burn = window.flatMap(burnSummary) {
                Text(burn.text).font(.system(size: 10)).foregroundColor(burn.warn ? .orange : .secondary)
            }
        }
    }
}

struct ServiceSection: View {
    let title: String
    let usage: ServiceUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .bold))
            LimitRow(label: "5-hour", window: usage.fiveHour)
            LimitRow(label: "Weekly", window: usage.weekly)
            if let err = usage.error {
                Text(err).font(.system(size: 10)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                if let updated = usage.updated {
                    Text("Last successful update \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 10)).foregroundColor(.secondary)
                }
            }
        }
    }
}

struct PopoverView: View {
    @ObservedObject var model: UsageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ServiceSection(title: "Claude", usage: model.claude)
            Divider()
            ServiceSection(title: "Codex (ChatGPT)", usage: model.codex)
            Divider()
            HStack {
                let last = [model.claude.updated, model.codex.updated].compactMap { $0 }.min()
                Text(model.refreshing ? "Refreshing…" : last.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
                    .font(.system(size: 10)).foregroundColor(.secondary)
                Spacer()
                Button("Refresh") { model.refresh() }.controlSize(.small)
                Button("Quit") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 260)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = UsageModel()
    var item: NSStatusItem!
    let popover = NSPopover()
    var clockTimer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        // Track SwiftUI's size so the popover grows when rows appear after a refresh; with a fixed
        // size the extra height overflows and the top of the content gets clipped.
        let hosting = NSHostingController(rootView: PopoverView(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        model.onChange = { [weak self] in self?.updateTitle() }
        updateTitle()
        model.startRefreshing()
        // Keep the countdowns ticking between data refreshes.
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateTitle() }
        }
    }

    func updateTitle() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let title = NSMutableAttributedString()
        func part(_ label: String, _ window: Window?) {
            let pct = window.map { "\(Int($0.percent.rounded()))%" } ?? "–"
            title.append(NSAttributedString(string: "\(label) \(pct)", attributes: [
                .font: font, .foregroundColor: severityColor(window?.percent),
            ]))
            let until = compactUntil(window?.resetsAt)
            if !until.isEmpty {
                title.append(NSAttributedString(string: " \(until)", attributes: [
                    .font: font, .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
        }
        part("C", model.claude.fiveHour)
        title.append(NSAttributedString(string: " · ", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        part("X", model.codex.fiveHour)
        item.button?.attributedTitle = title
    }

    @objc func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// `AIUsageBar --print` fetches once and prints, for checking the data path without the UI.
if CommandLine.arguments.contains("--print") {
    func show(_ name: String, _ r: Result<ServiceUsage, Error>) {
        switch r {
        case .success(let u):
            for (label, w) in [("5h", u.fiveHour), ("weekly", u.weekly)] {
                print("\(name) \(label): \(w.map { "\(Int($0.percent))% \(untilString($0.resetsAt)) | \(burnSummary($0)?.text ?? "")" } ?? "—")")
            }
            print("\(name) bar: \(u.fiveHour.map { "\(Int($0.percent.rounded()))%" } ?? "–") \(compactUntil(u.fiveHour?.resetsAt))")
        case .failure(let e): print("\(name) error: \(e.localizedDescription)")
        }
    }
    let done = DispatchSemaphore(value: 0)
    Task {
        show("Claude", await capture { try await fetchClaude() })
        show("Codex", await capture { try await fetchCodex() })
        done.signal()
    }
    done.wait()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
