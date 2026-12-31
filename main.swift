import AppKit
import Combine
import CryptoKit
import SwiftUI

// CC Manager: an always-on-top strip for macOS with one card per Claude Code profile,
// showing the weekly usage, the per-model usage and the free limit resets.
//
// Read-only: per profile it reads the saved login from the macOS Keychain (through
// /usr/bin/security, the same way Claude Code does) and sends ONE GET to the usage
// endpoint. It never refreshes, writes, logs or caches a token.
//
//   CCManager                  run the widget
//   CCManager --once           print the cards as text and exit
//   CCManager --snapshot f.png render the cards to a picture and exit
//   (add --collapsed to see the minimized form, --demo to use made-up sample data)

func appSupportDir() -> URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CCManager", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Profiles

// A profile is one Claude Code config directory (CLAUDE_CONFIG_DIR), each with its own login.
struct Profile {
    let id: String              // name shown on the card
    let configDir: String       // absolute path, no trailing slash
    var command: String? = nil  // optional: the shell command that opens this profile

    var isDefault: Bool { configDir == NSHomeDirectory() + "/.claude" }
    var identityFile: String {
        isDefault ? NSHomeDirectory() + "/.claude.json" : configDir + "/.claude.json"
    }
    // Claude Code names the Keychain item after the first 8 hex digits of sha256(config dir).
    var keychainService: String {
        if isDefault { return "Claude Code-credentials" }
        let hex = SHA256.hash(data: Data(configDir.utf8)).map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + hex.prefix(8)
    }
}

enum Profiles {
    // Optional list, in card order:
    //   [{"id": "work", "configDir": "~/.claude-work", "command": "ccw"}, ...]
    static var configURL: URL { appSupportDir().appendingPathComponent("profiles.json") }

    static func load() -> [Profile] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        if let data = try? Data(contentsOf: configURL),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let listed = list.compactMap { e -> Profile? in
                guard let raw = e["configDir"] as? String, !raw.isEmpty else { return nil }
                var dir = (raw as NSString).expandingTildeInPath
                while dir.count > 1, dir.hasSuffix("/") { dir.removeLast() }
                return Profile(id: e["id"] as? String ?? (dir as NSString).lastPathComponent,
                               configDir: dir, command: e["command"] as? String)
            }
            if !listed.isEmpty { return listed }
        }
        // No list: the default profile plus every ~/.claude-<name> folder that holds a login identity.
        var found = [Profile(id: "claude", configDir: home + "/.claude")]
        for name in ((try? fm.contentsOfDirectory(atPath: home)) ?? []).sorted() where name.hasPrefix(".claude-") {
            found.append(Profile(id: String(name.dropFirst(".claude-".count)), configDir: home + "/" + name))
        }
        return found.filter { fm.fileExists(atPath: $0.identityFile) }
    }
}

let allProfiles = Profiles.load()

// MARK: - Data

struct LimitRow: Codable {
    var label: String       // "7d", "Fable", "5h"
    var percent: Double
    var resetsAt: Date?
    var kind: String        // "all" | "scoped" | "session"
}

struct Grant: Codable {
    var kind: String        // "Fable reset", "Weekly reset", or the server label
    var left: Int
    var endsAt: Date?
}

struct Snapshot: Codable {
    var rows: [LimitRow]
    var grants: [Grant]
    var fetchedAt: Date
}

enum LoginState: String { case ok, signedOut, tokenExpired, error }

struct Account: Identifiable {
    let id: String
    var email: String
    var state: LoginState
    var snapshot: Snapshot?
    var lastActive: Date?
    var active = false
    var command: String?
}

struct GrantLine {
    var text: String
    var level: String       // "" | "amber" (< 7 days) | "red" (< 48 hours) | "dim"
}

enum Usage {
    static let url = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")!

