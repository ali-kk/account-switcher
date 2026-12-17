import Foundation

/// A zsh `claude` function that lets the app restart a session in the terminal it runs in.
///
/// The function marks its shell (`restart/<shell pid>.on`) while Claude Code runs. To move a session to
/// the new account the app writes the next `claude` arguments to `restart/<shell pid>`, one per line, and
/// stops the session; the function then runs `claude` again with them, in the same terminal tab.
public enum ShellHook {
    public static var supportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeAccountBar")
    }
    public static var restartDir: URL { supportDir.appendingPathComponent("restart") }
    public static var scriptURL: URL { supportDir.appendingPathComponent("claude-restart.zsh") }
    public static var zshrc: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc") }

    public static let script = #"""
    # Written by Claude Accounts; rewritten on every launch, so edits are lost.
    # Lets the app restart a Claude Code session in this terminal after it switches accounts.
    claude() {
      local dir="$HOME/Library/Application Support/ClaudeAccountBar/restart" rc
      mkdir -p "$dir" && : >| "$dir/$$.on"
      command claude "$@"; rc=$?
      while [[ -f "$dir/$$" ]]; do
        local -a next=("${(@f)$(<"$dir/$$")}")
        rm -f "$dir/$$"
        print -P "%F{173}Claude Accounts: continuing on the new account%f"
        command claude "${next[@]}"; rc=$?
      done
      rm -f "$dir/$$.on"
      return $rc
    }

    """#

    static let marker = "claude-restart.zsh"
    static let sourceLine = #"[[ -r "$HOME/Library/Application Support/ClaudeAccountBar/claude-restart.zsh" ]] && source "$HOME/Library/Application Support/ClaudeAccountBar/claude-restart.zsh""#

    /// Writes the function and sources it from `~/.zshrc` (added once, at the end). New shells get it.
    public static func install(script url: URL = scriptURL, zshrc: URL = zshrc) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try script.write(to: url, atomically: true, encoding: .utf8)
        }
        let rc = (try? String(contentsOf: zshrc, encoding: .utf8)) ?? ""
        guard !rc.contains(marker) else { return }
        let add = (rc.isEmpty || rc.hasSuffix("\n") ? "" : "\n")
            + "\n# Claude Accounts: continue Claude Code sessions in place after an account switch\n" + sourceLine + "\n"
        if FileManager.default.fileExists(atPath: zshrc.path) {
            let h = try FileHandle(forWritingTo: zshrc)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: Data(add.utf8))
        } else {
            try add.write(to: zshrc, atomically: true, encoding: .utf8)
        }
    }

    /// Hands the next `claude` arguments to the session's shell when that shell runs the function.
    /// False when it does not (an older shell, or Claude Code started some other way).
    public static func handOver(args: [String], shellPID: Int32, dir: URL = restartDir) -> Bool {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(shellPID).on").path),
              !args.contains(where: { $0.contains("\n") }) else { return false }
        return (try? args.joined(separator: "\n").write(to: dir.appendingPathComponent("\(shellPID)"), atomically: true, encoding: .utf8)) != nil
    }
}
