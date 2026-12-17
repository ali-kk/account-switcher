import Darwin
import Foundation

/// A Claude Code session that a usage limit stopped, as needed to continue it.
public struct SessionRef: Equatable, Sendable {
    public var sessionId: String
    public var cwd: String
    /// Brings the session back in the permission mode it had, e.g. `--dangerously-skip-permissions`.
    public var args: [String]
    /// When the limit stopped it.
    public var at: Date?
    /// Claude Code is waiting to continue it by itself at the reset (and no one cancelled that).
    public var waits: Bool

    public init(sessionId: String, cwd: String, args: [String] = [], at: Date? = nil, waits: Bool = false) {
        self.sessionId = sessionId; self.cwd = cwd; self.args = args; self.at = at; self.waits = waits
    }
}

/// A running Claude Code process, from `~/.claude/sessions/<pid>.json`.
public struct LiveSession: Equatable, Sendable {
    public var pid: Int32
    public var sessionId: String
    /// "interactive" or "bg" (a background session run by `claude daemon`).
    public var kind: String?
    /// "cli" for a session started in a terminal; editor extensions use their own names.
    public var entrypoint: String?
    public var startedAt: Date?
}

/// Finds sessions a usage limit stopped, so they can be continued once an account has room.
///
/// A running session keeps the login it started with (Claude Code 2.1.35x cancels its own wait when the
/// login changes), so after a switch it has to be restarted with `claude --resume <id> "continue"`.
/// A stopped session's transcript (`~/.claude/projects/*/<id>.jsonl`) ends, apart from bookkeeping,
/// in an API error flagged `rate_limit` / "You've hit your …" or a "Usage limit reached …" notice.
public enum SessionResume {
    public static var projectsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    }
    public static var liveDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
    }
    /// How much of the end of a transcript is read.
    static let tailBytes = 256 * 1024

    // MARK: Running sessions

    public static func liveSessions(in dir: URL = liveDir, isAlive: (Int32) -> Bool = processExists) -> [LiveSession] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            guard let data = try? Data(contentsOf: url), let v = try? JSONValue.parse(data),
                  let pid = v["pid"]?.int64Value, let id = v["sessionId"]?.stringValue,
                  isAlive(Int32(truncatingIfNeeded: pid)) else { return nil }
            return LiveSession(pid: Int32(truncatingIfNeeded: pid), sessionId: id, kind: v["kind"]?.stringValue,
                               entrypoint: v["entrypoint"]?.stringValue,
                               startedAt: v["startedAt"]?.int64Value.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        }
    }

    /// Session ids of running Claude Code processes.
    public static func liveSessionIDs(in dir: URL = liveDir, isAlive: (Int32) -> Bool = processExists) -> Set<String> {
        Set(liveSessions(in: dir, isAlive: isAlive).map(\.sessionId))
    }

    public static func processExists(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    public static func parentPID(_ pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    // MARK: Transcripts

    /// Sessions whose transcript changed after `since` and that a limit stopped, oldest first.
    public static func stoppedAtLimit(since: Date, projects: URL = projectsDir, live: Set<String>) -> [SessionRef] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        var found: [(Date, SessionRef)] = []
        for dir in dirs {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for url in files where url.pathExtension == "jsonl" {
                let id = url.deletingPathExtension().lastPathComponent
                guard !live.contains(id),
                      let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      m >= since, let ref = limitStopped(transcript: url, id: id) else { continue }
                found.append((m, ref))
            }
        }
        return found.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// The session, when a limit stopped it (looked up by id across all projects).
    public static func limitStopped(sessionId id: String, projects: URL = projectsDir) -> SessionRef? {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let url = dir.appendingPathComponent("\(id).jsonl")
            if FileManager.default.fileExists(atPath: url.path) { return limitStopped(transcript: url, id: id) }
        }
        return nil
    }

    static func limitStopped(transcript url: URL, id: String) -> SessionRef? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0)
        guard let data = try? h.readToEnd() else { return nil }
        return limitStopped(tail: data, id: id)
    }

    /// Pure: the end of a transcript in, the session out when a limit stopped it.
    static func limitStopped(tail: Data, id: String) -> SessionRef? {
        var cwd: String?, mode: String?, verdict: (stopped: Bool, at: Date?, waits: Bool)?, cancelled = false
        for line in tail.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let v = try? JSONValue.parse(Data(line)) else { continue }  // also skips a cut first line
            if cwd == nil { cwd = v["cwd"]?.stringValue }
            if mode == nil, v["type"]?.stringValue == "permission-mode" { mode = v["permissionMode"]?.stringValue }
            if verdict == nil {
                let text = v["content"]?.stringValue ?? ""
                if v["type"]?.stringValue == "system", text.hasPrefix("Automatic continue") { cancelled = true }
                if let stopped = stopped(v) {
                    let at = v["timestamp"]?.stringValue.flatMap(parseISODate)
                    verdict = (stopped, at, !cancelled && text.contains("continue automatically"))
                    if !stopped { return nil }
                }
            }
            if verdict != nil, cwd != nil, mode != nil { break }
        }
        guard let verdict, let cwd, !cwd.isEmpty else { return nil }
        return SessionRef(sessionId: id, cwd: cwd, args: permissionArgs(mode), at: verdict.at, waits: verdict.waits)
    }

    /// true: a limit stopped the conversation here; false: it went on; nil: bookkeeping, look further back.
    static func stopped(_ v: JSONValue) -> Bool? {
        switch v["type"]?.stringValue {
        case "system":
            return v["content"]?.stringValue?.hasPrefix("Usage limit reached") == true ? true : nil
        case "assistant":
            guard v["isApiErrorMessage"] == .bool(true) else { return false }
            if v["error"]?.stringValue == "rate_limit" { return true }
            guard case .array(let parts)? = v["message"]?["content"] else { return false }
            return parts.contains { p in
                let t = p["text"]?.stringValue ?? ""
                return t.hasPrefix("You've hit your") || t.hasPrefix("Usage limit reached")
            }
        case "user":
            return false
        default:
            return nil
        }
    }

    static func permissionArgs(_ mode: String?) -> [String] {
        guard let mode, mode != "default", mode.allSatisfy({ $0.isLetter }) else { return [] }
        return mode == "bypassPermissions" ? ["--dangerously-skip-permissions"] : ["--permission-mode", mode]
    }

    // MARK: Commands

    /// `claude` arguments that continue the session. Rejects ids that are not UUIDs.
    public static func resumeArgs(for s: SessionRef) -> [String]? {
        guard UUID(uuidString: s.sessionId) != nil else { return nil }
        return ["--resume", s.sessionId] + s.args + ["continue"]
    }

    /// A `.command` script that continues one session in Terminal.
    public static func script(for s: SessionRef) -> String? {
        guard let args = resumeArgs(for: s) else { return nil }
        return """
        #!/bin/zsh -l
        cd \(quote(s.cwd)) || exit 1
        claude \(args.map(quote).joined(separator: " "))

        """
    }

    /// Stops a background session and continues it in the background on the current login.
    public static func backgroundCommand(for s: SessionRef) -> String? {
        guard let args = resumeArgs(for: s) else { return nil }
        let short = String(s.sessionId.prefix(8))
        return "cd \(quote(s.cwd)) && claude stop \(short) >/dev/null 2>&1; claude --bg \(args.map(quote).joined(separator: " "))"
    }

    static func quote(_ s: String) -> String {
        let plain = !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./=".contains($0)) }
        return plain ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