    static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func date(_ v: Any?) -> Date? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    // The saved login of one profile. Returns nil when there is no readable item.
    static func readLogin(service: String) -> (token: String, expiresAt: Date?, ended: Bool)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oa = obj["claudeAiOauth"] as? [String: Any] else { return nil }
        let token = oa["accessToken"] as? String ?? ""
        let exp = number(oa["expiresAt"]).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        let ended = (oa["loginEnded"] as? String).map { !$0.isEmpty } ?? false
        return (token, exp, ended)
    }

    static func readEmail(identityFile: String) -> String {
        guard let data = FileManager.default.contents(atPath: identityFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oa = obj["oauthAccount"] as? [String: Any] else { return "" }
        return oa["emailAddress"] as? String ?? ""
    }

    static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    // The server only returns limit resets to the Claude Code client, so the request
    // carries the installed Claude Code version in its User-Agent.
    static func cliVersion() -> String {
        let home = NSHomeDirectory()
        for path in [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        where FileManager.default.isExecutableFile(atPath: path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["--version"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { continue }
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            if let r = text.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) { return String(text[r]) }
        }
        return "2.1.358"
    }

    static func get(token: String, userAgent: String) async -> (status: Int, body: [String: Any]?) {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (status, status == 200 ? body : nil)
        } catch {
            return (0, nil)
        }
    }

    static func parse(_ body: [String: Any], now: Date) -> Snapshot {
        var session: LimitRow?
        var weekly: LimitRow?
        var scoped: [LimitRow] = []
        for l in body["limits"] as? [[String: Any]] ?? [] {
            guard let pct = number(l["percent_precise"]) ?? number(l["percent"]) else { continue }
            let kind = l["kind"] as? String ?? ""
            let group = l["group"] as? String ?? ""
            let resets = date(l["resets_at"])
            if kind == "weekly_all" {
                weekly = LimitRow(label: "7d", percent: pct, resetsAt: resets, kind: "all")
            } else if kind == "weekly_scoped" {
                let scope = l["scope"] as? [String: Any]
                let model = scope?["model"] as? [String: Any]
                let name = model?["display_name"] as? String ?? (l["scope_key"] as? String)?.capitalized ?? "Model"
                scoped.append(LimitRow(label: name, percent: pct, resetsAt: resets, kind: "scoped"))
            } else if group == "session" || kind.contains("session") || kind.contains("five") {
                session = LimitRow(label: "5h", percent: pct, resetsAt: resets, kind: "session")
            }
        }
        if session == nil, let fh = body["five_hour"] as? [String: Any],
           let u = number(fh["utilization_precise"]) ?? number(fh["utilization"]) {
            session = LimitRow(label: "5h", percent: u, resetsAt: date(fh["resets_at"]), kind: "session")
        }
        if weekly == nil, let sd = body["seven_day"] as? [String: Any],
           let u = number(sd["utilization_precise"]) ?? number(sd["utilization"]) {
            weekly = LimitRow(label: "7d", percent: u, resetsAt: date(sd["resets_at"]), kind: "all")
        }

        var grants: [Grant] = []
        if let ce = body["cedar_ember"] as? [String: Any] {
            for g in ce["grants"] as? [[String: Any]] ?? [] {
                let label = g["label"] as? String ?? ""
                let clears = g["clears"] as? [String] ?? []
                let type = g["type"] as? String ?? ""
                var kind = label.isEmpty ? "Reset" : label
                if label.range(of: "fable", options: .caseInsensitive) != nil {
                    kind = "Fable reset"
                } else if clears.contains("seven_day") || type == "weekly" {
                    kind = "Weekly reset"
                } else if kind.count > 28 {
                    kind = String(kind.prefix(25)) + "..."
                }
                grants.append(Grant(kind: kind, left: Int(number(g["resets_left"]) ?? 0), endsAt: date(g["ends_at"])))
            }
        }
        return Snapshot(rows: [session, weekly].compactMap { $0 } + scoped, grants: grants, fetchedAt: now)
    }

    // One profile, start to finish. `cached` is the last good result, kept when a fetch fails.
    static func load(_ profile: Profile, userAgent: String, cached: Snapshot?) async -> Account {
        var acct = Account(id: profile.id, email: readEmail(identityFile: profile.identityFile),
                           state: .error, snapshot: cached, lastActive: modified(profile.identityFile),
                           command: profile.command)
        guard let login = readLogin(service: profile.keychainService), !login.token.isEmpty, !login.ended else {
            acct.state = .signedOut
            acct.snapshot = nil
            return acct
        }
        if let exp = login.expiresAt, exp < Date() {
            acct.state = .tokenExpired
            return acct
        }
        let r = await get(token: login.token, userAgent: userAgent)
        if r.status == 200, let body = r.body {
            acct.state = .ok
            acct.snapshot = parse(body, now: Date())
        } else if r.status == 401 || r.status == 403 {
            acct.state = .tokenExpired
        }
        return acct
    }
}

