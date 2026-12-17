import AccountCore
import AppKit
import Foundation
import ServiceManagement
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var records: [AccountRecord] = []
    @Published private(set) var activeID: String?
    @Published private(set) var refreshing = false
    @Published private(set) var loadedOnce = false
    @Published private(set) var switchingID: String?
    @Published var message: String?
    @Published var notifyAtLimit: Bool {
        didSet { UserDefaults.standard.set(notifyAtLimit, forKey: "notifyAtLimit") }
    }
    @Published var autoSwitch: Bool {
        didSet { UserDefaults.standard.set(autoSwitch, forKey: "autoSwitch") }
    }
    /// Reopens sessions that stopped at a limit once it resets (works with a single account).
    @Published var resumeAtReset: Bool {
        didSet {
            UserDefaults.standard.set(resumeAtReset, forKey: "resumeAtReset")
            if resumeAtReset, !keepsSessionsGoing { setKeepsSessionsGoing(true) }
        }
    }
    @Published private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled
    /// The account Claude Code goes back to whenever it has usage left.
    @Published private(set) var mainID: String? = UserDefaults.standard.string(forKey: "mainAccountID")
    @Published private(set) var keepsSessionsGoing = ClaudeSettings.keepsSessionsGoing(at: ClaudeSettings.liveURL)

    let manager = AccountManager()
    private var loop: Task<Void, Never>?
    private var notifiedLimit: Set<String> = []
    private let policy = AutoSwitchPolicy()
    private var lastAutoSwitch: Date?
    /// Any switch, manual or automatic. A session started before it still runs on the previous login
    /// (Claude Code keeps the login a session started with). Kept across launches.
    private var lastSwitchAt = UserDefaults.standard.object(forKey: "lastSwitchAt") as? Date ?? .distantPast {
        didSet { UserDefaults.standard.set(lastSwitchAt, forKey: "lastSwitchAt") }
    }
    private var loginProcess: Process?
    private var loginInput: Pipe?

    /// Logins are picked up within this time; usage is fetched less often.
    static let usageInterval: TimeInterval = 180
    /// The active account is the one that hits limits, so it is polled more often.
    static let activeInterval: TimeInterval = 60

    init() {
        UserDefaults.standard.register(defaults: ["notifyAtLimit": true, "autoSwitch": true, "resumeAtReset": true])
        notifyAtLimit = UserDefaults.standard.bool(forKey: "notifyAtLimit")
        autoSwitch = UserDefaults.standard.bool(forKey: "autoSwitch")
        resumeAtReset = UserDefaults.standard.bool(forKey: "resumeAtReset")
    }

    var active: AccountRecord? { records.first { $0.id == activeID } }

    func start() {
        enableLoginItemOnFirstRun()
        if resumeAtReset, !keepsSessionsGoing { setKeepsSessionsGoing(true) }
        if resumeAtReset {
            do { try ShellHook.install() } catch { Diag.log("could not install the claude shell function: \(error)") }
        }
        guard loop == nil else { return }
        loop = Task { [weak self] in
            var lastUsage = Date.distantPast
            var lastActive = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                if Date().timeIntervalSince(lastUsage) >= Self.usageInterval {
                    await self.refresh()
                    lastUsage = Date()
                    lastActive = Date()
                } else {
                    _ = try? await self.manager.syncActive()
                    // Close to the limit: check the active account every sync so the switch is quick.
                    if let id = await self.manager.activeID, self.policy.needsCloseWatch(self.records.first { $0.id == id }) {
                        await self.manager.refresh(id: id)
                    }
                    if Date().timeIntervalSince(lastActive) >= Self.activeInterval, let id = await self.manager.activeID {
                        await self.manager.refresh(id: id)
                        lastActive = Date()
                    }
                    // The main account's limit should have reset: check it so we go back promptly.
                    let main = self.records.first { $0.id == self.mainID }
                    if let main, self.policy.mainMayBeBack(main: main, activeID: self.activeID, now: Date()) {
                        await self.manager.refresh(id: main.id)
                    }
                    if let a = self.active, self.policy.activeMayBeBack(a, now: Date()) {
                        await self.manager.refresh(id: a.id)
                    }
                    await self.pull()
                    self.checkLimit()
                }
                // Normally every 30 s; shortened so a reset is noticed within seconds.
                let delay = self.policy.nextDelay(active: self.active, now: Date(), base: 30)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        await manager.refreshAll()
        await pull()
        loadedOnce = true
        refreshing = false
        checkLimit()
    }

    /// Opening the menu shows fresh numbers when the last fetch is more than a minute old.
    func menuOpened() {
        let stale = records.contains { ($0.usageFetchedAt.map { Date().timeIntervalSince($0) > 60 }) ?? true }
        if stale || records.isEmpty { Task { await refresh() } }
    }

    func switchTo(_ id: String) async {
        guard switchingID == nil, id != activeID else { return }
        switchingID = id
        defer { switchingID = nil }
        do {
            try await manager.switchTo(id)
            lastSwitchAt = Date()
            Diag.log("switched to \(records.first { $0.id == id }?.title ?? id)")
            verifySwitch(id)
            await manager.refresh(id: id)
            await pull()
            let name = active?.title ?? "the account"
            message = resumeAtReset
                ? "Switched to \(name). Sessions stopped at the limit continue on it."
                : "Switched to \(name). New Claude Code sessions use it; restart open ones."
        } catch {
            await pull()
            message = error.localizedDescription
        }
        checkLimit()
    }

    private var sessionScan: (at: Date, found: Bool) = (.distantPast, false)
    private var lastLogged: [String: Date] = [:]

    /// True when a session running on the active login hit a limit in the last 30 minutes. Sessions started
    /// before the last switch run on the previous login, so their limits say nothing about this one.
    /// Scanned at most once a minute.
    private func sessionReportsLimit() -> Bool {
        if Date().timeIntervalSince(sessionScan.at) < 60 { return sessionScan.found }
        let recent = Date().addingTimeInterval(-30 * 60)
        let found = SessionResume.liveSessions().contains { s in
            guard let start = s.startedAt, start > lastSwitchAt,
                  let at = SessionResume.limitStopped(sessionId: s.sessionId)?.at else { return false }
            return at > start && at > recent
        }
        sessionScan = (Date(), found)
        return found
    }

    /// Diagnostics line, at most once per 10 minutes per message.
    private func logOnce(_ line: String) {
        if let t = lastLogged[line], Date().timeIntervalSince(t) < 600 { return }
        lastLogged[line] = Date()
        Diag.log(line)
    }

    /// A running session can write its old login back to the keychain right after a switch (it renews
    /// its token from memory). Check twice; if the switch was undone, apply it once more.
    private func verifySwitch(_ id: String) {
        Task {
            for (n, wait) in [20, 60].enumerated() {
                try? await Task.sleep(for: .seconds(wait))
                _ = try? await manager.syncActive()
                await pull()
                guard activeID != id, lastSwitchAt.timeIntervalSinceNow > -180 else { continue }
                Diag.log("switch to \(id) was undone (keychain holds \(activeID ?? "nothing")); applying again")
                guard n == 0, switchingID == nil else { return }
                try? await manager.switchTo(id)
                await pull()
            }
        }
    }

    func setMain(_ id: String?) {
        mainID = id
        UserDefaults.standard.set(id, forKey: "mainAccountID")
        checkLimit()
    }

    func setKeepsSessionsGoing(_ on: Bool) {
        do { try ClaudeSettings.setKeepSessionsGoing(on, at: ClaudeSettings.liveURL) }
        catch { message = "Could not update Claude Code settings: \(error.localizedDescription)" }
        keepsSessionsGoing = ClaudeSettings.keepsSessionsGoing(at: ClaudeSettings.liveURL)
    }

    func remove(_ id: String) {
        if id == mainID { setMain(nil) }
        Task {
            do { try await manager.remove(id) } catch { message = error.localizedDescription }
            await pull()
        }
    }

    /// Saves the current login, then runs `claude auth login` in the background (no Terminal): it
    /// opens the browser and catches the sign-in on a local port. Gives up after 5 minutes.
    func addAccount() {
        guard loginProcess == nil else { message = "Sign-in is already open in your browser."; return }
        Task {
            _ = try? await manager.syncActive()
            await pull()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // A Finder-launched app gets no ~/.zshrc, where ~/.local/bin (Claude Code's install dir) is
            // usually put on PATH: add the usual install dirs so `claude` is found.
            p.arguments = ["-lc", "export PATH=\"$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$PATH\"; exec claude auth login"]
            let input = Pipe() // kept open and never written, so the paste-code prompt just waits
            p.standardInput = input
            let output = Pipe()
            p.standardOutput = output
            p.standardError = output
            p.terminationHandler = { [weak self] proc in
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                Task { @MainActor in await self?.loginFinished(status: proc.terminationStatus, output: text) }
            }
            do {
                try p.run()
                loginProcess = p
                loginInput = input
                message = "Finish signing in in your browser. The account shows up here when done."
                Task { [weak p] in
                    try? await Task.sleep(for: .seconds(300))
                    if let p, p.isRunning { p.terminate() }
                }
            } catch {
                message = "Could not start sign-in: \(error.localizedDescription)"
            }
        }
    }

    private func loginFinished(status: Int32, output: String) async {
        loginProcess = nil
        loginInput = nil
        _ = try? await manager.syncActive()
        await refresh()
        // Last line the CLI printed says why it failed (no tokens are printed by `claude auth login`).
        let reason = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("http") && !$0.hasPrefix("Paste code") } ?? ""
        if status != 0 { Diag.log("claude auth login exited \(status): \(reason)") }
        message = status == 0 ? "Signed in." : "Sign-in did not finish\(reason.isEmpty ? "" : ": \(reason)"). Try Add Account again."
    }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            message = "Login item: \(error.localizedDescription)"
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Private

    private func pull() async {
        let s = await manager.snapshot()
        records = s.records.sorted { ($0.email ?? $0.id) < ($1.email ?? $1.id) }
        activeID = s.activeID
    }

    private func enableLoginItemOnFirstRun() {
        let key = "loginItemConfigured"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        setOpensAtLogin(true)
    }

    /// Puts Claude Code on the right account (main when it has room, otherwise the least-used
    /// one with room) when automatic switching is on; otherwise notifies once per limit hit.
    private func checkLimit() {
        guard let a = active else { return }
        // A session that got "You've hit your … limit" is proof even when the usage numbers are stale
        // (for example the active login was expired and could not be queried).
        let reported = a.usage?.isLimited != true && sessionReportsLimit()
        trackSessions(a, reported: reported)
        if a.usage?.isLimited != true, !reported { notifiedLimit.remove(a.id) }
        if reported { logOnce("\(a.title): a session reports the limit while usage shows \(a.usage.map { "\(Int($0.pressure))%" } ?? "unknown")") }
        Task {
            if autoSwitch, switchingID == nil,
               let target = policy.target(active: a, accounts: records, mainID: mainID, lastSwitch: lastAutoSwitch, now: Date(), assumeLimited: reported) {
                lastAutoSwitch = Date()
                Diag.log("auto switch \(a.title) -> \(target.title) (limited: \(a.usage?.isLimited == true), reported: \(reported))")
                await switchTo(target.id)
                if activeID == target.id {
                    let why = a.usage?.isLimited == true || reported ? "\(a.title) hit its limit" : "\(target.title) is your main account and has usage again"
                    message = "\(why); switched to \(target.title)."
                    if notifyAtLimit { Notifier.switched(from: a, to: target, reason: why, sessionsContinue: resumeAtReset) }
                    return
                }
            }
            if a.usage?.isLimited == true || reported, autoSwitch, switchingID == nil {
                logOnce("\(a.title) is limited, no switch: " + (lastAutoSwitch.map { Date().timeIntervalSince($0) < policy.cooldown ? "cooldown" : "no account with room" } ?? "no account with room"))
            }
            guard a.usage?.isLimited == true || reported, notifyAtLimit, !notifiedLimit.contains(a.id) else { return }
            notifiedLimit.insert(a.id)
            Notifier.limitReached(account: a, alternative: await manager.bestAlternative(to: a.id))
        }
    }

    /// Notes when the active account first hits a limit. Once the active account has room again (a switch or
    /// the reset), continues the sessions the limit stopped. Survives an app restart (kept in UserDefaults).
    private func trackSessions(_ a: AccountRecord, reported: Bool) {
        guard resumeAtReset, let usage = a.usage else { return }
        let key = "limitSeenAt"
        let seen = UserDefaults.standard.object(forKey: key) as? Date
        if usage.isLimited || reported {
            if seen == nil { UserDefaults.standard.set(Date(), forKey: key) }
        } else if let seen {
            UserDefaults.standard.removeObject(forKey: key)
            // Sessions stop a little before the app notices the limit, hence the margin.
            continueStopped(since: seen.addingTimeInterval(-20 * 60), on: a.title)
        }
    }

    /// Continues every session a limit stopped since `since`:
    /// - running in a terminal: restarted on the current login, in place when its shell has the `claude`
    ///   function (ShellHook), otherwise stopped and reopened in Terminal;
    /// - running in the background: `claude stop`, then `claude --bg --resume`;
    /// - closed: reopened in Terminal.
    /// A running session that Claude Code itself will continue at the reset, on the login it already has,
    /// is left to do so.
    private func continueStopped(since: Date, on account: String) {
        let live = SessionResume.liveSessions()
        let closed = SessionResume.stoppedAtLimit(since: since, live: Set(live.map(\.sessionId)))
        let running: [(LiveSession, SessionRef)] = live.compactMap { s in
            guard s.entrypoint == nil || s.entrypoint == "cli",
                  let ref = SessionResume.limitStopped(sessionId: s.sessionId), (ref.at ?? .distantPast) >= since,
                  (s.startedAt ?? .distantPast) < lastSwitchAt || !ref.waits else { return nil }
            return (s, ref)
        }
        let n = running.count + closed.count
        guard n > 0 else { return }
        Diag.log("continuing \(n) session(s) on \(account): \(running.count) running, \(closed.count) closed")
        message = "Continuing \(n) session\(n == 1 ? "" : "s") stopped at the limit on \(account)."
        if notifyAtLimit { Notifier.resumed(count: n, account: account) }
        // A moment apart, so a big batch does not choke Terminal or the daemon.
        Task {
            for (s, ref) in running {
                await Self.restart(s, ref)
                try? await Task.sleep(for: .milliseconds(600))
            }
            for ref in closed {
                Self.reopen(ref)
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    private static func restart(_ s: LiveSession, _ ref: SessionRef) async {
        if s.kind == "bg" {
            if let cmd = SessionResume.backgroundCommand(for: ref) { runInShell(cmd) }
            return
        }
        guard let args = SessionResume.resumeArgs(for: ref) else { return }
        let inPlace = SessionResume.parentPID(s.pid).map { ShellHook.handOver(args: args, shellPID: $0) } ?? false
        kill(s.pid, SIGTERM)
        if inPlace { return }
        for _ in 0..<20 where SessionResume.processExists(s.pid) { try? await Task.sleep(for: .milliseconds(500)) }
        reopen(ref)
    }

    /// Runs a command with Claude Code's usual install dirs on PATH (a Finder-launched app has no ~/.zshrc).
    private static func runInShell(_ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "export PATH=\"$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$PATH\"; " + command]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { Diag.log("could not run claude: \(error.localizedDescription)") }
    }

    private static func reopen(_ s: SessionRef) {
        guard let script = SessionResume.script(for: s) else { return }
        let dir = ManagerPaths.live.store.deletingLastPathComponent().appendingPathComponent("resume")
        let url = dir.appendingPathComponent("\(s.sessionId).command")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            NSWorkspace.shared.open(url)
        } catch {}
    }
}

