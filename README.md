# Claude Accounts

A menu bar app for this Mac that keeps several Claude Code logins and switches between them.

- Lists every Claude account you have signed in to, with plan (Pro, Max 5x, Max 20x, …), subscription
  status, organisation, extra usage, and the 5-hour and weekly usage with reset times. The menu bar
  shows the active account's 5-hour usage.
- **Switch** points Claude Code at another account. New sessions use it at once. A running session keeps
  the login it started with (Claude Code 2.1.35x), so sessions the limit stopped are restarted on the new
  account (see **Continue stopped sessions**).
- **Add Account…** runs `claude auth login` in the background (no Terminal window): the browser opens, and the sign-in is caught on a local port. The account you were on stays saved, and the new
  one appears in the list within 30 seconds.
- **Main account** (star): Claude Code uses it whenever it has usage left. When the active account hits
  a limit the app switches to the least-used account with room, and goes back to the main account as
  soon as its limit resets. (Settings → Switch automatically; 3-minute cooldown between switches.)
- **Keep sessions going** sets `autoContinueAtUsageLimit` in `~/.claude/settings.json`: a session that hits
  a limit waits and continues by itself at the reset, on its own login. Claude Code cancels that wait when
  the login changes, the session exits or it moves to the background.
- **Continue stopped sessions** (Settings, on by default; works with a single account): once the active
  account has room again, after a switch or at the reset, the app continues every session the limit stopped
  with `claude --resume <id> continue`, in the permission mode it had:
  - a session running in a terminal is stopped and started again **in the same terminal tab** (VS Code too),
    through a small zsh `claude` function the app adds to `~/.zshrc`
    (`~/Library/Application Support/ClaudeAccountBar/claude-restart.zsh`). Shells opened before that have
    no function: their session is stopped and reopened in a Terminal window instead;
  - a background session (`claude agents`) is stopped and continued with `claude --bg --resume`;
  - a session you had closed is reopened in Terminal.

  At a reset with no switch, a running session that Claude Code is already waiting to continue is left to it.
  A session counts as stopped when its transcript (`~/.claude/projects/*/<id>.jsonl`) ends, apart from
  bookkeeping, in a `rate_limit` API error / "You've hit your …" or a "Usage limit reached …" notice.
  Sessions started in an editor extension are left alone.
- Notifications when the app switches, or when nothing has room left.
- Opens at login (Login Items, via `SMAppService`); turn it off in the menu.

## Troubleshooting

`~/Library/Logs/ClaudeAccountBar.log` records (no tokens) every switch, every batch of sessions continued, every "limited but no switch"
(cooldown / no account with room), a session on the active login reporting a limit while the usage numbers disagree, an expired
active login that could not be queried, a keychain call that timed out, and a switch that a running session
undid. Read it first when the app does not switch.

## How it works

Claude Code keeps its login in the keychain item `Claude Code-credentials` (`claudeAiOauth`, next to the
MCP server logins in `mcpOAuth`) and the account details in `oauthAccount` in `~/.claude.json`.

- Every 30 s the app reads that login and saves a copy, with any tokens Claude Code renewed, in its own
  keychain items (`ClaudeAccountBar`, one per account uuid). An unknown login is identified with
  `/api/oauth/profile`; if that fails it is not filed under a guess.
- A switch first saves the outgoing login, then replaces only `claudeAiOauth` (MCP logins untouched) and
  only `oauthAccount` in `~/.claude.json` (temp file + rename, mode 600). An expired saved login is renewed
  first; a dead one marks the account "Signed out" and leaves Claude Code as it was.
- Usage comes from `/api/oauth/usage`, the endpoint behind `/usage`, every 3 minutes and when the menu opens.
- The app never renews the active account's tokens itself: that would rotate the refresh token out from
  under running sessions. Saved, inactive logins are renewed when needed.
- Keychain access goes through `/usr/bin/security`, as Claude Code does it, so neither app gets keychain
  prompts and a rebuilt app keeps working. Account details (no tokens) are in
  `~/Library/Application Support/ClaudeAccountBar/accounts.json`.


## Build, test, install

```sh
swift test                  # core logic tests (fake keychain and API)
"$HOME/Applications/Claude Accounts.app/Contents/MacOS/ClaudeAccountBar" --snapshot <dir>   # light.png/dark.png of the menu
scripts/build-app.sh        # build, sign ad hoc, install in ~/Applications and start
```

On this shared Mac run builds through `~/project/orbital-webapp/scripts/memguard.sh --run 2 -- …`.