// MARK: - Text for the cards

enum CardText {
    static func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = pattern
        return f.string(from: date)
    }

    static func resetTime(_ date: Date?) -> String? {
        date.map { format($0, "EEE HH:mm") }
    }

    // Date only when more than 14 calendar days away, else date and time.
    static func until(_ end: Date, now: Date) -> String {
        let cal = Calendar.current
        let sameYear = cal.component(.year, from: end) == cal.component(.year, from: now)
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: end)).day ?? 0
        if days > 14 { return format(end, sameYear ? "MMM d" : "MMM d, yyyy") }
        return format(end, sameYear ? "MMM d h:mm a" : "MMM d, yyyy h:mm a")
    }

    static func asOf(_ date: Date, now: Date) -> String {
        "as of " + format(date, Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm" : "MMM d HH:mm")
    }

    // Up to two lines: resets of the same kind that end at the same moment are merged,
    // soonest first.
    static func grantLines(_ acct: Account, now: Date) -> [GrantLine] {
        struct Group { var kind: String; var endsAt: Date?; var count: Int }
        var groups: [Group] = []
        for g in acct.snapshot?.grants ?? [] where g.left > 0 && (g.endsAt.map { $0 > now } ?? true) {
            if let i = groups.firstIndex(where: {
                $0.kind == g.kind && $0.endsAt.map { Int($0.timeIntervalSince1970) } == g.endsAt.map { Int($0.timeIntervalSince1970) }
            }) {
                groups[i].count += g.left
            } else {
                groups.append(Group(kind: g.kind, endsAt: g.endsAt, count: g.left))
            }
        }
        groups.sort { ($0.endsAt ?? .distantFuture) < ($1.endsAt ?? .distantFuture) }
        if groups.isEmpty { return [GrantLine(text: "no free resets", level: "dim")] }

        var lines: [GrantLine] = []
        for (i, grp) in groups.prefix(2).enumerated() {
            let head = grp.kind.replacingOccurrences(of: " reset", with: "") + " x\(grp.count)"
            let extra = (i == 1 && groups.count > 2) ? " +\(groups.count - 2)" : ""
            guard let end = grp.endsAt else {
                lines.append(GrantLine(text: head + extra, level: ""))
                continue
            }
            let hours = end.timeIntervalSince(now) / 3600
            let date = until(end, now: now)
            var text = head + " until " + date + extra
            if text.count > 30 { text = head + " " + date + extra }
            lines.append(GrantLine(text: text, level: hours < 48 ? "red" : hours < 168 ? "amber" : ""))
        }
        return lines
    }

    static func plain(_ accounts: [Account], now: Date) -> String {
        var out = ""
        for a in accounts {
            out += "\(a.id)\(a.active ? " *" : "")  \(a.email)  [\(a.state.rawValue)]\n"
            if let s = a.snapshot {
                for r in s.rows {
                    out += "  \(r.label) \(Int(r.percent.rounded()))%  resets \(resetTime(r.resetsAt) ?? "-")\n"
                }
                for l in grantLines(a, now: now) { out += "  \(l.text)\(l.level.isEmpty ? "" : "  (\(l.level))")\n" }
                if a.state != .ok { out += "  \(asOf(s.fetchedAt, now: now))\n" }
            }
        }
        return out
    }
}

