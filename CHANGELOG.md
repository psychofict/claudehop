# Changelog

All notable changes to this project are documented here.
This project follows [semantic versioning](https://semver.org/).

## [Unreleased]

### Fixed

- **`hop use`, `hop next` and autohop no longer hop into a login the server has refused.** When a
  renewal comes back "refresh token not found or invalid", the profile now remembers it (tied to
  that refresh token, so a real re-login clears it). `use` stops before touching the live login,
  `next` leaves the account out, `list` shows `login dead` with the fix, and `doctor` reports an
  error. Before, `use` printed "using the saved token" and swapped every open session onto an
  account that could not work, and a timer that hopped for you swapped back, again and again.
- **`hop add` and `hop save` no longer put a different account under a name that already has one.**
  The browser signs in whichever account it has open, so renewing `work` while signed in to another
  account saved that account as `work`, with `--yes` or without, and its usage then showed under the
  wrong name. The name now keeps its account; the login that arrived is saved under the account it
  belongs to (or a name of its own) and the message names both addresses. `hop rm <name>` first
  gives a name to another account on purpose.

## [2.1.0] — 2026-11-11

A line-by-line audit of the tool, with each bug reproduced against 2.0.0 before it was fixed.
The commands, flags, saved files and JSON output are the same as in 2.0.0. Two things behave
differently, and they come first.

### Changed

- **A command that asks a question no longer answers "yes" when there is no terminal.** `rm`, and
  `save` or `add` over a name that already exists, ask before they go ahead. With nobody to ask
  (a script, a cron job, a pipe), 2.0.0 took that as a yes and went ahead. They now say that
  they were not asked and change nothing; pass `--yes` to go ahead. A script that relied on the
  old behaviour needs `--yes`. `use`, `renew`, `usage` and `next` never asked, so they are
  unchanged.
- **`hop next` now does what the documentation said.** Within ten points of the login with the
  most room it prefers the window that resets soonest, but 2.0.0 compared in steps of ten (18%
  and 22% fell in different steps, so the reset time was ignored). It also leaves out a login
  that is open in a `hop run` session, which `hop use` refuses anyway, and it no longer asks the
  usage endpoint again about a login whose reading is under five minutes old, which is how a
  login earns a refusal.

### Fixed

Logins that could be lost or signed out:

- **A login nobody had saved could overwrite another account.** Before a hop, claudehop saves a
  live login that no profile owns under the name made from its email. If another account already
  had that name, its login was replaced and the only copy of the stranger's was gone with it. The
  name is now reused only for the same account (`accountUuid`); otherwise the login is saved as
  `name-2`, `name-3` and so on.
- **A saved login is only replaced by a later one.** A renewal cut off between its two writes
  leaves the profile newer than the live copy, and the next hop wrote the older, already retired
  refresh token over it. `use`, `sync` and the save before a hop now compare expiry first.
- **`hop use` after a `hop run` session that died without saving** left the newer login in the run
  home and hopped with the profile's older one. It now saves the home's login back first, unless
  a session of that account is still open.
- **Ctrl-C or a hangup in the middle of a renewal or a hop could lose the new login.** The signal is
  now held until the new refresh token is on disk, then delivered.
- **A saved login that will not parse is kept.** It is moved to `<name>.json.bak` (mode 600) before a
  good login is written in its place, instead of being overwritten.
- **`renew`, `doctor --fix`, `doctor --verify` and `run` trusted a stale `active` pointer.** `use` already
  asked the API whose login is live before writing it under the pointer's name; these now do too,
  so a login someone signed in with by hand is no longer renewed into another account's profile.
- **Two saved logins holding the same token** no longer confuse the pointer, and a login with an
  empty token no longer matches every profile that cannot be read.
- **`rename` left the old name in the `next` list and the usage cache**, so the login dropped out
  of `hop next` and lost the saved server refusal that told the next read to wait.

Locks and waiting:

- **`add` and `use` looked the live login up on the network while holding Claude Code's refresh
  lock**, which Claude Code then waits behind. The lookup is now done first.
- **`claudehop -y run NAME`** held claudehop's lock around the whole session and then waited for the
  lock it already held. A bare `hop --verify` with no terminal now takes the lock, like
  `hop list --verify`, because it writes what it learns back.
- **A lock directory left held when the second of Claude Code's two directories could not be
  made**, and a lock file that is a link, now give a plain message instead of a traceback or a
  stuck lock. A keychain read that times out on macOS ends with a message.

Input that is not what was expected:

- **`rm ../x`, `use ../x` and `run ../x`** reached outside the accounts folder (`rm ../outside` deleted
  `~/.claude/outside.json`). Names are checked wherever they become a path.
- **Tab completion ran a command written into a file name.** A file called `x$(...).json` in `accounts/`
  was run by `compgen` when you pressed Tab. The shell glue and `shell-init` now skip any name with
  an unusual character.
- **Valid JSON of the wrong shape** (`null`, a list, a null `claudeAiOauth`, a null account or
  organization in a profile reply) ended in a traceback. Each is now reported, with the account
  named, or ignored.
- **`Retry-After`** is read as seconds or as an HTTP date, and a value that is not a finite,
  non-negative number is ignored (`nan` once crashed the countdown). The wait is capped at six
  hours rather than one.
- **`hop usage` showed the old figure for a weekly meter whose reset time had already passed.** It
  now shows it as empty.
- **Replies from the server** are handled more carefully: the token reply is read up to 1 MiB, text
  from a reply is printed without control characters, and no request follows a redirect with the
  token attached.
- **A write that failed left its temp file behind**, and a pointer write could leave one for
  `doctor` to find. They are removed, and `doctor` lists any a killed write left.
- **Removing a run home that is a link** to a real folder emptied the folder it pointed at. The
  link is now removed and nothing behind it is touched.
- `extras/claudehop-watch.py` no longer stops with a traceback when `claudehop` takes longer than
  two minutes.

### Documentation

- Claude Code 2.1.322 was checked against what the documentation says about it. It still takes
  `.oauth_refresh.lock` and then `~/.claude.lock`, waits six attempts over about eight seconds
  for a lock another tool holds, and never removes one younger than 60 seconds. It now also
  writes `.oauth_refresh.lock.owner` beside the first lock, and a lock without that file is still
  respected. An open interactive session sent its next message with the new login 0.91 to 0.92
  seconds after a swap, in four runs out of four.
- "How it works" lists the files another tool can read to follow claudehop without calling it
  (`active`, `provider`, `.usage-cache`, `next`, the `hop run` session records and the lock
  holder), what each holds, and the one rule: never copy a saved token.
- The README points to Claude Usage Widget & Token Tracker, a Linux tray widget and dashboard that
  reads those files to show every account's usage and split tokens by account.
- `SECURITY.md` describes the one `.bak` file claudehop keeps and the name checks above.

## [2.0.0] — 2026-10-13

A fix for an open `hop` menu holding up every other `hop` command, which could stop a script
that hops for you until the menu was closed. There are no breaking changes: the commands,
flags, saved files and JSON output are the same as in 1.9.0.

### Fixed

- **An open `hop` menu no longer holds up every other `hop` command.** The picker held
  claudehop's lock from the moment it drew the menu until you answered, so a menu left open
  in one terminal made every other command that needs the lock wait. That includes
  `hop usage`, `hop use` and any script that hops for you, for as long as the menu stayed
  up. The picker now reads without the lock, takes it once you have chosen, and decides from
  the login that is live at that moment. If something hopped while the menu was open,
  picking that account says you are already on it.
- **A command that has to wait says what it is waiting for.** The holder of the lock now
  writes its pid, start time and command into the lock file, and a waiting command prints
  `waiting for another claudehop to finish (pid N, `hop usage --json`, since 15:39)...`
  instead of hanging without a word.

### Documentation

- The README, the command reference, "How it works", the comparison page and CONTRIBUTING are
  brought up to date with 1.9.0. The reference now covers every command, the settings, the exit
  status and the fields of `hop usage --json`, and how to install the two helpers in `extras/`.
  "How it works" gains sections on reading usage and on open sessions following a hop, with
  the measurements. Every example shows real output.
- The README no longer states as fact that a hop restarts the prompt cache; that was never measured.

## [1.9.0] — 2026-10-13

The first release with code from someone other than the maintainer: a cache for
`hop list --verify`, by @AK-Lmn. It also records a measurement that closes a question
the README had left open.

### Added

- **`hop list --verify` caches identity lookups.** Responses (email, plan, account UUID,
  and token state) are remembered in `accounts/.verify-cache` for 60 seconds (no tokens
  are stored), preventing repeated API calls when running `list --verify` frequently (#6).
  Contributed by @AK-Lmn. An answer is used only for the login it was asked about, so a
  re-login inside the minute is asked about again, and only a definite answer (ok,
  invalid, limited scope) is kept.
- **`--no-cache` / `--fresh` flag** bypasses the local cache for `hop list --verify` and
  `hop usage`, forcing an immediate query to the API.

### Measured

- **An open interactive session follows a hop on its next message**, as headless mode was
  already known to (#2). Three runs out of three on Linux with Claude Code 2.1.284: the
  message sent 0.9 seconds after the swap carried the new login. The experiment is in
  `docs/experiments/session-follows-swap.py`, so it can be repeated on a newer version.

## [1.8.0] — 2026-10-13

With five or more accounts, `hop usage` could read only one or two of them most of the
time, so choosing where to hop was guesswork. This release makes a reading possible for
every account, and adds a command that uses it.

### Added

- **`hop next`** hops to the login with the most 5-hour room left, from a list you give it
  once (`hop next a b c`, kept in `accounts/next`). It skips logins that are full, reads any
  login it has no current figure for, and when none has room it stays and says which one
  frees up first. You run it; nothing hops on its own.
- **`hop usage --probe`** reads an account's figures through Claude Code itself when the
  usage endpoint will not answer: one one-word `claude -p` reply from the smallest model,
  sent as that account from a throwaway config home, whose response carries the same
  rate-limit figures every reply does. It never touches a saved login. It spends a small
  part of that account's allowance and starts its 5-hour window if none was running, so it
  runs only when asked.
- **Weekly meters for Team and Enterprise seats.** These seats have no all-model 7-day
  window; their weekly caps come as separate meters, often for one model. The 7-day column
  now shows the fullest one (`29% Fable`), and `--json` carries all of them under `limits`,
  with `limitsAt` and the reading's `source`.
- The bare `hop` picker shows each login's last 5-hour reading, from the cache and with no
  network call.

### Changed

- **`hop usage` renews an idle account's aged-out access token before asking.** An access
  token lasts 8 hours, so a login renewed once a day could be read for only a third of it.
  The live login and accounts open in a `hop run` session are still left alone.
- A window whose reset time has passed reads `0%  reset, was 98%` instead of its old figure.

### Fixed

- **`hop renew` after a `hop run` session could sign an account out.** The run home keeps
  the login its session last used. Once the saved copy had been renewed since, the next
  `renew` copied the run home's older login back over it and sent its retired refresh
  token, which the server refuses. A run home's login is now saved back only when it is the
  newer one.

## [1.7.2] — 2026-10-07

### Changed

- **Releases publish to PyPI with a trusted publisher.** The release workflow used a stored
  PyPI token. PyPI now trusts this repository, the release workflow and the `pypi` environment
  directly, so the job proves who it is for each run and no token is kept anywhere. The tool
  itself is unchanged.

## [1.7.1] — 2026-10-07

### Changed

- **The README is half its length and leads with evidence.** It now opens with the two
  commands that cover the tool, then a table of measured differences from claude-swap and
  clauth (size, packages, start-up time, features), including the rows where they are ahead.
  The method and every number are on a new comparison page. The reference material that
  was in the README moved, with its text kept, to `docs/commands.md` and
  `docs/how-it-works.md`.
- **Package metadata.** A new summary, more keywords (Max, Pro, Team, Bedrock, Vertex),
  links to the docs, the comparison, Discussions and the security policy, and the licence
  in the current standard form (the old table form was deprecated). The sdist now carries
  the docs.

### Added

- A code of conduct, a pull request template, a feature request form, a support page,
  code owners, and Dependabot for the pinned GitHub Actions.
- A weekly and per-push CodeQL scan of the Python.

## [1.7.0] — 2026-10-06

### Added

- **`hop run <name> [claude arguments]`** starts `claude` as one account in the
  terminal you are in and leaves the live login alone, so two terminals can be on
  two accounts at once. A global hop cannot do that, because Claude Code reads
  its login again before every message. Each account gets a config home of its
  own in `accounts/.run/<name>/`, which `claude` is pointed at with
  `CLAUDE_CONFIG_DIR`. It holds the account's login and a copy of the global
  config without the signed-in account. Settings, `CLAUDE.md`, skills, agents,
  commands, hooks, plugins, output styles, keybindings, plans, prompt history and
  `projects` are links to the real ones, so a run session looks like your normal
  one and conversations are shared across accounts (`CLAUDE_HOP_SHARE` adds more
  names). The session's renewed login is saved back to the profile when it ends,
  by `doctor --fix` after a crash, and at the next launch. `use`, `renew`, `rm`
  and `rename` leave an account alone while a session has it open. Running the
  live account is plain `claude`. A `/login` as another account inside a session
  is saved under its own name. Linux only for now. Checked with Claude Code
  2.1.284: three sessions at once sent three different logins, and the live
  login and active pointer did not move.

## [1.6.0] — 2026-10-06

### Fixed

- **A switch no longer races Claude Code's token refresh.** While Claude Code
  refreshes, it holds two lock directories, reads the login, calls the token
  endpoint and writes the result back. A switch inside that window was
  overwritten by the old account's refreshed token, and the profile we had just
  saved held a refresh token the server had retired. `use`, `add` and `renew`
  now hold the same two locks, in Claude Code's order, while they read and
  replace the live login; if they stay busy for 9 seconds (`CLAUDE_HOP_LOCK_WAIT`)
  the command stops with nothing changed. Behaviour checked on Claude Code
  2.1.284 by tracing it in a sandbox. `doctor` reports and `--fix` removes a lock
  left behind by a run that died.
- **Hopping to the account you are already on no longer swaps in a spent token.**
  Once Claude Code has rotated the live token, the saved copy is older than the
  live one. `hop <current account>` loaded the saved block, wrote the live block
  into the same profile, then put the saved (older) block back as the login, so
  the live store held a refresh token that had already been used. Every further
  run flipped the two again. It now keeps the live login and brings the saved
  copy up to date.
- **`add`, `save` and `rename` refuse names that would hide something.** An
  account called `list` could never be reached as `hop list`, and one named after
  a provider shadowed it. Accounts that already have such a name keep working.
- **`doctor` reports a profile it cannot parse** and carries on, instead of
  stopping on the first broken file, and the scan for the live account skips it.

### Added

- **`hop usage`** shows each account's 5-hour and 7-day usage and when each
  window resets, from the endpoint behind Claude Code's `/usage`. That endpoint
  throttles clients other than Claude Code, so the command asks only when run,
  keeps the last good reading in `accounts/.usage-cache` (no tokens), and waits
  out the server's `Retry-After` before asking again. Throttled, rejected or
  aged-out accounts show their last reading with its age. `--json` for scripts.
- **Providers.** `hop provider <name> <command>` registers a way of running Claude
  Code that is not a saved login (Amazon Bedrock, Vertex, a gateway), and
  `hop <name>` switches new sessions to it. `hop off`, or hopping to any account,
  switches back. A provider never touches the saved logins. The `claude`
  function in the shell glue (and in `hop shell-init`) reads the switch, so only
  new commands in shells that have loaded it are affected. `list`, the picker,
  `active`, `rm` and `doctor` all know about providers, and `--json` output gains
  `provider` and `providers` keys. While a provider is on, `hop active` prints its
  name instead of the account name.

### Changed

- **The docs and the note after a hop no longer say open sessions keep their
  account.** They do not. Claude Code reads the credential store again before
  each message: with a fake endpoint, a session sent its first message with the
  old login and, two seconds after the file was swapped, its second message with
  the new one (Linux, Claude Code 2.1.284, headless mode). A hop therefore moves
  every open `claude` on its next message, a conversation in progress included,
  and one `hop` cannot give two terminals two accounts. The README headline
  promised that, and now says what it does. macOS reads from the keychain, which
  claude-swap's documentation says is cached for about half a minute; that is
  not tested here.

## [1.5.0] — 2026-08-31

### Fixed

- **The active account is judged by the live login, not by its saved copy.**
  A profile on disk is a snapshot from the last hop or sync. Claude Code rotates
  the live token behind it every few hours, and a browser re-login replaces it
  outright, so for whichever account is active the credential store is newer by
  definition. `list` and `doctor` were reading the snapshot, which meant a
  working login could be reported as `expired (auto-renews)` with a dead refresh
  window while the account was in fact fine. Both now read the store for the
  active account, and `doctor` reports a snapshot that has fallen behind as its
  own warning, with `--fix` to sync it.

### Added

- **`hop renew [name]`** refreshes the saved tokens in place, all of them or one.
  It rotates the refresh token against the same endpoint Claude Code uses and
  writes the result back immediately, which matters because the old token dies
  the moment the reply arrives. It skips the live login while other `claude`
  sessions are running, since those are holding the token it would rotate away;
  `--yes` overrides. It does not extend anything, and says so.
- **Hopping to an account with an aged-out access token renews it first.**
  Claude Code would have renewed it on the next start anyway, but only if
  nothing rewrote the store in between, and until then `whoami` and the
  statusline report a dead token for an account that is fine.
- **`extras/claudehop-watch.py`** with a systemd user service and timer: renews
  the saved tokens daily and raises a desktop notification before the earliest
  refresh window closes. The statusline snippet in `extras/` now counts down the
  last week to the next real login.

### Changed

- The note on expiry now carries a second measurement, taken 2026-08-31 by
  refreshing a saved token by hand. Refreshing rotates the refresh token, which
  makes it easy to assume the window rotates too, but the reply came back with
  `refresh_token_expires_in` landing on the same wall-clock minute the old token
  was already going to expire. Access tokens are a flat 8 hours, and a fresh
  login can hand back less than 30 days: one account got 27.5.

## [1.4.0] — 2026-08-11

### Added

- **On PyPI** as `claudehop-cli` — the bare name is held too close to an
  unrelated project for PyPI to allow it; the commands are unchanged and still
  `hop` and `claudehop`:

  ```bash
  pipx install claudehop-cli
  ```

  Still no dependencies, still one file you can read in a sitting. `install.sh`
  is unchanged and remains the way to get the shell glue with it.
- **Tagged releases build and publish themselves.** `.github/workflows/release.yml`
  checks the tag against `VERSION`, builds the wheel and the sdist, publishes to
  PyPI with trusted publishing (no API token anywhere), and attaches both files
  to the GitHub release.
- **`claudehop shell-init`** prints the shell glue a packaged install needs —
  the `hop` alias and tab-completion, without the PATH line the repo installer
  writes. `eval "$(claudehop shell-init)"` in your rc file.

### Changed

- The tool moved from `bin/claudehop` to `claudehop.py` at the top of the repo,
  so it can be both the installed script and the packaged module. `install.sh`,
  `~/.claude/bin/claudehop` and every command name are unaffected.
- Tab-completion now offers `shell-init` and `version`, and the completion list
  is generated from the command table — a test fails if the sourced glue and the
  packaged one drift apart.

## [1.3.0] — 2026-08-06

### Added

- **`doctor` now works out when you next have to log in for real, and the
  cheapest day to do it.** A refresh token lasts about 30 days from the `/login`
  that issued it and using the account does not extend it — measured across four
  accounts, one of which had its access token reissued that morning and still
  expired 30 days after its first login. So it is a hard monthly expiry per
  account, and with several accounts the dates drift apart into a browser
  round-trip per account per month. Logging in early resets the full window, so
  `doctor` names the account that goes first and says to do them all that day,
  which collapses them onto one date:

  ```
  re-login     by 2026-08-30 (work); the other 3 by 2026-09-04
               windows are ~30d from login and do not slide, so re-login all 4 on
               2026-08-30 and they collapse to one date
  ```

  `doctor --json` carries the same thing under `reloginPlan`, and an account whose
  refresh token has already died is called out separately — that one needs
  `claudehop add` rather than planning.

### Changed

- **The expiry warning starts 14 days out instead of 7.** With several accounts on
  staggered dates, one week is not enough notice to plan a single sitting.

## [1.2.1] — 2026-08-06

### Changed

- **`hop` on its own now asks which account you want.** It prints the list
  numbered and switches to the one you pick; Enter leaves you where you are. You
  no longer have to read a table and then retype a name out of it. Piped output,
  `--json` and a single saved account all still get the plain listing, so
  statuslines and scripts are unaffected.
- **The default listing is name, email and plan.** Token expiry and save dates
  moved behind `--long`. `expired (auto-renews)` under `TOKEN` needed a paragraph
  of README to be readable and was the most-misread thing the tool printed; it is
  not something you need in order to choose an account.
- **`add` stops if other `claude` sessions are running** instead of warning and
  carrying on into a corrupted result. `--yes` overrides it.
- **`add` tells you to use a private browser window** before it hands you to
  `/login`, rather than leaving it in the README's gotchas.
- `help` leads with the three commands you actually use and lists the rest below.

### Fixed

- **`add` could lose a login it had already completed.** The new credential was
  read inside the cleanup path but written to disk after it, with an API call for
  the account's email in between. Anything that ended the process in that window
  — Ctrl-C, closing the terminal, the identity lookup being cut short — left you
  logged in as an account with no profile saved for it. The token is now written
  first and the email filled in afterwards, so an interrupted `add` still leaves
  a usable profile. Recover one from an older version with `claudehop save <name>`
  while that login is still live.
- **`add` no longer unwinds on the first Ctrl-C.** In Claude Code, Ctrl-C cancels
  the current turn rather than quitting, so `add` used to start cleaning up while
  `claude` was still running and still writing to the credential store. It now
  ignores SIGINT while the child runs, the way a shell does, and lets `claude`
  decide when to exit. SIGHUP and SIGTERM are turned into a clean unwind instead
  of killing the process outright.
- **`add` no longer files one account's credential under another account's
  name.** A `claude` session that was already running writes its own refreshed
  token into the credential store, and `add` would save that as the new account.
  It now checks the account UUID before keeping the profile, and puts a refreshed
  token back where it belongs instead.
- **Replacing an existing account no longer keeps the old email and plan** next
  to the new account's token.

## [1.2.0] — 2026-08-05

### Changed

- **Renamed to `claudehop`.** The command is `claudehop`, with `hop` as a shell
  alias. `claude-acct` and `cacct` keep working as shell functions, so nothing
  you have typed before breaks.
- Environment variables are now `CLAUDE_HOP_BACKEND`, `CLAUDE_HOP_OFFLINE` and
  `CLAUDE_HOP_TIMEOUT`. The old `CLAUDE_ACCT_*` names are still honoured.
  `CLAUDE_CONFIG_DIR` and `CLAUDE_ACCOUNTS_DIR` are unchanged.

Your saved accounts do not move: they stay in `~/.claude/accounts/`, and
`install.sh` removes the old `claude-acct` binary and glue so you never end up
with two copies on your PATH.

## [1.1.0] — 2026-08-05

First public release, under the name `claude-acct`.

### Added

- **macOS keychain backend.** Reads and writes the `Claude Code-credentials`
  item the same way Claude Code does, and falls back to `.credentials.json`
  when the keychain holds no login. Override with `CLAUDE_ACCT_BACKEND`.
- **`doctor`** — checks permissions, stale files, dangling pointers, expiring
  refresh tokens, environment overrides and running sessions. `--fix` repairs
  what it safely can.
- **`active`** — prints just the active account name with no network call, for
  statuslines and scripts.
- **`--json`** on `list`, `whoami`, `active` and `doctor`. No secrets in it.
- **A lock** (`accounts/.lock`) around every mutating command, so two switches
  at once can't interleave and lose an account.
- Warning when an account's *refresh* token is within a week of expiring —
  that's the one whose death means a real re-login.
- `--version`, `--no-color`, `NO_COLOR` and `CLICOLOR_FORCE` support.
- zsh tab-completion (via `bashcompinit`), and `--no-rc` for `install.sh`.

### Fixed

- **`add` could leave you logged out of everything.** If `claude` was missing,
  exited without a login, or you hit Ctrl-C, the credentials it had cleared were
  never put back. They are now restored in a `finally` block.
- **Crash on macOS.** The running-session check read `/proc` unconditionally;
  it now falls back to `pgrep` and never raises.
- **Misaligned table.** Colour escapes inside a cell were counted as visible
  width, so one expired token knocked every later column out of line.
- **`list --verify` reported healthy accounts as `invalid`.** An access token
  that has simply aged out now reads `stale (renews)`, which is what actually
  happens to it.
- `rename` leaked a file descriptor and could leave the active pointer behind.
- `rm` left the active pointer naming a deleted account.
- Unknown options (`--typo`) were silently treated as an account name; they now
  exit 2 with a usage error.
- Account names are validated, so a name can't escape the accounts directory,
  and an auto-generated name can no longer shadow a command.
- `list --verify` only rewrites a profile when something actually changed.
- `claude-acct list | head` no longer prints a `BrokenPipeError` traceback.

### Changed

- `list` no longer calls the API on the default path — the bare command is now
  local-only and instant. `--verify` still asks, and now asks for every account
  in parallel.
- Profile writes no longer leave `<name>.json.bak` files lying around; they were
  extra copies of a live credential. `doctor --fix` removes old ones.
- The `STATE` column only appears with `--verify`, where it means something.
- `whoami` exits 1 when nothing is logged in.
