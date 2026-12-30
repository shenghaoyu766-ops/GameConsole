<p align="center">
<h1 align="center">🎮 Game Console</h1>
</p>

<p align="center">
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/releases">
    <img alt="version" src="https://img.shields.io/github/v/release/shenghaoyu766-ops/GameConsole?label=version" />
  </a>
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/actions/workflows/ci.yml">
    <img alt="Status" src="https://img.shields.io/github/actions/workflow/status/shenghaoyu766-ops/GameConsole/ci.yml?branch=main&label=Status" />
  </a>
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/pulls">
    <img alt="PRs Welcome" src="https://img.shields.io/badge/PRs-Welcome-red" />
  </a>
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/stargazers">
    <img alt="stars" src="https://img.shields.io/github/stars/shenghaoyu766-ops/GameConsole" />
  </a>
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/network/members">
    <img alt="FORK" src="https://img.shields.io/github/forks/shenghaoyu766-ops/GameConsole?color=FF8000" />
  </a>
  <a href="https://github.com/shenghaoyu766-ops/GameConsole/issues">
    <img alt="Issues" src="https://img.shields.io/github/issues/shenghaoyu766-ops/GameConsole?color=0088ff" />
  </a>
  <br />
</p>

<div align="center">
<p align="center">
  <a href="#overview">项目简介</a> /
  <a href="#screenshots">界面截图</a> /
  <a href="#install">安装</a> /
  <a href="#compatibility">Agent 兼容</a> /
  <a href="#cli">CLI</a> /
  <a href="#game-mode">游戏模式</a> /
  <a href="#panel">面板</a> /
  <a href="#energy">能耗设计</a> /
  <a href="#verify">构建与验证</a> /
  <a href="#changelog">版本记录</a> /
  <a href="#feedback">建议与反馈</a>
</p>
</div>

---

<h2 id="overview">💡 项目简介 / Overview</h2>

**English** — Game Console is a native macOS menu-bar app and `game-mode` CLI that shows live CPU, GPU, memory, local-model and scheduled-task status, and frees resources before a game session with one click: it pauses scheduled tasks, unloads local model processes, stops colima and optionally suspends the launchd Hermes gateway, then restores the paused tasks, colima and gateway afterwards. Unloaded local models are **not** relaunched automatically (their launch arguments are not saved) — reload them on demand. It is a single Swift binary with an in-process sampler (no child processes, no network access), optional Hermes / Ollama / Splash / colima integration, and a 32-provider agent compatibility catalog.

**中文** — Game Console 是一款原生 macOS 菜单栏应用兼 `game-mode` 命令行工具：实时显示 CPU、GPU、内存、本地模型与定时任务状态，并可一键进入「游戏模式」在游戏前释放系统资源（暂停定时任务、卸载本地模型、停止 colima，可选暂停由 launchd 托管的 Hermes 网关，结束后自动恢复定时任务、colima 与网关）。被卸载的本地模型**不会**自动重新加载（未保存其启动参数），需按需重新加载。整个应用是单个 Swift 二进制，全程进程内采样（不启动子进程、不访问网络），可选接入 Hermes / Ollama / Splash / colima，并内置 32 个 Agent 兼容目录。

- Menu-bar app (no Dock icon) with a native-glass SwiftUI popover, icon-only menu bar item
- `game-mode` CLI: `on [--dry-run]`, `off [--now]`, `status`, `--help`, `--version`
- **All sampling in-process** (no `top` / `ioreg` / `ps` child processes, no network access)
- **Adaptive game mode**: pauses every enabled Hermes cron job, runs optional local task hooks,
  stops colima, unloads local model processes (`llama-server` runners and Splash), and restores
  the paused tasks, colima and gateway afterwards — unloaded models must be reloaded on demand;
  or just unloads models / stops colima when optional parts are absent
- **Agent compatibility catalog**: 32 built-in providers (Claude Cowork, ChatGPT Work, Cursor,
  Claude Code, Codex, Copilot, Ollama, LM Studio, Jan, Zapier, Make, …) for detection and optional
  graceful quit; user-defined task hooks via `game-mode-agents.json` (see matrix below)
- **Optional graceful quit of local agents** (off by default; never force-kills; quit apps are not
  relaunched on exit)
- **Optional CPU resident sampling** (Settings → gear): instant CPU reading when opening the panel

<h2 id="screenshots">📸 界面截图 / Screenshots</h2>

<p align="center">
  <img src="docs/dashboard.png" alt="Game Console dashboard (中文)" width="320" />
  &nbsp;&nbsp;
  <img src="docs/dashboard-en.png" alt="Game Console dashboard (English)" width="320" />
</p>

<p align="center"><sub>Dashboard · 中文 / English</sub></p>

<p align="center">
  <img src="docs/settings.png" alt="Game Console settings (中文)" width="320" />
  &nbsp;&nbsp;
  <img src="docs/settings-en.png" alt="Game Console settings (English)" width="320" />
</p>

<p align="center"><sub>Settings · 中文 / English</sub></p>

Requires macOS 14+ (Sonoma) and Swift 5.9+ (Xcode command line tools). Works on Apple Silicon and
Intel Macs; the UI supports 简体中文 and English (or follows the system language). Built and tested
on macOS 27.3 / M5 Pro (2026-12-18/19).

<h2 id="install">🚀 安装 / Install</h2>

```bash
git clone https://github.com/shenghaoyu766-ops/GameConsole.git GameConsole
cd GameConsole
./scripts/install.sh            # build + install to ~/Applications + link ~/.local/bin/game-mode
./scripts/install.sh --login    # also add a LaunchAgent so the app starts at login
open -g ~/Applications/GameConsole.app
```

Manual build:

```bash
./build.sh                      # swift build -c release + app bundle + ad-hoc codesign
cp -R build/GameConsole.app ~/Applications/
ln -sf ~/Applications/GameConsole.app/Contents/MacOS/GameConsole ~/.local/bin/game-mode
```

The app is ad-hoc signed (no Developer ID / notarization). If you download a prebuilt copy rather
than building locally, remove the quarantine flag once:
`xattr -dr com.apple.quarantine ~/Applications/GameConsole.app`.

There is nothing else to configure. Optional dependencies are detected automatically:

| Dependency | What it enables | If absent |
|---|---|---|
| Hermes (`~/.hermes/cron/jobs.json` + `hermes` CLI) | Pause/resume cron jobs and the adaptive guard | Cron section shows `暂无定时任务`; game mode still unloads models and stops colima |
| Ollama / `llama-server` | Ollama/llama.cpp runner list and unload | Section shows `无运行中的本地模型` |
| Splash (App, Homebrew or source install) | Splash engine/server detection and unload | Section shows `无运行中的本地模型`; skipped |
| Colima (`colima` CLI) | Stop / start the Docker VM in game mode | Shows `colima 未安装`; skipped |
| Local agent apps/CLIs (catalog) | Detection and optional graceful quit (default off) | Nothing targeted; no error |

Local-model detection is argv-based and path-independent, so the same rules work whether Splash
lives in `/Applications`, Homebrew's Cellar, or a source checkout. Only known model engines are
acted on — Ollama/llama.cpp `llama-server` (exact basename) and Splash's `splash serve-native`
engine plus its `python -m server.server … --serve-record` wrapper. Other inference stacks
(LM Studio, vLLM, a custom-named llama.cpp build) are intentionally not matched so unrelated
processes are never killed; add their signatures in `ProcessTable.localModelProcesses()` if
needed. `ollama ps` and shell commands are never used.

Environment overrides (helpful for non-default installs / testing):

