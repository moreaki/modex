# Modex

Modex is a small SwiftUI macOS menu-bar monitor for Codex token, context, and session usage. It also shows local Antigravity CLI and Desktop activity and imported Gemini API usage.

It reads local Codex data from `~/.codex`, uses Codex's read-only state index to find threads, and streams their JSONL files through an in-memory scan cache. It asks the local Codex app-server for the current account rate-limit snapshot and falls back to local log events when that live account read is unavailable. The current context/session picture stays local unless optional Codex Intelligence is explicitly enabled.

## What It Shows

- A menu-bar heartbeat gauge with the remaining seven-day Codex account quota.
- A Codex `/status` style overview with context left plus the live account rate-limit windows when available.
- A compact per-thread table grouped by project, using the indexed Codex thread title as the row title and the session id as secondary metadata.
- Separate Codex Project and standalone Task scopes in the detail window. The newest seven threads in each scope are prioritized on a cold scan, and the complete eligible thread set fills in progressively.
- Per-thread context usage, model, reasoning effort, service tier, source, Codex version, speed, total tokens, median/average turn tokens, compaction count, and last update age when available.
- Current activity metrics for command outcomes, patches, MCP calls, web searches, sub-agent activity, aborted turns, and changed files.
- Account plan, availability, named limit pools, spend controls, credit balance, and read-only reset credits with individual expirations. Click the account summary for quota reset countdowns and full details; unknown and stale states remain explicit.
- Service-reported lifetime/peak tokens and dated daily totals in the Tokens detail tab, separate from locally scanned thread totals. Explicit million/billion units and a subtotal for the seven most recent reported entries make magnitudes comparable; these entries are not necessarily consecutive days, and missing dates never become zeros. Exact summary counts remain available on hover and to accessibility. Redundant dashboard history cards and tiny table sparklines have been removed.
- A detached detail-window Insights tab with deterministic, evidence-backed signals such as high context, failed commands, slow turns, repeated compactions, high cache reuse, slow scans, and cold cache behavior.
- Calm hover details for full session/project/file information and exact token values.
- On-demand instrumentation: last-read latency, memory footprint, lifetime peak memory, CPU time, wakeups, context switches, physical I/O, parser buffers, exact-cache hits, append reuse, actual one-hour totals, and per-scan averages over the last hour.

Codex JSONL schemas are local implementation details, so Modex treats missing or changed fields as absent data and keeps parsing defensive.

## Current Codex compatibility

Modex shares one event-driven `app-server --stdio` connection between model discovery and account/thread metadata. There are no 25-ms polling loops or temporary output files. Read requests are bounded and cancellable, reconnects back off, and failures never block local scanning or menu presentation. Limits/thread metadata refresh at most once a minute; account analytics at most once every 15 minutes. Snapshots live only in memory, retain their observation times on failure, and are discarded on account/executable changes. No reset credits are redeemed and no daemon is installed or started.

The account read includes reset-credit detail rows in that same request. The reported available count stays authoritative when the backend caps or omits detail rows. Subscription prices, billing providers, and reset redemption history are not supplied by the Codex CLI and are not inferred. Purchases and reset redemption remain outside Modex.

Live thread status describes only threads known to the connected server. A private stdio server normally reports desktop threads as `notLoaded`; Modex does **not** turn that into an idle claim. Canonical names, project IDs, pinning, originator, and history mode are read from the compatible local index, with safe metadata enrichment and existing fallbacks. Observed JSONL model/effort settings are not overwritten by server defaults.

Modern response-item and completed-item activity is deduplicated by stable ID within a bounded 2,048-operation window. Code-mode wrappers without an observed command are not counted as shell commands. `token_usage_record` is a fallback when valid legacy token counts are absent; matching records can supply cache-write tokens without doubling totals. Deduplication/checkpoint state remains bounded and in-memory. No persistent format or user history is replaced.

Model upgrade and retirement notices come from `model/list`. If a saved model disappears, Configuration → Intelligence shows its availability and offers an explicit choice from the refreshed catalog. First-run selection prefers advertised Spark, otherwise the CLI default. The Tokens detail tab includes longest-turn and streak statistics in a disclosure. The one-shot CLI reports the same account analytics and localized availability and credit terminology.