// MARK: - Model

@MainActor
final class Model: ObservableObject {
    @Published var accounts: [Account] = []
    // Minimized to a small pill. Remembered between launches.
    @Published var collapsed = UserDefaults.standard.bool(forKey: "collapsed") {
        didSet { if persist { UserDefaults.standard.set(collapsed, forKey: "collapsed") } }
    }
    var persist = true
    private var userAgent: String?
    private var refreshing = false

    private var cacheURL: URL { appSupportDir().appendingPathComponent("cache.json") }

    private func readCache() -> [String: Snapshot] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: cacheURL) else { return [:] }
        return (try? dec.decode([String: Snapshot].self, from: data)) ?? [:]
    }

    // Usage numbers only; never a token.
    private func writeCache() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        var map: [String: Snapshot] = [:]
        for a in accounts { if let s = a.snapshot { map[a.id] = s } }
        if let data = try? enc.encode(map) { try? data.write(to: cacheURL, options: .atomic) }
    }

    func refresh() async {
        if refreshing { return }
        refreshing = true
        defer { refreshing = false }

        if userAgent == nil {
            let version = await Task.detached { Usage.cliVersion() }.value
            userAgent = "claude-cli/\(version) (external, cli)"
        }
        let ua = userAgent!
        var known = readCache()
        for a in accounts { if let s = a.snapshot { known[a.id] = s } }

        var loaded: [String: Account] = [:]
        await withTaskGroup(of: Account.self) { group in
            for p in allProfiles {
                let cached = known[p.id]
                group.addTask { await Usage.load(p, userAgent: ua, cached: cached) }
            }
            for await a in group { loaded[a.id] = a }
        }
        var list = allProfiles.compactMap { loaded[$0.id] }
        // The highlighted card is the signed-in profile that was used most recently.
        if let i = list.indices.filter({ list[$0].state != .signedOut })
            .max(by: { (list[$0].lastActive ?? .distantPast) < (list[$1].lastActive ?? .distantPast) }) {
            list[i].active = true
        }
        accounts = list
        writeCache()
    }

    // Made-up sample data, for screenshots and for trying the look without a login.
    func loadDemo() {
        let now = Date()
        func day(_ n: Double) -> Date { now.addingTimeInterval(n * 86400) }
        accounts = [
            Account(id: "work", email: "alex@example.com", state: .ok, snapshot: Snapshot(rows: [
                LimitRow(label: "7d", percent: 17, resetsAt: day(3), kind: "all"),
                LimitRow(label: "Fable", percent: 11, resetsAt: day(3), kind: "scoped"),
            ], grants: [Grant(kind: "Fable reset", left: 3, endsAt: day(70))], fetchedAt: now), active: true),
            Account(id: "personal", email: "alex.home@example.com", state: .ok, snapshot: Snapshot(rows: [
                LimitRow(label: "7d", percent: 64, resetsAt: day(1.2), kind: "all"),
                LimitRow(label: "Fable", percent: 92, resetsAt: day(1.2), kind: "scoped"),
            ], grants: [Grant(kind: "Weekly reset", left: 1, endsAt: day(4)),
                        Grant(kind: "Fable reset", left: 1, endsAt: day(70))], fetchedAt: now)),
            Account(id: "team", email: "sam@example.org", state: .ok, snapshot: Snapshot(rows: [
                LimitRow(label: "7d", percent: 6, resetsAt: day(5), kind: "all"),
                LimitRow(label: "Fable", percent: 8, resetsAt: day(5), kind: "scoped"),
            ], grants: [], fetchedAt: now)),
            Account(id: "old", email: "pat@example.net", state: .signedOut),
        ]
    }
}