| Variable | Default | Meaning |
|---|---|---|
| `HERMES_HOME` | `~/.hermes` | Hermes data directory (`cron/jobs.json`, `state/`) |
| `HERMES_BIN` | auto: `~/.local/bin/hermes`, `/opt/homebrew/bin/hermes`, `/usr/local/bin/hermes`, `PATH` | Hermes CLI used for `hermes cron pause/resume/cancel` |
| `GAMECONSOLE_COLIMA_BIN` | auto: `/opt/homebrew/bin/colima`, `/usr/local/bin/colima`, `~/.local/bin/colima`, `PATH` | Colima CLI |
| `GAMECONSOLE_STAGGER_SECONDS` | `60` | Step between staggered restore jobs |

<h2 id="compatibility">🧩 Agent 兼容 / Agent compatibility (32 built-in providers)</h2>

Built-ins cover the mainstream agents/products below. **Only Hermes has a native local task
scheduler adapter**; cloud-hosted tasks and most IDE/CLI agents expose no local pause/resume API,
so game mode never pretends to pause them. Built-ins do detection and (when you opt in) graceful
quit; anything else can be wired through the custom task hook catalog. Detection names are
best-effort — override any entry by id in `game-mode-agents.json` if your install uses another
app name or CLI.

| Provider | Kind | Default game-mode behavior |
|---|---|---|
| Hermes | scheduler | Native: pause/resume `cron/jobs.json` + guard; optional graceful quit |
| OpenClaw | scheduler | Detect/optional graceful quit; add a custom task hook for its scheduler |
| Claude Cowork | app | Detect Claude app; optional graceful quit; cloud tasks untouched |
| ChatGPT Work | app | Detect ChatGPT app; optional graceful quit; cloud Tasks untouched |
| Gemini | app | Detect Gemini app; optional graceful quit; cloud untouched |
| Perplexity Comet | app | Detect Comet/Perplexity; optional graceful quit |
| Microsoft Copilot | app | Detect Microsoft Copilot/Copilot; optional graceful quit |
| Manus | app | Detect Manus; optional graceful quit; cloud untouched |
| 豆包工作 | app | Detect Doubao/豆包; optional graceful quit |
| Kimi Work | app | Detect Kimi; optional graceful quit |
| WorkBuddy | app | Detect app; optional graceful quit |
| QoderWork | app | Detect QoderWork/Qoder; optional graceful quit |
| 纳米 Work | app | Detect 纳米 Work/Nami Work; optional graceful quit |
| LobsterAI | app | Detect LobsterAI; optional graceful quit |
| Claude Code | cli | Detect `claude`; optional graceful quit; no scheduler hook |
| Codex | cli | Detect `codex`; optional graceful quit; no scheduler hook |
| Cursor | app | Detect Cursor app/CLI; optional graceful quit |
| Cline | app | Detect `cline` CLI; VS Code extension has no standalone app to quit |
| Windsurf | app | Detect Windsurf app/CLI; optional graceful quit |
| Trae | app | Detect Trae/Trae CN app/CLI; optional graceful quit |
| OpenCode | cli | Detect `opencode`; optional graceful quit |
| Google Antigravity | app | Detect Antigravity app/CLI; optional graceful quit |
| Gemini CLI | cli | Detect `gemini`; optional graceful quit |
| Kimi Code | cli | Detect `kimi`; optional graceful quit |
| GitHub Copilot Agent | cli | Detect `copilot`; optional graceful quit; cloud untouched |
| Ollama | model | Unload `llama-server` runners; optional Ollama app/CLI quit |
| LM Studio | model | Optional app quit; `llama-server` runners unloaded when present |
| Jan | model | Optional app quit; `llama-server` runners unloaded when present |
| Power Automate Desktop | app | Detect app; optional graceful quit; flows need a custom hook |
| Zapier | cloud | No local action; add a custom hook if a local CLI becomes available |
| Make | cloud | No local action; custom hook only |
| Splash | model | Native Splash engine/server unload; optional app quit |

Cloud SaaS workflow/task APIs (Zapier, Make, ChatGPT Tasks, Claude Cowork, Manus, etc.) are **not**
called: they need per-service accounts/OAuth, cannot be verified locally, and would leave the
helper pretending to pause work it cannot reach. Optional graceful quit targets only local
desktop apps/CLIs; nothing is force-killed and apps are not relaunched when game mode exits.

### Custom task hooks (data-driven)

Put a catalog at `<HERMES_HOME>/state/game-mode-agents.json`. Entries merge over built-ins by `id`
(same id replaces the built-in; new ids are appended). `replace_builtin: true` starts from an
empty catalog (advanced isolation/testing). Invalid ids are dropped, unknown kinds coerce to
`cloud`, arrays are capped, and a corrupt file logs a warning and falls back to built-ins.

```json
{
  "version": 1,
  "replace_builtin": false,
  "providers": [
    {
      "id": "my-agent",
      "name": "My Agent",
      "kind": "scheduler",
      "commands": ["/usr/local/bin/my-agent"],
      "pause": ["/usr/local/bin/my-agent", "tasks", "pause"],
      "resume": ["/usr/local/bin/my-agent", "tasks", "resume"],
      "apps": ["My Agent"],
      "processes": ["my-agent"],
      "notes": "Local task adapter"
    }
  ]
}
```

- `kind`: `scheduler`, `model`, `app`, `cli`, or `cloud`. Cloud entries are skipped by graceful quit.
- `pause` + `resume`: both non-empty argv arrays make a task hook (no shell; 30 s timeout; exit 0
  means success). It runs on `on` when `暂停定时任务` is enabled and the provider is available
  (`commands` executable exists, or else `pause[0]`) and not protected. State records
  `provider:<id>`; `off` resumes through the normal staggered queue/worker, including retries,
  parking, sleep re-stagger and the failure banner. A failed pause is a warning and is not
  recorded; resume failures follow the existing retry rules. Hooks run once on entry; they are
  not guarded for tasks created while game mode is on.
- `apps` / `processes`: exact app names/bundle ids and CLI executable/argv basenames used for
  optional graceful quit. Matching CLI processes are found by executable basename or, for
  Node/Python/sh wrappers, an argv token basename; ancestors of Game Console are never targeted.
- `commands`: executables checked (PATH or absolute path) to decide whether the provider is
  available for hooks.

<h2 id="cli">⌨️ CLI</h2>

```
game-mode on [--dry-run]   pause enabled cron jobs, unload local models, stop colima
game-mode off [--now]      restore what game mode paused (staggered; --now = immediately)
game-mode status           mode, paused jobs, models, colima, restore queue, memory
game-mode --version | --help
```

`on --dry-run` prints the plan and changes nothing. `off` (no flag) arms a staggered restore queue
(60/120/180/240 s… by job order, `GAMECONSOLE_STAGGER_SECONDS` overrides the step); `off --now`
resumes everything at once, and also flushes a pending queue when game mode is already off.

<h2 id="game-mode">🎮 游戏模式做什么 / What game mode does</h2>