Configuration → General can scope local threads to the current ChatGPT account on Codex CLI 0.168.0 or later. The equivalent CLI flag is `--once --current-codex-account`. Codex keeps legacy threads without stored ownership visible across logins. If the server cannot confirm scope, Modex shows that the scoped history is unavailable. Historical scan totals and insights from the all-local view remain separate from the scoped view.

Connection diagnostics distinguish disconnected, connecting, ready, limited-capability, and failed states. Process starts, connection attempts, reconnects, request latency, and timeouts are shown only on demand. These counters describe this launch, not energy consumption. A failed request does not cause replay or background retry loops.

## Requirements

- macOS 14 or newer
- Swift 6.3 or newer

## Run

Print a one-shot terminal summary:

```bash
swift run modex --once
```

Print the Modex application and build version:

```bash
swift run modex --version
```

Without `--limit`, the one-shot command scans every active thread. Use `--include-archived` to add archived threads or `--limit` for a deliberately bounded diagnostic run.

Useful one-shot options:

```bash
swift run modex --once --limit 20
swift run modex --once --include-archived
swift run modex --once --concurrency 4 --chunk-kb 512 --line-buffer-kb 1024 --index-line-buffer-kb 256
```

For normal menu-bar use, package and open the lightweight app bundle:

```bash
scripts/package-app.sh
open .build/Modex.app
```

Raw `swift run modex` can start the app, but the packaged bundle is the more reliable way to get a visible macOS menu-bar item.
The packaging script builds an optimized release binary by default; use `MODEX_BUILD_CONFIGURATION=debug scripts/package-app.sh` only for a deliberately unoptimized development bundle.
It obtains the semantic version and build number from the compiled executable and writes them into the packaged app bundle, keeping the GUI, CLI, and `Info.plist` aligned.

## Monitor other providers

The dashboard switches between **Codex**, **Google**, and **Claude**. The first
icon by each name represents a detected local tool or activity, and the second
represents verified provider data. Select a non-green icon to open its settings.
Hover over a quota window icon for its full name. The Codex overview separates
tokens in local threads from lifetime tokens reported by the signed-in account.
The provider info popover lists locally installed CLI and desktop versions
separately from account or quota status. The Codex popover also retains spend
controls, the exact credit balance, and individual reset credit expirations.
Use the open icon beside an installed CLI to launch that exact executable.
Modex prefers iTerm2 for CLI launches and sign-in, with Terminal as fallback.
When both are installed, choose your preference in **Settings → General → Terminal app**.
For Antigravity CLI or Claude Code, use **Install** in the info popover or
provider settings. Modex runs the vendor install after confirmation and checks
the resulting executable's version. The installation window shows the current
step, a time limit, and the final result. Reopen it from the dashboard's
download icon if you close it while installation continues. **Sign in** opens the provider's own CLI.
Finish in the terminal or the browser window it opens. Modex checks Antigravity
quota and Claude Code sign-in automatically at launch, on dashboard refresh,
and during sign-in.
**Check quota** and **Check sign-in** are available as manual fallbacks.
No credentials are passed through Modex. Claude
usage capture is a separate opt-in and is not enabled during installation.
**Open Detail** opens the selected provider's detail view. In **Settings →
Appearance**, choose Grayscale or Colorful quota bars, independently of the
System or Black theme. Colors indicate remaining allowance: green above 60%,
yellow above 25% through 60%, red at 25% or below.

Open **Provider usage** from the menu-bar footer or from Thread Detail. Each tab shows the source and last observation. Antigravity CLI and Desktop maintain up to 48 recent observations each. Session state expires after two minutes. These sources work locally and make no model requests.

Install `agy` if you want to monitor Antigravity CLI sessions or check the quota of the Google account signed in to that CLI. Antigravity Desktop activity, imported Gemini API usage, and Codex monitoring are available independently of `agy`.

### Antigravity CLI