enum Notifier {
    static let category = "LIMIT_REACHED"
    static let switchAction = "SWITCH"

    static func setUp(delegate: UNUserNotificationCenterDelegate) {
        let c = UNUserNotificationCenter.current()
        c.delegate = delegate
        let action = UNNotificationAction(identifier: switchAction, title: "Switch", options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: category, actions: [action], intentIdentifiers: [])])
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func switched(from: AccountRecord, to: AccountRecord, reason: String, sessionsContinue: Bool) {
        let content = UNMutableNotificationContent()
        content.title = "Switched to \(to.title)"
        content.body = reason + (sessionsContinue
            ? ". Sessions stopped at the limit continue on it."
            : ". New Claude Code sessions use it; restart open ones.")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "switched-\(to.id)", content: content, trigger: nil))
    }

    static func resumed(count: Int, account: String) {
        let content = UNMutableNotificationContent()
        content.title = "Continuing Claude sessions"
        content.body = "\(count) session\(count == 1 ? "" : "s") stopped at the limit continue on \(account)."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "resumed", content: content, trigger: nil))
    }

    static func limitReached(account: AccountRecord, alternative: AccountRecord?) {
        let content = UNMutableNotificationContent()
        content.title = "\(account.title) reached its Claude limit"
        var body = ""
        if let reset = account.usage?.limitResetsAt {
            body = "Resets \(reset.formatted(date: .omitted, time: .shortened))."
        }
        if let alt = alternative {
            body += (body.isEmpty ? "" : " ") + "Switch to \(alt.title) (\(Int(alt.usage?.pressure ?? 0))% used)?"
            content.categoryIdentifier = category
            content.userInfo = ["target": alt.id]
        } else {
            body += (body.isEmpty ? "" : " ") + "No other account has room right now."
        }
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "limit-\(account.id)", content: content, trigger: nil))
    }
}