| Step | Behaviour |
|---|---|
| Cron (optional) | Pauses **every** enabled job in `<HERMES_HOME>/cron/jobs.json` via `hermes cron cancel` + `hermes cron pause` (concurrently, max 4). No hardcoded job names. Already-disabled jobs are never touched. Per-job **protect** shield in the panel excludes a job. If `jobs.json` does not exist the cron step and guard are skipped (standalone use). |
| Custom task hooks (optional) | Runs `pause`/`resume` argv hooks from the user catalog for available, unprotected providers when `暂停定时任务` is on. Each hook is recorded as a `provider:<id>` job and reuses the same staggered restore queue, retries, sleep re-stagger, protect shield and failure banner. Hook commands use argv arrays (no shell), 30 s timeout; a failed pause is a warning and is not recorded; hooks do not arm a guard. |
| Guard (optional) | After pausing, a detached `--guard` process watches the cron and state directories (FSEvents + a 60 s safety tick). New or manually re-enabled unprotected jobs are paused within ~1 s and appended to `game-mode.json`. Runs until game mode is turned off. |
| Local agents (optional) | When `优雅退出本地 Agent` is on, sends graceful quit to catalog apps/CLIs that are currently running (never force-kills; never targets Game Console or its ancestors; quit apps are not relaunched on exit). A Hermes gateway managed by launchd (`~/Library/LaunchAgents/ai.hermes.gateway.plist`) is **unloaded with `launchctl bootout` instead of being killed**: otherwise launchd `KeepAlive` revives it seconds later and Hermes pushes "Gateway online" while game mode is still on. `launchctl bootstrap` reloads the plist on `off`. Off by default. |
| Models | Unloads every `llama-server` runner (exact basename) and Splash's engine (`splash serve-native`, display name `Splash`) plus its Python server wrapper (`python -m server.server … --binary … --serve-record …`). SIGTERM goes to servers, standalone engines and runners first; Splash servers stop their engines gracefully, and any survivor is SIGKILLed after 2 s, re-verifying path + start time (pid-reuse safe). Only the engine is counted as a loaded model; the server wrapper holds no weights. Unloaded models are **not** relaunched on exit (their launch arguments are not saved) — reload them on demand. |
| Colima | If `colima status` says it is running, runs `colima stop` (~10–20 s) and records `colima_stopped`. |
| State | `<HERMES_HOME>/state/game-mode.json`: `{version, on, since, paused_jobs:[{id,name}], colima_stopped, hermes_gateway_suspended, free_before, free_after}`. Written as soon as jobs are paused (before the slow model/colima work), so Ctrl-C or a crash never orphans paused jobs. The gateway flag is persisted before `launchctl bootout`, so a crash during the 5 s teardown still restores the gateway on `off`. |
| Restore | `off` resumes only jobs that game mode paused and that are still disabled; jobs resumed by the user or removed are skipped. `hermes cron resume` is never called on an already-enabled job (it would re-arm a stale `next_run`). A failed resume is retried (+30 s, 6 attempts), parked for an hour once, and then dropped with a log line and a restore-failure notice carrying the job id and the manual recovery entry (e.g. `hermes cron resume <id>`); once dropped, `off --now` can no longer restore it. A sleep gap >90 s re-staggers remaining dues. Local models are not relaunched by `off` — reload them on demand. |
| Adoption | Running `on` while a restore queue is still draining adopts those jobs; the queue file is kept until the new state is durable, so a failed `on` never loses them. `colima_pending` and `hermes_gateway_pending` are adopted too. On `off`, the Hermes gateway is restored immediately (not staggered); if `bootstrap` fails it is queued and retried by the worker alongside jobs/colima. |

Queue file: `game-mode-restore.json`; logs: `game-mode.log` / `game-mode-restore.log` (both rotate
to `.1` at 2 MB). Corrupt state/queue/jobs files are never silently discarded: unreadable
`jobs.json` aborts mutations, corrupt state is rejected and recoverable via `off`, corrupt queue is
moved to `game-mode-restore.bad`.

### Deliberately left alone: the Hindsight memory daemon

`python3.14` running `uvx hindsight-api` (Hindsight local_embedded memory) holds ~2.0 GB footprint
(1.1 GB RSS) plus a 47 MB text2date worker. Measured here on 2026-12-18: idle CPU **0.48–0.75 %**
and **~2250 wakeups/min** (3-day average 0.45 %, 19m58s CPU total), while the system still had
**91 % free memory and 0 swap**. Stopping it was tried in a 1.0.1 draft and reverted: Hermes starts
it synchronously on the next memory call, the last logged startup took ~85 s and one historical
start attempt timed out after ~600 s (`RuntimeError: Failed to start the Hindsight daemon`). On a
64 GB Mac the 2 GB saving is ~3 % with no memory pressure, so game mode never touches Hindsight.

<h2 id="panel">🖥️ 面板 / Panel</h2>

- Header: icon tile, `Game Console v1.4.3`, status pill (游戏模式 / 正常), refresh button and
  settings gear (top-right).
- Three gradient ring gauges (CPU / GPU / 内存) with rounded monospaced digits and 0.5 s spring.
- Meta chips: GPU 内存, Swap, colima 运行中/已停/未安装, 恢复排队 n.
- Primary action `进入游戏模式` (green) / `退出游戏模式` (blue); busy state shows the localized stage
  label (`暂停定时任务…`, `停止 colima（约 20 秒）…`, …). `立即恢复全部` appears when a restore queue
  is pending. Gauges keep refreshing while an action runs.
- 定时任务: every Hermes job with status dot (green enabled / orange paused by game mode / gray
  disabled), schedule or next-run time, shield toggle (protect = never pause). Paused custom task
  hooks appear as extra orange rows (`custom hook`). Scrolls above 4 jobs.
- 本地模型: model name + RSS (resident set size from `ri_resident_size`; Ollama `name:tag` resolved from manifests for `llama-server` blob
  paths, or GGUF filename minus extension; falls back to `llama-server`/`Splash`; hover shows the
  full executable path). 占用最高（当前用户）: top 3 CPU processes
  with one-click 结束 (SIGTERM; verifies the pid still belongs to the same executable path first).
  macOS denies `proc_pid_rusage` for processes owned by other users, so system/root daemons are not
  listed (the UI says so) rather than showing inaccurate numbers. Local-model sampling (CLI
  `status` and the panel) uses the same rusage-readable snapshot, so other-user model processes
  are neither counted nor listed and unload skips them too.
- 最近操作 log card; footer 退出 + `game-mode on | off | status`.

### Settings (gear icon)

Settings replaces the dashboard inside the same popover; the back arrow returns, and closing the
popover resets it to the dashboard. Preferences live in
`<HERMES_HOME>/state/game-console-settings.json` (shared with the CLI; missing/invalid values fall
back to safe defaults) and every change is saved immediately. The UI is available in 简体中文 and
English (or follows the system language). Every row in 游戏模式 and 采样与性能 has a short `?`
help dialog; 通用 rows have no help button. The only subtext is "下次登录生效 / Takes effect at
next login" under 登录时自动启动.

**游戏模式 / Game Mode**

- **暂停定时任务 / Unload local models / Stop colima / 优雅退出本地 Agent** — scope toggles; the
  first three are on by default, graceful agent quit is **off**. Disabling `暂停定时任务` skips
  `jobs.json`, the guard and custom task hooks; disabling `停止 colima` leaves the VM alone;
  disabling `卸载本地模型` leaves `llama-server` and Splash processes alone. Enabling
  `优雅退出本地 Agent` asks matching running apps/CLIs to quit gracefully (no force-kill, no
  auto-relaunch); cloud tasks are never touched. Scope changes apply
  the next time game mode is entered; restoring always honours what the state file says was
  actually changed.
- **错峰恢复 / Restore interval** — staggered restore on/off (default on), interval 30 / 60 / 120 s
  (default 60). Off makes `off` act like `off --now`. `GAMECONSOLE_STAGGER_SECONDS` still overrides
  the interval for CLI/tests.
- **超时提醒 / Timeout reminder** — off / 2 h / 4 h (default off). One in-app banner at
  `since + N hours`, scheduled by a one-shot timer (no periodic wakeups, no notification
  permission needed); survives panel closure and reschedules when language/setting changes.