Use **Install Antigravity CLI** in the CLI tab to open [Google's installation guide](https://antigravity.google/docs/getting-started/?tab=cli). Google's macOS installer places `agy` in `~/.local/bin/agy` by default. Verify the installation with `~/.local/bin/agy --version`, then run `~/.local/bin/agy` in Terminal and sign in with your Google account. Reopen the CLI tab or click Refresh to detect the installation.

To monitor conversations, add this block to `~/.gemini/antigravity-cli/settings.json`, replacing `/absolute/path/to/Modex` with the full executable path, including `.build/Modex.app/Contents/MacOS/Modex` when using the packaged app. Keep the existing JSON keys. `stack_with_default` keeps the built-in status line visible.

```json
{
  "statusLine": {
    "type": "command",
    "command": "'/absolute/path/to/Modex' --antigravity-status",
    "stack_with_default": true
  }
}
```

If you already run a custom status-line command, leave its settings in place and chain the receiver inside your wrapper, feeding the same original JSON to both commands. Capture starts once the CLI supplies a conversation ID. The receiver writes no status text and discards email and unneeded fields. Quota rows show Google’s reported bucket IDs, remaining values and reset timestamps. Google’s `/credits` panel shows balances. [Status-line contract](https://antigravity.google/docs/cli/statusline/)

**Check quota** queries the CLI’s signed-in Google account on demand with Antigravity CLI 1.5.22 or later. It works outside a conversation and requires only the installed CLI and Google sign-in. Modex looks for `agy` in `~/.local/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`. Gemini API-key sessions use project limits. [Antigravity quota command](https://antigravity.google/docs/cli/commands/usage/#checking-usage-from-your-shell)

### Antigravity Desktop

The Desktop tab discovers local transcript modification times when opened or refreshed, using file metadata only. For model and lifecycle details, add the following named hook to `~/.gemini/config/hooks.json` or the project’s `.agents/hooks.json`. Merge the object into any existing hook file. The receiver uses the documented Desktop transcript root to distinguish it from CLI and IDE hooks. It emits the provider’s default continuation or stop response and discards prompts and tool data.

```json
{
  "modex-activity": {
    "SessionStart": [{"type": "command", "command": "'/absolute/path/to/Modex' --antigravity-desktop-hook", "timeout": 2}],
    "PreInvocation": [{"type": "command", "command": "'/absolute/path/to/Modex' --antigravity-desktop-hook", "timeout": 2}],
    "Stop": [{"type": "command", "command": "'/absolute/path/to/Modex' --antigravity-desktop-hook stop", "timeout": 2}]
  }
}
```

Desktop hooks provide model and activity state. CLI status-line snapshots additionally provide token, context and quota values when Google reports them. [Desktop hook contract](https://antigravity.google/docs/hooks/)

### Gemini API

Pipe a completed GenerateContent or Interactions response, or just its usage object, into the Modex CLI. Provide the API project and a stable request ID. `--model` is optional. Modex keeps the latest 5,000 imported requests across projects and deduplicates within that window. Per-field coverage shows how many retained requests reported a counter; the provider-reported total is shown independently. Use the same project and request ID when retrying an import.

```bash
swift run modex --gemini-import --project my-project --request-id request-123 < response.json
swift run modex --gemini-report
swift run modex --antigravity-report cli
swift run modex --antigravity-report desktop
swift run modex --antigravity-quota
```

The Gemini view covers these local imports. Use Google AI Studio’s **Dashboard → Usage** for complete project usage and **Rate limits** for project quotas. [Google AI Studio](https://aistudio.google.com/docs/get-started) · [API rate limits](https://aistudio.google.com/docs/rate-limits)

### Claude Code

When Claude Desktop is installed but Claude Code isn't connected, **Desktop only**
shows the installed version, running state and last-opened time when macOS
reports them. This works without a Claude Code subscription. Modex checks
`/Applications` and `~/Applications` on startup, on refresh and every 15 seconds
while viewing Claude. It does not read Desktop chats, cookies or credentials.
Opening the app is not evidence of chat, token or quota usage.

The neutral desktop icon opens Claude Settings. **Set up Claude Code (optional)**
exposes the install and sign-in actions. Modex cannot infer your plan from a
signed-out CLI. If the browser asks you to choose a plan, switch to an eligible
account or cancel with Control-C in the terminal and continue using Desktop only.
Console API usage is billed separately. CLI authorization is distinct from
usage monitoring: only a fresh status-line sample turns the data icon green.

Install and sign in through [Claude Code](https://code.claude.com/docs/en/quickstart).
In **Claude Settings**, select an executable path if discovery does not find
your CLI. **Check sign-in** reads `claude auth status` without starting a session.
For usage data, opt in by configuring the [Claude status line](https://code.claude.com/docs/en/statusline)
to pipe its JSON to `/absolute/path/to/Modex --claude-status`. The settings view
shows the receiver command for the running copy of Modex.

If you already use a custom status line, keep its settings and have its wrapper
feed the same JSON input to both commands, leaving the existing terminal output
intact. For example, the contents of an explicitly configured wrapper could be:

```sh
#!/bin/sh
payload=$(cat)
printf '%s\n' "$payload" | '/absolute/path/to/Modex' --claude-status
printf '%s\n' "$payload" | '/absolute/path/to/current-status-line'
```

Modex retains one bounded local metadata snapshot with session ID, model,
context, observation time, and any documented 5-hour or 7-day quota windows.
It skips expired windows and marks old samples as stale. Quota is available
only when Claude Code supplies it. For other windows such as model-specific
Fable limits, use Claude's Usage settings. Modex does not start Claude sessions
or preserve the original status-line payload.

## Menu-Bar Reading

The number beside the menu-bar icon is the rounded percentage remaining in the current seven-day general Codex account-limit window. Modex reads this from Codex app-server's account rate-limit snapshot when available, so resets made on another machine can be reflected without waiting for a local session log to record the new window. If that live read fails, Modex falls back to the newest general account-limit event in the scanned local logs. It is the same value shown by the dashboard's `7d limit` bar:

```text
100 - seven_day_limit.used_percent
```

The circular track also represents quota remaining, so it drains as the weekly allowance is consumed. Its colour becomes more urgent based on the consumed percentage, using the configured warning thresholds. When a seven-day account limit is unavailable, Modex shows a neutral icon without substituting an unrelated token or thread-context value. Highest individual thread context remains available as a separate dashboard metric.

Modex uses the general account bucket reported by Codex and displays other named buckets in account details. It identifies the seven-day window by its duration in either the primary or secondary position. The percentage is capacity left, matching Codex’s Usage & billing semantics.

Clicking the menu-bar item opens immediately using the latest cached result, then refreshes in the background. On a cold read, Modex prioritizes the seven newest Project threads and seven newest standalone Task threads, publishing rows as they become available before progressively adding every remaining eligible thread. The default refresh interval is 60 seconds.

Project versus Task classification follows Codex’s own `projectless-thread-ids` sidebar state. Modex reads that array with a bounded streaming parser and caches it by file identity; path and repository metadata are used only as a fallback when the state is unavailable.

## Configuration

Configuration is available from the gear button in the menu.

Defaults:

- Thread scope: all active threads.
- Archived sessions: off.
- Scan cache: on.
- Refresh interval: 60 seconds.
- Read concurrency: up to 2 files at a time by default.
- Theme: System.
- Language: System.
- Row-detail hover delay: 500 ms.
- Agent insights: off.
- Preferred Intelligence model: GPT-5.3 Codex Spark, high effort, standard speed when the installed CLI reports it.

General settings cover refresh interval, archived-thread inclusion, scan cache enablement, cache flushing, and the Codex data folder. Appearance settings cover System/Black theme, language, and hover delay. Context settings tune the warning thresholds. Intelligence settings control optional Codex-assisted interpretation, model, reasoning effort, speed, local Codex executable, timeout, test connection, and generated-insight cache flushing. Expert settings tune parser concurrency and buffer sizes.

The Intelligence settings section controls optional Codex-assisted narrative interpretation. Modex remains deterministic and local-first by default: facts and reason-coded insights work without sending prompt text anywhere. It discovers Codex CLI installations from the command line, Homebrew, Codex.app, and ChatGPT.app, shows each source and version, and persists the selected absolute path; a custom path remains available. Modex asks that selected executable for `model/list` through `codex app-server`, so model names, supported reasoning efforts, defaults, and speed tiers reflect the chosen CLI instead of an app-maintained list. For a first-run default, Modex prefers advertised Spark, otherwise the CLI's default. Existing explicit model selections are preserved. When enabled, the Local Codex provider uses `codex exec --ephemeral` with a strict output schema and a compact metrics bundle. The connection test turns green only after a real structured insight response is validated.

A successful Intelligence test stores a small verification receipt in `UserDefaults`: provider, executable path, model, reasoning effort, speed, and verification timestamp. Relaunching restores the verified state only when the active execution profile still matches that receipt. Changing any connection or execution setting requires a new test; failed verification invalidates the matching receipt.

Settings are stored in macOS `UserDefaults` under the app domain `ch.moreaki.modex`. The parsed scan cache is intentionally in-memory only and is rebuilt after app restart. Growing active JSONL files resume from a verified append checkpoint; rewritten or truncated files automatically fall back to a full streaming parse.

History samples are stored in a compact SQLite database at:

```text
~/Library/Application Support/Modex/history.sqlite
```

The history store contains derived scan/thread metrics, lightweight per-scan resource counters, and generated insight summaries, not raw prompt text. Successful Codex insight runs are retained as a small run history while the latest generated result stays quick to display.

Modex records the last successfully launched application version in `UserDefaults`. Ordered startup migrations run before settings and persistent stores are opened, and the recorded version advances only after every pending migration succeeds. The history database maintains a separate schema version. See [Versioning And Migrations](docs/versioning-and-migrations.md) for the release-bump and migration workflow.

## Data Sources

Modex scans:

- a compatible SQLite thread index under `~/.codex` as a read-only metadata source when available; Modex discovers it by schema rather than assuming a versioned filename or fixed subdirectory
- `~/.codex/sessions` for all active thread histories
- `~/.codex/archived_sessions` only when archived sessions are enabled
- `~/.codex/session_index.jsonl` as a legacy title fallback

Detailed metrics still come from streaming JSONL reads. Modex understands token usage, model context windows, rate limits, turn and thread settings, paired compaction records, command tool outcomes, patches, MCP and web activity, sub-agent activity, aborted turns, working directories, and session metadata. If the state database is unavailable or its schema changes, discovery falls back to the filesystem rather than failing the scan.

## Project Layout

- `Sources/modex/App`: SwiftUI app entry point and menu-bar scene.
- `Sources/modex/Models`: app settings and observable menu state.
- `Sources/modex/Services`: app controller and localization lookup.
- `Sources/modex/UI`: SwiftUI views, status icon, visual theme, and controls.
- `Sources/modex/Resources`: localized Swift Package resources.
- `Sources/ModexCore/Core`: Codex JSONL scanner and streaming parser.
- `Sources/ModexCore/Models`: session, token, summary, and scan metrics.
- `Sources/ModexCore/Services`: cached monitor and one-shot report formatter.

## Development

Run the usual checks:

```bash
swift build
swift test
git diff --check
swift run modex --once
scripts/package-app.sh
```

Lint localized strings after editing UI text:

```bash
plutil -lint Sources/modex/Resources/*.lproj/Localizable.strings
```

For menu-bar UI work, relaunch `.build/Modex.app` and inspect the actual popup in both System light/dark appearance and Black theme.

Fast relaunch loop:

```bash
scripts/package-app.sh
pkill -x Modex || true
open .build/Modex.app
```

Screenshots are useful for reviewing SwiftUI menu-bar details that are hard to judge from code alone: status icon rendering, column alignment, hover states, text clipping, focus highlights, and whether the popup shifts unexpectedly.

Parser benchmarks live in `Benchmarks/ParserComparison`. They compare the current Modex streaming parser with alternate JSON parsers without adding benchmark-only dependencies to the app target.

The reusable design and measurement lessons behind discovery, bounded concurrency, streaming memory, progressive publication, exact and append-resume caching, native process counters, and historical resource averages are documented in [Fast Concurrent Scanner Architecture](docs/fast-concurrent-scanner-architecture.md).

Historical dashboard/detail prototypes live in `docs/dashboard-and-detail-window.md` and `docs/history-intelligence-and-graphs.md`. Their graph and sparkline proposals are superseded by the lean metadata presentation described above.
