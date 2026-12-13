# Changelog

All notable changes to Control Tower will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.2.11] - 2026-12-13

### Fixed
- Control Tower updates itself. Earlier builds shipped without an update feed,
  so the updater never started and never looked for new versions. The app now
  checks the latest GitHub release (after asking once) and installs updates in
  place. Copies on 1.2.10 or earlier need one manual upgrade to get here

## [1.2.10] - 2026-12-09

### Fixed
- Antigravity usage loads when its server only offers a plain http port.
  Control Tower spoke https to that port and gave up after the secure
  connection failed. Each port is now used with the scheme it serves, and on
  older Antigravity versions the scheme that answered the first check is kept
  for the usage requests

## [1.2.9] - 2026-12-09

### Fixed
- Token counts keep updating during long Claude Code sessions. Each write to a
  session restarted a 2 second wait, so while a session kept writing the counts
  only moved on the regular refresh timer. They now update at least every 5
  seconds while writes continue, and 2 seconds after they stop

## [1.2.8] - 2026-12-09

### Fixed
- Gemini keeps working after its one-hour sign-in expires. Control Tower renews
  the access token itself (in memory, using the installed Gemini CLI's sign-in
  client) instead of asking you to run `gemini` again. The CLI's own files are
  not changed
- Codex keeps working when Codex has not been opened for a while. When the
  ChatGPT login has expired or is rejected, Control Tower asks Codex to renew
  it, so Codex rotates and saves the login itself