- **恢复失败时通知 / Notify on restore failure** — on by default. When the restore worker
  permanently gives up on a job it posts a distributed notification and the app shows the same
  in-app banner (top-right, auto-dismisses after 10 s, full-screen-friendly) with the job id and
  the manual recovery command (`hermes cron resume <id>` or the hook's resume entry); the job has
  already left the restore queue so `off --now` cannot restore it.

**采样与性能 / Sampling & Performance**

- **开启 CPU 常驻采样** — label, `?` help button and Apple-style switch (off by default).
  `?` explains that it adds a small amount of energy use but makes the CPU reading instant.
  - Off: no timer while the panel is closed; the first CPU sample after opening has no delta, so
    the gauge shows `—` until the next refresh tick.
  - On: while the panel is closed a 1 s timer refreshes **only** the CPU baseline, so opening the
    panel shows CPU immediately. Stops while the panel is open. Measured cost: **+0.013 % CPU /
    +60 wakeups/min** (0.0137 % / 62 per min vs 0.00046 % / 2.3 per min).
- **面板刷新间隔 / Panel refresh interval** — 1 s / 2 s / 5 s (default 2 s), applied live while the
  panel is open; closed-panel behaviour is unchanged.
- **结束进程前确认 / Confirm before ending processes** — off by default; when on, 结束 asks for
  confirmation with the process name and PID.

**通用 / General**

- **登录时自动启动 / Launch at login** — writes/removes
  `~/Library/LaunchAgents/<bundle-id>.plist` for the current app path; takes effect at the next
  login, no `launchctl` subprocess needed.
- **界面语言 / Language** — 跟随系统 / 简体中文 / English (default system).
- **重置所有设置 / Reset all settings** — confirmation dialog; writes defaults (language back to
  system, resident CPU off, etc.). Game mode state and the login item are not changed.
- About footer: version + MIT + GitHub link (`GCProjectURL` in `Info.plist` — update this URL if
  your repository path differs before publishing).

### Notifications: why an in-app banner instead of system notifications

macOS's system notification API (`UNUserNotificationCenter`) requires authorization. On an ad-hoc
signed build (what `./build.sh` produces, and what most users building this project locally will
run), macOS rejects `requestAuthorization` without ever showing a permission prompt — the system
log records `didGrant: 0, hasError: 1`, and system notifications are not delivered. Relying on
`UNUserNotificationCenter` would therefore silently break reminders for local/ad-hoc builds.

Game Console uses a small borderless, non-activating `NSPanel` hosting a SwiftUI banner at the
top-right of the screen (just below the menu bar) instead:

- **No permission required** — nothing to approve in System Settings or Notification Center.
- Floats above full-screen games (`.canJoinAllSpaces` + `.fullScreenAuxiliary`), never steals
  keyboard focus, auto-dismisses after 10 seconds, with an `×` button to dismiss early.
- Used by both the **timeout reminder** (one-shot `Timer` at `since + N hours`; no periodic
  wakeups) and **restore-failure notices** (distributed notification posted by the restore worker).
- Trade-off: it is an in-app banner, not a Notification Center notification — it does not stay in
  Notification Center history and only appears while Game Console is running (the menu-bar app is
  normally always running). Users who sign the app with a real Apple Developer ID and prefer
  system notifications can swap the wrapper in `Sources/GameConsole/Notifier.swift`.

### Restore queue after sleep / reboot

Closing the lid sleeps the worker with the system: nothing is resumed while asleep. After wake
the worker sees a wall-clock gap > 90 s, logs `wake detected ... re-staggered N job(s)` and
re-schedules remaining jobs as `now + interval × (index + 1)` instead of restoring them in a burst.

If the Mac was shut down or rebooted while a queue was still pending, the queue file survives. On
the next Game Console launch, `rearmRestoreWorkerIfNeeded()` starts the existing restore worker
when (and only when) a readable queue has pending work, no game-mode state file exists, and no
worker is alive. It adds no timer or new restore path: the worker's `flock` single-instance lock,
game-mode-on check, and the op lock keep it from overlapping with manual `off --now` or the guard.

<h2 id="energy">⚡ 能耗设计 / Energy design (why it is not flagged as "using significant energy")</h2>

v0.2.3 spawned ~6 subprocesses every 5 s (panel open) or 30 s (closed) — including `top -l 2` (two
seconds of sampling each time) — and the LaunchAgent used `ProcessType Interactive`, blocking App Nap.

v1.0+ does **all sampling in-process** and spawns nothing while idle:

- CPU: `host_processor_info` tick deltas (wrap-safe 32-bit counters) displayed to 0.1%; samples
  shorter than 0.2 s reuse the cached value and gaps >15 s re-baseline (the 5 s refresh setting and
  resident 1 s ticks never produce a nil spike).
- GPU: IOKit `IOAccelerator` → `PerformanceStatistics` (`Device Utilization %` or legacy
  `GPU Activity(%)`, `In use system memory`); reads are throttled to ≥1 s (faster reads can
  report 0) and a light EMA (α = 0.4) keeps values steady; pct and memory always come from the
  same accelerator.
- Memory: `host_statistics64` (`HOST_VM_INFO64`): the gauge shows **used %** =
  100 − (free + inactive) / physical memory (`free_count` already includes speculative pages); the
  same available % feeds the CLI/log `free memory` figure. If the first host call fails the gauge
  shows `—`; a transient later failure keeps the last good value.
- Swap: `sysctlbyname("vm.swapusage")`.
- Processes / local models / colima: `libproc` (`proc_listallpids`, `proc_pidpath`,
  `proc_pid_rusage`, with `mach_timebase_info` conversion — on this host `ri_user_time` is 24 MHz
  ticks, 125/3 ns); argv is read for basename candidates (`splash`, `python*`, `llama-server`)
  during actions and in sampling for `llama-server`/`splash` display names; unload matching stays
  path/basename-based for `llama-server`.
- Process CPU% needs a ≥1 s window (short off-cadence refresh keeps the older baseline; >15 s gap
  re-baselines instead of showing an average over a long gap).
- Panel closed (default): **no timer and no sampling** — `JobStore` posts a cross-process
  distributed notification whenever `game-mode.json` is written or removed, and the menu-bar icon
  flips only on change. The icon is a single outline `gamecontroller` symbol (palette-tinted green
  in game mode; `contentTintColor` on a template status-item image renders blank on macOS 27), so
  its width never changes; state lives in the accessibility label. Open-panel sampling uses ONE
  process-table snapshot per 2 s tick (metrics + llama/colima detection + top-process CPU% delta).
- Panel open: 2 s cadence (tolerance 0.4 s); a safety net checks `popover.isShown` on every tick.
  A cached CPU sample fills the first frame, and a 250 ms fast re-prime supplies a fresh delta if
  the baseline went stale, so the gauge never waits a full tick or flashes `—` (launch also takes
  one baseline prime, and resident sampling shares the same serial queue).
- Gauge animation: a self-terminating 30 fps spring timer runs for 0.5 s only when a value
  changes (digits interpolate, ring follows); no SwiftUI `.animation`/`contentTransition` and no
  persistent display link.
- Popover: `.applicationDefined` + a global mouse-down monitor and app-activation observer close the
  panel on any outside click without activating the app, so opening it never steals focus from a
  fullscreen game.
- Menu-bar icon/tint are written only when they actually change; closed-panel updates touch only
  non-`@Published` state, so the hidden SwiftUI dashboard is never invalidated while idle.
- Detached children (`--guard`, `--restore-worker`, background `colima start`) are reaped via
  `DispatchSourceProcess` + `waitpid`, so the long-lived app never accumulates zombies.
- `runAndWait` uses `Process.terminationHandler` + semaphores instead of a polling loop.

### Measured energy (panel closed, no interaction)

Same Mac (M5 Pro, 64 GB), `proc_pid_rusage` sampling; old numbers include reaped child CPU (the
`top`/`ioreg`/`ollama ps` spawns), new numbers are parent-only (it spawns nothing).

| Version / mode | Window | CPU time | Avg CPU | Wakeups |
|---|---|---|---|---|
| v0.2.3 | 180 s | 0.5685 s (self 0.0159 + children 0.5525) | 0.316 % | 369 (122.9/min) |
| v0.2.3 | 300 s (self only) | 0.025 s | 0.0083 % | 517 (103.4/min) |
| v1.0.0 (G/C title) | 300 s | 0.045 s | 0.015 % | 29 (5.8/min) |
| v1.0.0 (icon-only) | 120 s | 0.0013 s | 0.001 % | 6 (3.0/min) |
| v1.0.0 (final audit) | 180 s | 0.0005 s | 0.0003 % | 4 (1.3/min) |
| **v1.1.0 default (resident CPU off)** | **180 s** | **0.0008 s** | **0.00046 %** | **7 (2.3/min)** |
| v1.1.0 resident CPU on | 120 s | 0.0165 s | 0.0137 % | 124 (62.0/min) |
| **v1.2.0 default (panel closed)** | **45 s** | **0.00029 s** | **0.00064 %** | **3 (4.0/min)** |
| **v1.3.0 default (panel closed)** | **60 s** | **0.0015 s** | **0.002 %** | **1 (1.0/min)** |
| **v1.4.0 default (panel closed)** | **60 s** | **0.0040 s** | **0.007 %** | **5 (5.0/min)** |

Open-panel energy (same Mac, panel left open, default 2 s refresh):

| Mode | Measurement |
|---|---|
| v1.1 SwiftUI `.animation` + `contentTransition(.numericText)` | 14.92 % CPU, 3160 wakeups/min (60 s) |
| v1.2–v1.4.0 without animation | 1.12 % CPU, 92 wakeups/min (30 s) |
| **current: timer-driven 0.5 s spring animation** | **4.25 % CPU, 622 wakeups/min** (20 s) |
| Settings page open | **0.001 % CPU, 4 wakeups/min** (30 s) |

On macOS 27, SwiftUI `.animation(_:value:)` / `.contentTransition(.numericText)` kept the display
link alive for the whole panel-open session (measured 8–24 % CPU / 1500–3600 wakeups/min even
with a 0.35 s duration). `GaugeAnimator` instead runs a self-terminating 30 fps spring timer for
0.5 s only when a value changes, then stops: comparable smoothness at ~4.25 % CPU while open and
no idle cost. `ProcessTable` reuses one path buffer and avoids NSString bridging in the hot loop
(`samplePanel` best ≈3.0 ms on ~700 processes). Settings still stops sampling while visible.

Compared with v0.2.3's real usage (app + spawned children): default idle CPU is ~700× lower and
wakeups ~50× fewer, with zero subprocess spawns. The opt-in CPU resident sampling costs about
**+0.013 % CPU and +60 wakeups/min** (≈0.016 % total CPU, wakeups ~62/min) — small but not zero,
which is why it is off by default and documented in the help dialog. Footprint is ~14–20 MB.

`measure_energy.py <pid> [seconds]` reproduces a row. Note that a popover open/close causes a
one-off SwiftUI teardown burst; idle steady state is the number above.

<h2 id="verify">🧪 构建、测试与验证 / Build, test, verify</h2>

```bash
cd GameConsole
swift test                          # 220 XCTest cases (incl. stress + perf budgets)
python3 scripts/sandbox_e2e.py      # 14 isolated CLI scenarios (temp HERMES_HOME + fake tools)
python3 scripts/stress_e2e.py       # 5 extra hostile-env CLI scenarios (unicode/space/read-only/...)
./build.sh                          # release build + app bundle + ad-hoc codesign
python3 scripts/measure_energy.py <pid> 300
```

Test coverage highlights: pause-all-enabled / skip-disabled / protect; idempotent on/off; dry run
mutates nothing; fake `llama-server` process killed; fake Splash server + engine killed while
lookalike `splash`/`python3` processes survive; fake colima stop/start; guard pauses newly
added jobs, ignores disabled ones, re-pauses manually re-enabled jobs, waits for the op lock during
`off`, rolls back if game mode turns off mid-pause; adoption keeps queue on failure; unreadable
`jobs.json` aborts `off`/flush without clearing state; missing `jobs.json` works standalone and
skips the guard; `off` tolerates jobs.json disappearing; corrupt state/queue/protect handling;
restore queue stagger, sleep re-stagger, retry, parking, permanent-failure removal; duplicate job
ids never poison queues; rollback resume failures are re-queued; CPU/GPU/memory pure helpers and
resident CPU priming. Complex scenarios: 8-combination scope matrix; seeded randomized
job/scope/settings on/off cycles; unicode + space `HERMES_HOME`; read-only state dir;
hostile/corrupt settings + full choice matrix round-trips; duplicate/shuffled queue adoption;
two concurrent `turnOn` calls serialized by the op lock; perf budgets and `baseName` edge cases;
reboot re-arm (spawns for pending queue, skips live worker, skips game-mode-on/empty queue);
Splash argv signatures (App/Homebrew/source paths), sampler showing only the engine and not its
Python server wrapper; **agent catalog** (all 32 providers present, merge/override/replace,
hostile input/caps, corrupt fallback, hook availability); **custom hooks** (pause/restore,
protected skip, pauseCron off skip, pause failure non-fatal, retry queue + flush, worker without
jobs.json, adoption without re-pause, permanent-failure hint); **graceful quit** (default off,
dry-run plan-only, opt-in CLI termination, app/process matcher, ancestor exclusion).

Test safety for contributors: unit fixtures disable model unloading by default, the four unload
tests skip when a real local model is running, custom-catalog tests use `replace_builtin` so they
never target real apps/CLIs, and `sandbox_e2e.py` aborts instead of touching live models unless
`GAMECONSOLE_E2E_ALLOW_UNLOAD=1` is set deliberately. Quit Splash/Ollama models before running the
unload tests to exercise them.

## Verification log (v1.4.0, 2026-12-19, this Mac)

- `swift test`: **107 tests, 0 failures** (was 106; 1 new `parseGPUStats` non-finite regression
  test; all 107 ran once the local model was idle, including the 4 host-model unload tests);
  `sandbox_e2e.py`: **13/13** (new scenario 13 covers custom task hook pause/resume + opt-in
  graceful CLI quit); `stress_e2e.py`: **5/5**.
- Agent catalog: all 32 built-in providers verified present/unique; merge, id override,
  `replace_builtin`, corrupt-file fallback, malformed-id drop, unknown-kind coercion, 64-provider
  cap and executable availability covered by tests. Built-ins contain no unverified shell hooks.
- Custom task hooks verified end-to-end: pause/restore state + status row, pauseCron-off skip,
  protect shield skip, failed pause non-fatal/not recorded, resume retry queue + flush, worker
  resume with no `jobs.json`, adoption without duplicate pause, permanent-failure manual hint;
  fake CLI graceful quit is default-off, dry-run plans only, and opt-in sends SIGTERM without
  force-killing (process/ancestor matching unit-tested; app matching pure-tested to avoid touching
  the user's installed Claude/ChatGPT/Doubao apps).
- Settings UI screenshot (v1.4.0, zh): new `优雅退出本地 Agent` toggle + `?` fits with all existing
  rows, three sections and footer inside the popover; no clipping. Settings JSON round-trip and
  backward-compatible default (off) covered by tests.
- Sampling & gauge polish: CPU now displays 0.1% and tolerates short/stale windows (no `—`
  flash or 5 s-refresh nil bug); GPU reads are throttled ≥1 s with α = 0.4 EMA (18–34 % jitter →
  16–18 % steady in the probe); memory shows real used % from `host_statistics64`
  (probe: 43 % used / 57 % available instead of constant 90) and colors are inverted accordingly.
  First panel frame uses cached CPU; stale baselines get a 250 ms fast re-prime. The 0.5 s ring +
  digit spring is driven by a self-terminating timer (no persistent SwiftUI display link).
  Local Models rows show the model name: Ollama blob paths resolve to `name:tag` through the
  manifests (`manifests/` + `manifests-v2/`, cached, read-only), direct GGUF paths drop the
  extension; Splash falls back to its model filename or `Splash`.
- Efficiency: production Swift **5,220 lines** (+750 vs 1.3.0, including the 32-provider JSON
  catalog, hook/quit engine and sampling/UI polish); closed-panel 60 s after panel use =
  **0.0028 s CPU / 14 wakeups / ~29 MB footprint**; open panel (20 s) = **4.25 % CPU / 622
  wakeups/min**; no idle timers beyond the 0.5 s animation bursts (`status()` only loops the few
  paused entries; catalog parsing runs on actions only).
- Final multi-agent QA fixes: non-finite/huge GPU stats no longer trap in `parseGPUStats`;
  confirmed End uses the remembered `ProcSample` (path still re-verified) so a vanished
  top-process row cannot silently cancel it; animated gauge digits clamp to 0–100 %; the Ollama
  catalog honors `OLLAMA_MODELS`, picks a deterministic alias when tags share a blob, and backs
  off negative rescans to 60 s; GPU/timing-sensitive unit tests skip or degrade gracefully on
  hosts without GPU stats; notification banners move below the open dashboard instead of covering
  its refresh/gear controls.

## Verification log (v1.3.0, 2026-12-19, this Mac)

- `swift test`: **79 tests, 0 failures** (was 75); `sandbox_e2e.py`: **12/12** (scenario 2 now
  includes a fake Splash server + engine and counts 2 model engines, not the wrapper);
  `stress_e2e.py`: **5/5** hostile environments.
- Splash detection/unload: unit tests cover `splash serve-native` engines (App + Homebrew paths),
  `python -m server.server … --binary … --serve-record …` servers, lookalike rejection, dry-run
  plan-only, and Sampler showing `Splash` engine RSS without the wrapper.
- **Real Splash 1.8.1 test**: started `splash serve` with the 35B model on port 8099; `game-mode
  status` reported `loaded models: 1 local model runner(s)`; a sandboxed `game-mode on` (fake
  Hermes/colima) unloaded the server + engine in **0.54 s** (`unload models: ok (2 killed)`), free
  memory went **51 % → 87 %**, both PIDs were gone and status then showed `loaded models: none`.
  This Mac is on AC power during the run.
- Open-source portability: Splash rules are argv-based (no `/Applications` or Homebrew path
  assumptions); `scripts/install.sh --login` reads the bundle id from `Info.plist` for the
  LaunchAgent label; test isolation prevents `swift test` from unloading real models.
- Efficiency unchanged: closed-panel 60 s (settled, PID 38868) = **0.0015 s CPU / 1 wakeup /
  ~14 MB footprint**; `llama-server` sampling stays path-only; only rare `splash` candidates read
  argv. Unit fixtures no longer touch the real process table for model unloading.

## Verification log (v1.2.0, 2026-12-19, this Mac)

- `swift test`: **75 tests, 0 failures**; `sandbox_e2e.py`: **12/12**; `stress_e2e.py`: **5/5**
  hostile environments (unicode/space home, corrupt settings, read-only state dir, spaced fake
  colima + scope, 5 repeated cycles).
- Efficiency pass: production Swift **5,106 → 4,422 lines (-13.4 %)**; open dashboard
  **14.92 % → 1.12 % CPU (13.3×)** and **3160 → 92 wakeups/min (34×)**; settings-open **0.001 %**
  (timer stopped); closed idle 45 s = **0.00029 s CPU / 3 wakeups**; `samplePanel` best 3.1 ms.
  Root cause of the open-panel burn was the SwiftUI numeric-text transition keeping the display
  link at ~52 Hz; removed along with the redundant per-process path buffer allocations and
  NSString bridging.
- UI pass: concise `?` help texts in both languages; "下次登录生效" restored only under
  登录时自动启动; all other rows have no subtext; settings screenshots re-verified (zh).
- Settings UI (screenshots): all three sections fit in the popover without clipping; toggles,
  segmented pickers, language menu and alerts all respond; English switch re-renders both settings
  and dashboard immediately (no leftover Chinese outside the 简体中文 option); reset shows a
  confirmation dialog and writes defaults; login item toggle removes and recreates the LaunchAgent
  plist with the current app path; "结束进程前确认" shows name + PID and Cancel leaves the process
  running; `game-console-settings.json` matches every UI change.
- Engine settings tests: scope toggles skip cron/guard, colima stop and model unload as configured;
  `staggerSeconds` is honoured and the env override still wins; `staggeredRestore=false` turns
  `off` into an immediate restore; missing/unknown settings fields normalise safely.

## Verification log (v1.1.0, 2026-12-18/19, this Mac)

- `swift test`: 57 tests, 0 failures. `sandbox_e2e.py`: 12/12 scenarios pass.
- Standalone CLI with a fresh `HERMES_HOME` and nonexistent `HERMES_BIN` / colima (path with
  spaces): `on --dry-run`, `on`, `status`, `off --now` all exit 0; `skip Hermes cron not found`,
  no guard spawned, state written and cleared; a live `llama-server` runner was unloaded.
- UI via screenshots: header refresh + gear fit; settings page shows the row with `?` and blue
  switch; `?` opens the explanation alert and `知道了` dismisses it; back arrow returns to the
  dashboard; setting persists via `UserDefaults` across app restarts; with resident CPU on, CPU
  shows a number 0.35 s after opening; outside click (desktop / another app) closes the panel
  without activating Game Console; clicking the menu-bar icon toggles open → closed → open → closed
  deterministically.
- Live game-mode on/off (real Hermes, 3 jobs) still verified: `on` pauses all enabled jobs and
  `off --now` restores them; state returns to `mode: normal`, no guard/worker left running.

## Adversarial review fixes (1.0.0 era)

An independent review of the rewritten source found no crash-level defect but several high/medium
edge cases; all fixed and covered by `Tests/GameConsoleTests/RegressionTests.swift`:

1. **Adoption data loss** — the restore queue is no longer deleted until the new state is written;
   a failed `on` leaves adopted jobs tracked.
2. **Unreadable `jobs.json` treated as empty** — new `loadJobsChecked()` returns nil for missing or
   corrupt; `off`, `flushQueue`, the worker and the guard abort/skip instead of dropping jobs.
   (v1.1.0: a *missing* `jobs.json` means Hermes is not installed; mutations proceed as standalone.)
3. **Lock fd inheritance** — lock files open with `O_CLOEXEC`.
4. **State written late** — interim state persisted immediately after pausing; guard spawn failure
   returns non-zero; re-running `on` re-arms a missing guard.
5. **Guard dropping untracked pauses** — paused-but-unrecorded ids stay in `guardPendingJobs` across
   lock contention / save failures; resumed if game mode turns off.
6. **Worker slow tick mistaken for sleep** — `lastTick` and due/retry timestamps are taken after
   blocking work.
7. **Failed `off --now` / flush** — failures are re-queued with a worker instead of clearing state.
8. **Worker child orphans** — `stopWorker` kills the worker process group; adoption keeps
   `colima_pending`.
9. **Corrupt queue** — strict decode; moves to `.bad`.
10. **State existence vs readability / `on:false`** — decode/validation fixes in on/off/guard/worker.
11. **Guard vs manual re-enable** — any enabled unprotected job is paused.
12. **Zombie accumulation** — detached children reaped (`ChildReaper`).
13. **Protect toggle race** — `setProtected` takes the op lock; UI ignores repeat clicks per job.
14. **Top-process staleness / pid reuse** — baseline resets after >5 s gap; rows cleared on open;
    terminate verifies `expectedPath`.
15. **Status probe raced the worker lock** — liveness from pid file + process path.
16. **Blocking work on main thread / polling** — `engine.status()` moved to the sampling queue;
    `runAndWait` uses termination handlers + semaphores.
17. **Permanent resume failure loop** — second park cycle removes the job with a manual-resume log.
18. **CLI strictness** — `status`/`--help`/`--version` reject extra args with exit 2.
19. **Log growth / accessibility** — logs rotate at 2 MB; accessibility labels throughout.

Second audit (v1.1.0 era): duplicate job ids deduped at ingestion and in state/queue decoding;
failed rollback resumes queued; dry-run no longer spawns a guard; guard takes the op lock before
pausing; worker/guard/lock pid identity checks; exact `llama-server` matching + start-time
verification; CPU baseline staleness, short-window process deltas, 32-bit wrap, GPU pairing,
memory fallback, colima matching, focus stealing, shield failure reporting, and popover dismissal
all fixed (tests in `HelperTests.swift` / `RegressionTests.swift` / `WorkerGuardTests.swift`).

## Upgrade notes from v0.2.3

- Old `~/.hermes/scripts/game-mode.sh` and `game-mode-restore.py` were removed (copies in
  `~/Apps/GameConsole-v0.2.3-archive/scripts/`).
- `--full` and `--hide` are gone: colima is handled automatically and the Hermes window is never
  touched (hiding it never worked — the app re-showed itself within ~8 s).
- Old `game-mode.json` / `game-mode-restore.json` formats are still readable.
- LaunchAgent no longer sets `ProcessType Interactive`.

<h2 id="changelog">📝 版本记录 / Version log</h2>

Release version is `CFBundleShortVersionString` (`1.4.3`); `CFBundleVersion` is a monotonic build
number (currently `8`) that increments with every build.

### 1.4.3 — 2026-12-30

Three adversarial-review follow-up batches (49 review items) plus a version sweep:

- **P1 (14 items) — durability & safety**: `on`/`off`/flush validate and read before any side
  effect, confirm the restore worker is stopped before touching jobs/colima/gateway and re-arm it
  when a later step fails; `on` persists state before pausing and records each pause/hook result;
  the guard re-reads state under the op lock and obeys the session's recorded choice; the worker
  commits a delta under the op lock with per-item progress and an exit flush; failed deletes are
  failures; unreadable locks fail closed (free/busy/error) and signals re-verify identity before
  every TERM/KILL; the protect list is validated and applied to hook providers even without
  `jobs.json`; colima/gateway restore duties are persisted before the side effect and cleared only
  after verified success; hook argv is preserved verbatim; the CLI resolves commands the same way
  detection does (PATH only, no cwd fallback).
- **P2 (26 items) — concurrency, reads, CLI & sampling**: worker stop checked before side effects;
  corrupt state/queue/jobs distinguish missing/corrupt/I/O errors with strict numeric bounds;
  gateway probe is loaded/absent/unknown with write-before-bootout; `status` lists service-only
  pending work and exits non-zero on unknown critical state; corrupt protect fields and same-name
  double shields fixed; settings are saved before the UI publishes them; synchronous hooks run in
  their own process group with bounded cleanup; sampling uses `(free_count + inactive_count)` and a
  paired per-device GPU cache reset on device change/stale/failure; Colima requires instance
  evidence; per-process CPU baselines are keyed by start time; manual termination reports `exited`
  only after observing exit.
- **P3 (9 items)**: CLI argument-shape validation before dispatch (empty arguments and extra
  internal `--guard`/`--restore-worker` arguments exit 2); `parseGPUStats` rejects values at 2^64
  instead of trapping in `UInt64(_:)`; `rssBytes` now reports `ri_resident_size` (real RSS);
  CLI `status` and the panel share one process snapshot, so other-user models whose rusage is
  denied are consistently skipped by sampling and unload; the Ollama name cache expires after 60 s
  so renamed/deleted/multi-alias manifests refresh; an `enabled=true` job with stale `paused_at`
  markers shows active in the dashboard like the engine treats it; the timeout reminder, README,
  Contract docs and `off` output state that unloaded local models must be reloaded on demand
  (restore covers tasks, colima and the gateway); permanent restore-failure notices carry the job
  id and the working manual entry (`hermes cron resume <id>` or the hook entry) instead of the
  ineffective `off --now`; the restore log completes short writes and retries EINTR, recording
  failures; the worker's wake-gap re-stagger is recorded in the tick delta so the merged queue
  keeps the new due/attempts (jobs are not resumed immediately after a sleep gap).
- Verified: 220 unit tests (97 new since 1.4.2), 14/14 sandbox e2e, 5/5 stress e2e, release build
  0 warnings. Production Swift 8,043 lines.

### 1.4.2 — 2026-12-25

- Review follow-up fixes (independent review of the v1.4.1 tree):
  - `off --now` now passes the real `colimaPending` into the retry queue when job resumes also
    fail, so a failed colima start is no longer dropped.
  - If `launchctl bootout` fails while the gateway is still loaded, `hermes_gateway_suspended` is
    rolled back to its previous value (the write-before-bootout crash-safety ordering stays).
  - The guard rollback path for a missing state file takes the operation lock before resuming;
    `stopWorker` now reports whether the worker was confirmed stopped, and `on`/`off`/queue flush
    abort with state and queue untouched when it cannot be.
  - The restore worker holds the operation lock only for its short file critical sections, never
    across colima/gateway/Hermes work.
  - `JobStore` no longer writes an empty state/queue file when JSON encoding fails, and `writePID`
    retries partial writes.
- Docs & localisation: README test counts and gauge-animation wording corrected; English UI no
  longer shows Chinese tooltips/accessibility labels in the header buttons and menu-bar icon;
  `install.sh --login` warns on stderr when `launchctl bootstrap` fails.
- Verified: 123 unit tests (8 new), 14/14 sandbox e2e, 5/5 stress e2e, release build 0 warnings.
  Production Swift 5,521 lines.

### 1.4.1 — 2026-12-21

- Fixed the launchd/Hermes mobile notification bug: with **Quit local agents gracefully** on, the
  gateway was killed with SIGTERM, launchd `KeepAlive` revived it ~5 s later, and Hermes pushed
  "Gateway online — Hermes is back and ready" to the phone while game mode was still on.
- `HermesGateway` now detects the user LaunchAgent `~/Library/LaunchAgents/ai.hermes.gateway.plist`,
  unloads it with `launchctl bootout gui/<uid>/ai.hermes.gateway` (so KeepAlive cannot revive it),
  records `hermes_gateway_suspended` in `game-mode.json` **before** bootout, and reloads it with
  `launchctl bootstrap` when game mode ends. Generic agent-quit excludes the `hermes` process
  provider while the gateway is launchd-managed so it can no longer fight launchd.
- Gateway restore is immediate on `off` (not staggered), retries via `hermes_gateway_pending` in
  the restore queue/worker if bootstrap fails, and is adopted by `on` when a previous restore is
  still pending. `status` prints `Hermes gateway: suspended (launchd)`; progress shows
  `Suspending Hermes gateway…`; settings help explains the behaviour.
- Verified: 115 unit tests (8 new in `HermesGatewayTests`), 14/14 sandbox e2e (new scenario 14
  covers launchd gateway bootout/bootstrap), 5/5 stress e2e, real-launchd dummy service test
  (KeepAlive stayed down >4 s after `on`; bootstrap restored it on `off`), release build 0 warnings.
  Production Swift 5,451 lines.

### 1.4.0 — 2026-12-19

- Agent compatibility & settings generality: built-in JSON catalog of 32 local/agent products
  (Claude Cowork, ChatGPT Work, Gemini, Perplexity Comet, Microsoft Copilot, Manus, 豆包工作,
  Kimi Work, WorkBuddy, QoderWork, 纳米 Work, LobsterAI, Claude Code, Codex, Cursor, Cline,
  Windsurf, Trae, OpenCode, Google Antigravity, Gemini CLI, Kimi Code, GitHub Copilot Agent,
  Hermes, OpenClaw, Ollama, LM Studio, Jan, Power Automate Desktop, Zapier, Make, Splash).
- User catalog `<HERMES_HOME>/state/game-mode-agents.json`: merge/override/`replace_builtin`,
  strict validation, corrupt fallback, and argv-array `pause`/`resume` task hooks. Hooks reuse the
  existing `provider:<id>` pseudo-job path through the staggered restore queue/worker, retries,
  parking, sleep re-stagger, protect shield, status rows and failure banner; no shell, 30 s timeout.
- New Settings toggle **优雅退出本地 Agent / Quit local agents gracefully** (default off): sends
  graceful quit to detected local apps/CLIs (never force-kills, never targets Game Console or its
  ancestors, no auto-relaunch); cloud-hosted tasks are explicitly untouched. Help text and README
  explain that hooks run once on entry (no guard) and that cloud SaaS APIs are not called.
- Added comprehensive tests (107 unit, 13 e2e, 5 stress), settings UI screenshot verification, and
  README compatibility matrix/hook schema. Production Swift **5,220 lines**; closed-panel 60 s
  **0.0028 s CPU / 14 wakeups / ~29 MB** (after panel use); open panel **4.25 % CPU / 622
  wakeups/min** with the 0.5 s spring animation. Sampling fixes: CPU 0.1% / short-window cache /
  15 s stale tolerance, GPU ≥1 s throttle + α 0.4 EMA, memory used % from `host_statistics64`,
  cached first frame + 250 ms fast re-prime; Local Models rows show the resolved model name
  (e.g. `qwen3-embedding:0.6b`) instead of the engine executable.

### 1.3.0 — 2026-12-19

- Added **Splash** local-model support: detects `splash serve-native` engines (App, Homebrew and
  source installs; shown as `Splash` with engine RSS) and `python -m server.server … --binary …
  --serve-record …` server wrappers. Unload sends SIGTERM to servers/runners/standalone engines
  first, lets Splash servers stop their engines gracefully, then SIGKILLs survivors after
  re-verifying pid + path + start time. Lookalike processes are ignored.
- CLI/diagnostic wording now says local models (`loaded models: N local model runner(s)`, `unload
  models: ok`); dry-run counts local model processes; local-model rows hover shows the executable
  path; settings help names both llama-server and Splash.
- Open-source portability/safety: `scripts/install.sh --login` takes the LaunchAgent label from
  `Info.plist`; unit-test fixtures disable model unloading by default and unload tests skip while
  real models run; `sandbox_e2e.py` refuses to unload live host models unless
  `GAMECONSOLE_E2E_ALLOW_UNLOAD=1`; e2e scenario 2 covers fake Splash server/engine.
- Tests: **79 unit tests, 0 failures**; 12/12 e2e; 5/5 stress; real Splash 1.8.1 unload verified
  (0.54 s, free memory 51 % → 87 %). Production Swift **4,470 lines** (+48 vs 1.2.0 for Splash
  detection/unload; fixtures stay in tests); closed-panel 60 s **0.0015 s CPU / 1 wakeup**.

### 1.2.0 — 2026-12-19

- Settings page expanded: game-mode scope toggles (cron / models / colima), staggered restore +
  interval (30/60/120 s), timeout reminder (off / 2 h / 4 h), restore-failure notifications,
  panel refresh interval (1/2/5 s), confirm before ending processes, launch at login, UI language
  (system / 简体中文 / English), reset all settings, version + MIT + GitHub link.
- Preferences moved to one shared JSON file (`game-console-settings.json`) read by both app and
  CLI; core game mode honours scope and restore settings; restore worker posts a distributed
  notification on permanent failure; reminders use an in-app banner + one-shot timer (works for
  ad-hoc signed builds without notification permissions).
- Tests: 62 unit tests (was 57), 12 e2e scenarios; full settings UI verified in both languages.
- Performance/test update: removed the SwiftUI numeric-text animation that pinned the display
  link at ~52 Hz while the panel was open (14.92 % → 1.12 % CPU, 13.3×; 34× fewer wakeups);
  settings page stops the refresh timer (0.001 % CPU); reused process path buffers; added 13
  tests (75 total) and `scripts/stress_e2e.py` (5 hostile-environment CLI scenarios); production
  Swift 4,422 lines; restored "下次登录生效" subtext and shortened all `?` help texts; app launch
  now re-arms the existing restore worker for a persisted queue after reboot (one stat when no
  queue exists, no new timer/restore path).

### 1.1.0 — 2026-12-19

- Fix: popover now closes when clicking anywhere outside (global mouse monitor + app-activation
  observer, `.applicationDefined` behavior; no focus stealing; status-icon click toggles reliably).
- New: settings gear (top-right, refresh stays to its left) → **开启 CPU 常驻采样** with `?` help
  dialog and Apple-style switch; opt-in 1 s CPU baseline while closed for instant CPU readings;
  persisted; measured cost +0.013 % CPU / +60 wakeups/min vs ~0.0005 % / 2.3 wakeups/min default.
- Open-source readiness: Hermes/colima/llama-server are all optional with graceful fallbacks;
  better PATH/binary discovery; `scripts/install.sh` (optional `--login`); MIT `LICENSE`;
  `.gitignore`; GitHub Actions CI; README install/config/compatibility docs.
- Tests: 57 unit tests (was 53), 12 e2e scenarios, live standalone + UI verification.

### 1.0.0 — 2026-12-18

Full rewrite: one Swift binary (menu-bar app + CLI), adaptive cron pause/guard/restore, in-process
sampler, native-glass SwiftUI dashboard, icon-only menu bar (no live G/C title; 0.0003 % idle CPU,
1.3 wakeups/min), 53 unit tests + 12 e2e scenarios + live verification. Root causes fixed:
subprocess-spawning sampler caused the "using significant energy" flag; hardcoded two-job pause
list was not adaptive; process CPU ticks were 24 MHz mach ticks (converted via `mach_timebase_info`).

### 0.2.5 — 2026-12-12

Launch at login via `~/Library/LaunchAgents/<bundle id>.plist` (this build:
`com.gameconsole.app.plist`; both the app toggle and `install.sh --login` read the bundle id
from `Info.plist`).

### 0.2.4 — 2026-12-12

`game-mode on` no longer hides the Hermes window by default (the app re-showed itself within ~8 s;
hiding was cosmetic and could steal focus).

### 0.2.3 — 2026-12-10

Bug-hunt pass over the shell script (dry-run deleted the restore queue, failed pause left jobs
orphaned, already-active jobs were resumed, failed resumes were dropped, corrupt queue crashed the
worker, in-flight runs were not cancelled).

<h2 id="license">📄 License</h2>

MIT — see [LICENSE](LICENSE).

<h2 id="feedback">💬 欢迎、建议与反馈 / Welcome, Suggestions & Feedback</h2>

**English** — Welcome, and thank you for trying Game Console! Suggestions, bug reports and feature ideas are all welcome — please open an issue on GitHub or email **[shenghaoyu766@gmail.com](mailto:shenghaoyu766@gmail.com)**. Tell me what works, what feels off, and what you'd like to see next; every piece of feedback helps make the project better.

**中文** — 欢迎使用 Game Console，也感谢你的关注！如果你有任何建议、想法或遇到问题，欢迎在 GitHub 提交 Issue，或发邮件至 **[shenghaoyu766@gmail.com](mailto:shenghaoyu766@gmail.com)**。无论是好用之处、体验不佳的地方，还是希望增加的功能，都很期待听到你的反馈——每一条建议都会帮助这个项目变得更好。