// MARK: - Views

enum Palette {
    static let strip = Color(red: 0.165, green: 0.165, blue: 0.175)
    static let card = Color(red: 0.215, green: 0.215, blue: 0.225)
    static let border = Color.white.opacity(0.22)
    static let activeBorder = Color(red: 0.85, green: 0.47, blue: 0.34)
    static let text = Color.white.opacity(0.95)
    static let dim = Color.white.opacity(0.55)
    static let track = Color.white.opacity(0.16)
    static let weekly = Color(red: 0.93, green: 0.58, blue: 0.42)
    static let scoped = Color(red: 0.66, green: 0.64, blue: 0.96)
    static let session = Color(red: 0.45, green: 0.78, blue: 0.75)
    static let amber = Color(red: 0.95, green: 0.74, blue: 0.32)
    static let red = Color(red: 0.96, green: 0.40, blue: 0.40)
}

struct BarRow: View {
    let row: LimitRow
    let showReset: Bool

    var color: Color {
        if row.percent >= 90 { return Palette.red }
        switch row.kind {
        case "all": return Palette.weekly
        case "session": return Palette.session
        default: return Palette.scoped
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(row.label)
                .foregroundStyle(Palette.dim)
                .lineLimit(1)
                .frame(width: 36, alignment: .leading)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Palette.track)
                RoundedRectangle(cornerRadius: 2).fill(color)
                    .frame(width: max(2, 34 * min(100, max(0, row.percent)) / 100))
            }
            .frame(width: 34, height: 8)
            Text("\(Int(row.percent.rounded()))%")
                .foregroundStyle(color)
                .frame(width: 28, alignment: .trailing)
            if showReset, let t = CardText.resetTime(row.resetsAt) {
                Text(t).foregroundStyle(Palette.dim).font(.system(size: 10)).lineLimit(1).fixedSize()
            }
        }
        .font(.system(size: 11))
    }
}

struct CardView: View {
    let account: Account
    let now: Date

    func color(_ level: String) -> Color {
        switch level {
        case "red": return Palette.red
        case "amber": return Palette.amber
        case "dim": return Palette.dim
        default: return Palette.text
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(account.id).font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.text)
                Spacer(minLength: 4)
                if account.state != .ok, let s = account.snapshot {
                    Text(CardText.asOf(s.fetchedAt, now: now)).font(.system(size: 9)).foregroundStyle(Palette.amber)
                }
            }
            Text(account.email.isEmpty ? "-" : account.email)
                .font(.system(size: 10)).foregroundStyle(Palette.dim)
                .lineLimit(1).truncationMode(.middle)

            if let s = account.snapshot {
                ForEach(Array(s.rows.enumerated()), id: \.offset) { i, row in
                    BarRow(row: row, showReset: i == s.rows.count - 1)
                }
                ForEach(Array(CardText.grantLines(account, now: now).enumerated()), id: \.offset) { _, line in
                    Text(line.text).font(.system(size: 10)).foregroundStyle(color(line.level)).lineLimit(1)
                }
            } else {
                Group {
                    switch account.state {
                    case .signedOut:
                        Text("signed out")
                        Text(account.command.map { "run \($0) to sign in" } ?? "sign in with Claude Code")
                    case .tokenExpired:
                        Text("login needs a refresh")
                        Text(account.command.map { "open \($0) once" } ?? "open this profile once")
                    default:
                        Text("no data yet")
                    }
                }
                .font(.system(size: 10)).foregroundStyle(Palette.dim)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(width: 180, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.card))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(account.active ? Palette.activeBorder : Palette.border, lineWidth: 1)
        )
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Palette.dim)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// Minimize / expand, and under it the X that closes the widget (quits the app).
// In the pill the two sit side by side, so the pill stays one line high.
struct ControlButtons: View {
    @ObservedObject var model: Model