- When a login cannot be renewed, the error says what to do ("Open Codex to
  sign in again", "Run gemini in Terminal to sign in again")

## [1.2.7] - 2026-12-09

### Fixed
- After `brew upgrade` the app kept running the old version, so Settings showed
  the old version number until it was quit. The popover and Settings > About
  now notice a newer build on disk and offer a Restart button. About also shows
  the build number

### Removed
- Unused screens left over from earlier designs (the old dashboard, the old
  popover, two chart views and several cards nothing displayed). No visible
  change

## [1.2.6] - 2026-12-09

### Fixed
- Claude usage right after midnight lands on the right day in half-hour and
  quarter-hour timezones (India, Nepal, parts of Australia, Newfoundland).
  Usage was stored in UTC hour slots, so the first 30 minutes after midnight
  counted toward the previous day and hourly charts were shifted; it is now
  stored by the minute. Existing history is re-indexed once on first launch
- Transcript timestamps with a numeric offset (+05:30) are converted instead
  of being read as UTC

## [1.2.5] - 2026-12-09

### Fixed
- Old readings no longer pass for live ones. When a refresh fails or a reading
  is older than expected, cards and the menu bar say "Out of date" with its
  age, numbers are dimmed, and the detail view explains why
- A limit whose reset time has passed no longer counts toward current usage or
  the overall status; it shows "Reset since this reading" until new data comes
- Settings shows "Out of date" instead of "Connected" for providers whose last
  refresh failed
- "Updated ..." only moves when at least one provider actually refreshed

## [1.2.4] - 2026-12-09

### Fixed
- Copilot shows your real plan and monthly quotas (premium requests, chat,
  completions) from GitHub instead of "Unlimited 0%" for anyone signed in to
  the GitHub CLI; accounts without Copilot are told so
- Gemini and Antigravity no longer show 0% when they report no limits, so an
  unmeasured provider can't make the overall status read "Healthy"
- Providers that are connected but report no limits show their plan and
  "No limits reported" instead of "Setup required" or 0%
- The "providers active" count only counts enabled providers

## [1.2.3] - 2026-12-09

### Fixed
- Usage notifications now work. Control Tower alerts at 80, 90 and 95% of a
  limit, when a limit is used up, and when a used-up limit resets, each at
  most once per reset window and only for the highest threshold crossed
- The weekly summary now arrives once a week from Monday 9:00 with the last
  7 days of Claude and Codex tokens and estimated cost
- Clicking a notification opens the dashboard

### Changed
- Replaced the "Respect Do Not Disturb" switch, which had no effect, with a
  note that macOS Focus decides when alerts appear, a Send Test Notification
  button and a shortcut to Notification settings

## [1.2.2] - 2026-12-09

### Fixed
- Token history no longer shrinks to about 30 days. Claude Code deletes
  transcripts after 30 days, and Control Tower used to delete their usage
  with them; it now keeps it, and messages copied into resumed sessions stay
  counted exactly once
- A Codex session file that disappears no longer makes Control Tower re-read
  every other session

## [1.2.1] - 2026-12-09

### Fixed
- Closing the Settings window no longer quits the app and removes the menu
  bar icon; it only hides the window, and Quit is the only way to stop the app
- Settings no longer opens by itself at launch
- Cmd+C, Cmd+V, Cmd+W and the other standard shortcuts work in Settings

## [1.2.0] - 2026-12-09

### Fixed
- No more keychain password prompts from background refreshes. Control Tower
  reads keychain items silently and only lets macOS ask when you click Refresh;
  choose Always Allow once and it stays allowed
- Disabled providers are no longer fetched, so they cannot touch your keychain
- Cursor only asks for a browser's cookie key when that browser is actually
  signed in to cursor.com, keeps the session in memory, and reads every
  browser profile with correct cookie decryption
- Claude usage works again through the Claude CLI: the folder-trust screen is
  answered "Yes" instead of "No, exit", first-run screens are handled before
  `/usage` is typed, and the new usage panel (no session line, per-model weeks
  such as Fable) parses correctly
- Claude OAuth usage tolerates new or reshaped fields and picks up any
  per-model weekly window
- Antigravity 2.x is detected again: it renamed its local server and no longer
  shows its token on the command line, so Control Tower now reads the daemon
  file Antigravity writes, and groups models by family (Gemini 4 Neon, Claude
  Opus 5.5, ...) instead of looking for Gemini Pro/Flash
- Hung CLI commands now time out instead of blocking every later refresh
- Usage history is saved (every insert used to fail on a column-name mismatch)
- The app no longer gets quit by macOS automatic termination
- Settings opens again on macOS 14+, every setting is saved, and Launch at
  Login actually registers the login item
- Sparkle only starts when an appcast is configured, avoiding an error alert
- The build script supports `--build-only`, picks Xcode's toolchain when the
  Command Line Tools are selected, and signs with your Developer ID

### Added
- After a usage limit resets, its bar shows how much of the previous window
  you used ("Last window peaked at 62% · reset 4:10 AM"), so a fresh 5-hour
  window no longer looks like your usage was not counted
- `ct status` shows when each limit resets

### Changed
- `ct status --no-prompt` never shows a keychain dialog (for scripts)
- License: Functional Source License 1.1, MIT Future License (FSL-1.1-MIT)
  from this version on; versions up to 1.1.0 remain MIT

## [1.0.1] - 2026-06-10

### Added
- The `ct` CLI now ships in the release archive and is installed to your
  PATH by the Homebrew cask

### Fixed
- Removed a stale formula from the Homebrew tap that shadowed the cask and
  broke `brew install` when the `--cask` flag was omitted

## [1.0.0] - 2026-06-10

First stable release.

### Added
- Activity heatmap: six months of daily usage at a glance, GitHub-style
- Day drill-down: click any day for totals, hour-of-day distribution, and
  per-model / per-app / per-project breakdowns
- Codex incremental token ledger with model-aware pricing and a
  `ct tokens codex` CLI command

### Changed
- The dashboard stays open while you explore; dismiss it from the menu bar
  icon, with Esc, or via explicit actions — it no longer closes when you
  click elsewhere
- Token history window widened to six months (one-time re-index on first
  launch)

### Fixed
- Codex usage was severely overcounted (cumulative session totals were
  summed per update, and cached/reasoning tokens were double-added);
  counts now derive from per-turn deltas

## [1.0.0-beta.3] - 2026-06-10

### Added
- Token ledger: precise Claude token and cost tracking across every app that
  writes transcripts — Claude Code CLI/IDE, Claude Desktop, and Cowork
- Per-app usage attribution (Claude Code vs Desktop/Cowork) and per-project
  rollups in the dashboard
- Live 5-hour rate-limit block card with burn rate, cost pace, and reset
  countdown; token counts update in real time while sessions run
- `ct tokens` CLI command for token/cost summaries in the terminal
- Tiered prompt-cache pricing (5-minute vs 1-hour TTL cache writes)

### Changed
- Transcript scanning is now incremental (per-file cursors with global
  message deduplication in SQLite); steady-state refreshes take milliseconds
  instead of re-reading every session file
- Updated model pricing (Opus 4.5+, Haiku 4.5) and added current-generation
  models; costs are computed at query time so corrections apply to history

### Fixed
- Menu bar icon no longer re-reads its image from disk every second; updates
  are driven by data changes
- Popover is reused across opens and global event monitors are cleaned up
- Refresh timer now rebuilds when the interval setting changes
- Builds restored on Swift 6.2 toolchains (swift-log 1.13.2)

## [1.0.0-beta.1] - 2026-02-17

### Added
- Initial beta release
- Support for 6 AI coding assistant providers:
  - **Claude**: OAuth and CLI authentication, session/weekly/opus limits
  - **Codex**: OAuth authentication via auth.json
  - **Cursor**: Browser cookie import from multiple browsers
  - **Gemini**: OAuth and API key authentication, Pro/Flash model quotas
  - **Copilot**: GitHub CLI authentication
  - **Antigravity**: Local process detection, multi-model quotas
- Menu bar application with quick status overview
- CLI tool (`ct`) for terminal usage
- Notification system with configurable thresholds (80%, 90%, 95%, 100%)
- Quiet hours support
- Multi-account support for Claude, Codex, Gemini, Copilot
- Usage analytics and history tracking
- Cost estimation for token-based providers
- Auto-refresh with configurable intervals
- Sparkle for auto-updates

### Technical
- Built with Swift 6, SwiftUI, and Swift Charts
- GRDB for local analytics storage
- Cross-platform core library (ControlTowerCore)
- Comprehensive test suite (44 tests)

### Known Issues
- CLI `ct status` may hang on some network configurations
- Token refresh for Gemini requires re-running `gemini` CLI

## [Unreleased]

### Planned
- Linux support (CLI only)
- Windows support
- Additional providers
- Webhook integrations
- Team/organization dashboards