    var body: some View {
        let layout = model.collapsed
            ? AnyLayout(HStackLayout(spacing: 0))
            : AnyLayout(VStackLayout(spacing: 0))
        layout {
            IconButton(symbol: model.collapsed ? "chevron.down" : "minus",
                       help: model.collapsed ? "Expand" : "Minimize") {
                model.collapsed.toggle()
            }
            IconButton(symbol: "xmark", help: "Close CC Manager") {
                NSApp.terminate(nil)
            }
        }
    }
}

// The minimized form: one short figure per signed-in profile (its highest bar).
struct PillView: View {
    let accounts: [Account]

    var body: some View {
        HStack(spacing: 8) {
            Text("CC").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.text)
            ForEach(accounts.filter { $0.snapshot != nil }) { a in
                let top = a.snapshot?.rows.map(\.percent).max() ?? 0
                HStack(spacing: 3) {
                    Text(a.id).foregroundStyle(a.active ? Palette.text : Palette.dim)
                    Text("\(Int(top.rounded()))%")
                        .foregroundStyle(top >= 90 ? Palette.red : top >= 75 ? Palette.amber : Palette.weekly)
                }
                .font(.system(size: 11))
            }
        }
        .padding(.leading, 6)
        .padding(.vertical, 2)
    }
}

struct WidgetView: View {
    @ObservedObject var model: Model
    var interactive = true      // false when rendering to a picture

    var body: some View {
        let now = Date()
        HStack(alignment: model.collapsed ? .center : .top, spacing: 4) {
            Group {
                if model.collapsed {
                    PillView(accounts: model.accounts)
                } else {
                    HStack(alignment: .top, spacing: 4) {
                        if model.accounts.isEmpty {
                            Text("Loading usage…").font(.system(size: 11)).foregroundStyle(Palette.dim).padding(8)
                        }
                        ForEach(model.accounts) { CardView(account: $0, now: now) }
                    }
                }
            }
            .allowsHitTesting(false)    // clicks on the cards fall through to the drag layer

            ControlButtons(model: model)
        }
        .padding(4)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.strip).allowsHitTesting(false))
        .background(interactive ? DragHandle() : nil)
    }
}

// MARK: - Window

final class FloatPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// An invisible layer behind the cards: pressing the mouse on it drags the window,
// a right-click opens the menu (minimize, refresh, quit).
//
// The view moves the window itself, from the pointer's position on the screen. It does not
// use performDrag(with:): that hands the drag to the window server, which can refuse it
// ("Window move completed without beginning"), and then the widget cannot be moved at all.
final class DragHandleView: NSView {
    private var grab: NSPoint?      // where in the window the pointer took hold, from its top right

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let frame = window?.frame else { return }
        let p = NSEvent.mouseLocation
        // Measured from the top right corner, the one fit() keeps in place, so a resize
        // in the middle of a drag does not make the window jump.
        grab = NSPoint(x: frame.maxX - p.x, y: frame.maxY - p.y)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let grab else { return }
        let p = NSEvent.mouseLocation
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: p.x + grab.x - size.width, y: p.y + grab.y - size.height))
    }

    override func mouseUp(with event: NSEvent) {
        guard grab != nil else { return }
        grab = nil
        if let window, !window.frameAutosaveName.isEmpty {
            window.saveFrame(usingName: window.frameAutosaveName)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let toggle = NSMenuItem(title: "Minimize / expand", action: #selector(AppDelegate.toggleCollapsed), keyEquivalent: "")
        toggle.target = NSApp.delegate
        menu.addItem(toggle)
        let refresh = NSMenuItem(title: "Refresh now", action: #selector(AppDelegate.refreshNow), keyEquivalent: "")
        refresh.target = NSApp.delegate
        menu.addItem(refresh)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit CC Manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        return menu
    }
}

struct DragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandleView { DragHandleView() }
    func updateNSView(_ nsView: DragHandleView, context: Context) {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let pollSeconds: TimeInterval = 300

    let model = Model()
    var panel: FloatPanel!
    var host: NSHostingView<WidgetView>!
    var watch: AnyCancellable?
    var timer: Timer?
    var placed = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--once") || args.contains("--snapshot") {
            model.persist = false
            model.collapsed = args.contains("--collapsed")
            Task { @MainActor in
                if args.contains("--demo") { model.loadDemo() } else { await model.refresh() }
                if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
                    let renderer = ImageRenderer(content: WidgetView(model: model, interactive: false))
                    renderer.scale = 2
                    if let tiff = renderer.nsImage?.tiffRepresentation,
                       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: args[i + 1]))
                    }
                }
                print(CardText.plain(model.accounts, now: Date()), terminator: "")
                exit(0)
            }
            return
        }

        host = NSHostingView(rootView: WidgetView(model: model))
        // fit() sizes the window. With the default options AppKit resizes it from the left.
        host.sizingOptions = [.intrinsicContentSize]
        panel = FloatPanel(
            contentRect: NSRect(origin: .zero, size: host.intrinsicContentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // A see-through window lets clicks fall through to whatever is behind it unless
        // this is set explicitly.
        panel.ignoresMouseEvents = false
        panel.level = .floating                       // stays above normal windows
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false     // dragging is done by the DragHandle layer
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        // Default spot: top right of the main screen. Afterwards it remembers where you left it.
        if let screen = NSScreen.main {
            let v = screen.visibleFrame
            let s = host.intrinsicContentSize
            panel.setFrameOrigin(NSPoint(x: v.maxX - s.width - 20, y: v.maxY - s.height - 20))
        }
        panel.setFrameAutosaveName("CCManagerStrip")
        // The saved frame is that of the full strip, but the window is still the small
        // "Loading" size here, and AppKit restores only the position, by the top left corner.
        // fit() grows the window leftwards from its top right corner, so put that corner
        // where the saved frame had it. Otherwise every launch shifts the widget to the left.
        if let saved = UserDefaults.standard.string(forKey: "NSWindow Frame CCManagerStrip") {
            let n = saved.split(separator: " ").prefix(4).compactMap { Double($0) }
            if n.count == 4 {
                let size = panel.frame.size
                panel.setFrameOrigin(NSPoint(x: n[0] + n[2] - size.width, y: n[1] + n[3] - size.height))
            }
        }
        fit()
        panel.orderFrontRegardless()

        watch = model.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.fit() }      // runs after the change has been applied
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNow() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshNow), name: NSWorkspace.didWakeNotification, object: nil)
        refreshNow()
    }

    // Clicking the app's icon (Dock, Finder, Spotlight) while it runs brings the widget
    // forward and expands it if it was minimized.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.collapsed { model.collapsed = false }
        panel?.orderFrontRegardless()
        return false
    }

    @objc func refreshNow() {
        Task { @MainActor in await model.refresh() }
    }

    @objc func toggleCollapsed() {
        model.collapsed.toggle()
    }

    // Resize the window to its content, keeping its top-right corner where it is, so the
    // minimize / expand button stays under the pointer.
    func fit() {
        host.layoutSubtreeIfNeeded()
        let size = host.intrinsicContentSize
        var f = panel.frame
        let top = f.maxY, right = f.maxX
        f.size = size
        f.origin.y = top - size.height
        f.origin.x = right - size.width
        // Once the real cards are in, make sure the strip is fully on a screen.
        if !placed, !model.accounts.isEmpty, let v = (panel.screen ?? NSScreen.main)?.visibleFrame {
            placed = true
            f.origin.x = min(max(f.origin.x, v.minX + 8), v.maxX - size.width - 8)
            f.origin.y = min(max(f.origin.y, v.minY + 8), v.maxY - size.height - 8)
        }
        panel.setFrame(f, display: true)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // no Dock icon
    app.run()
}
