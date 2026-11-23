# hc runtime backend

hc is an experimental session-provider backend for herdr-core, the terminal core under Herdr.app.
It provides task terminals while Treehouse continues to provide git worktrees, the same split tmux uses.
herdr-core is not Herdr 1: the `herdr` backend ([`herdr-backend.md`](herdr-backend.md)) talks to the `herdr` multiplexer, and the two share no socket, id space, or CLI.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared selection and metadata semantics.
This page owns operator setup and supported limits; the adapter header in `bin/backends/hc.sh` explains implementation decisions.
[`verification/runtime-backends.md`](verification/runtime-backends.md#hc) records what was exercised against a real core.

## Setup

Prerequisites:

- Herdr Core at version 0.1.14 or later, self-identifying as `hc x.y.z`, and a core speaking protocol generation 1.
  The adapter is tested from 0.1.14 (the floor) through 0.1.22.
  A newer version is not refused by number; the schema check below refuses one whose API no longer matches.
  The container check also reads `hc schema` and refuses a core that does not declare every method and error kind the adapter uses, naming each one it lacks.
  Binary resolution uses an executable `FM_HC_BIN` override first, then `herdr-core` on `PATH`, then the `hc` alias.
  `hc` starts its own core on first use.
  [`bin/fm-install-hc.sh`](../bin/fm-install-hc.sh) owns installation usage and the checksum-verified release pin; updates remain operator-run.
- `jq` for JSON responses.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).

Select hc explicitly with local `config/backend` containing `hc`, `FM_BACKEND=hc` for one launch, or an explicit request to Firstmate.
An explicit setting always wins; see "Runtime auto-detection" below for when hc is also selected automatically.

The core a task lands on is the one `HC_SESSION` names when the task is spawned, or hc's `default` session when it is unset.
The Herdr app shows the terminals of the session it bound at launch, `default` unless the app was started with a different `HC_SESSION`.

## Runtime auto-detection

hc is auto-detected only on the Herdr app's terminal-level signal, never on bare `HC_TERMINAL_*` markers: hc stamps them into every process an hc terminal starts, and an app-created terminal's env is deliberately identical to any other hc terminal's - the app sends `TERM_PROGRAM=herdr` in its `terminal.run` call, but the core's `child_env` normalizes that to `ghostty` for every child, app-created or not.
What marks a terminal as the app's is its core-side record: the app stamps `herdr.space`/`herdr.tab` labels on every terminal it creates, and a non-empty `herdr.space` is the exact condition under which the app projects a terminal into its window.
[Backend selection order](configuration.md#backend-selection-order) owns precedence; this section owns the app-terminal signal.

Exactly one signal selects hc, after every other surface marker has had its say:

- `app-terminal`: this process's own `HC_TERMINAL_ID` terminal carries a non-empty `herdr.space` label in its core's record.
  The check is read-only and gated: a unix connect must first prove `HC_TERMINAL_SOCKET` live, because `hc` starts a core on contact with a missing socket and a bare `hc get` could create state; then one `hc get` reads the label through the resolved binary.
  Missing markers, a dead socket, a missing or unusable `hc`/`jq` toolchain, a `get` failure, or an empty label are all a miss, never a detection.

A live `herdr-app.sock` or an open window is deliberately not a signal: every process on the host can see it, so it cannot tell a Firstmate inside an app terminal from one on a bare shell while the window happens to be open elsewhere.
Live testing against the real app confirmed the ambiguity - marker-less processes selected hc solely because a window existed - so only the terminal-level claim above can auto-select hc.
A captain who wants a shell outside the app to spawn hc workers sets `config/backend`, `FM_BACKEND`, or `--backend` explicitly.

The signal binds the core a spawn would actually reach, the `HC_SESSION` (else `default`) session, and requires it to be running already, because the adapter's container ensure starts a missing core and detection must never start one.
`bin/fm-backend.sh` resolves that core's socket without calling `hc`: an `FM_HC_SOCKET` pin, else `$XDG_RUNTIME_DIR/herdr-core/<session>.sock` when `XDG_RUNTIME_DIR` is set, else `${XDG_STATE_HOME:-~/.local/state}/herdr-core/<session>/<session>.sock`, the layout measured on hc 0.1.14.
`app-terminal` additionally requires `HC_TERMINAL_SOCKET` to be that same socket, so a labeled terminal on some other core never steers a spawn.
The app shows the session it bound at launch, so a captain whose app runs a session other than `default` sets the same `HC_SESSION` for Firstmate or selects hc explicitly.

An explicit `--backend`, `FM_BACKEND`, or `config/backend` always wins over detection.
Inside the classic Herdr TUI, `HERDR_ENV=1` wins before the app signal is consulted, so the `herdr` backend keeps its behavior; inside tmux, `$TMUX` wins the same way, so a marker-less or contradictory process on either surface never sees the app check at all.
A contradictory marker set (for example another surface's marker alongside the app's) keeps the earlier surface's verdict rather than switching - ambiguous input means no automatic switch.
When a live hc terminal is present but no usable hc toolchain resolves (an executable `FM_HC_BIN`, or `herdr-core`/`hc` on `PATH` reporting `hc x.y.z` at or above the adapter's verified minimum, plus `jq` - the same version gate the spawn's container check applies), detection does not switch and a notice names the missing piece instead; a bare terminal marker set is still never a detection.
An auto-detected hc prints a stderr notice naming the winning signal and how to opt out; [Task shape and metadata](#task-shape-and-metadata) owns its task record.

Auto-detected hc spawns carry the same `herdr.space`/`herdr.tab` labels an explicit hc spawn does, so workers appear in the captain's window without the app ever being started by Firstmate.
The app is local GUI presentation only; detection reads the terminal's core-side label without requiring a live app window, so a surviving labeled terminal can still select hc after the GUI closes.
Nothing here changes the remote `herdr` path.

Two limits apply to auto-detection specifically:

- An auto-detected hc launches secondmates on hc; set `config/backend` to pin that choice.
  Liveness respawns a secondmate on the backend recorded in its meta.
- Away-mode supervisor discovery and hc refusal are owned by [Away-mode supervisor backend](configuration.md#away-mode-supervisor-backend-fm_supervisor_backend--fm_supervisor_target).

## Task shape and metadata

Each task is one hc terminal running the user's login shell in the project directory, started with `--outlive-parent --no-notify`.
Herdr.app nests a terminal under its parent, so the task gets `--parent <address>` of the terminal that launches it: the terminal Firstmate runs in for the primary home, and the secondmate's own terminal for a secondmate's workers.
Firstmate reads that address from `HC_TERMINAL_ID` and uses it only when the terminal exists in the task's session and is this home's launcher, meaning the captain's own terminal for the primary home or `firstmate.task=fm-<id>` for secondmate `<id>`.
When the address is missing, belongs to another home or core, or cannot be read, the task gets `--no-parent` and sits at the top level.
`--outlive-parent` keeps a task running when its parent exits.
The terminal carries these labels:

| Label | Value | Purpose |
| --- | --- | --- |
| `firstmate.task` | `fm-<id>` | Task identity checked before input or close. |
| `firstmate.home` | `<hometag>` from `bin/fm-backend-hometag-lib.sh` | Keeps two homes with the same task id apart. |
| `firstmate.role` | `ship`, `scout`, or `secondmate` | Task kind, for grouping in Herdr.app. |
| `firstmate.owner` | `main`, or the owning secondmate's id | The home that launched the task. |
| `herdr.space` | `FM_HC_SPACE`, default `fm-<hometag>` | Groups a home's tasks in one Herdr.app space. |
| `herdr.tab` | `<hometag>-fm-<id>` | One Herdr.app tab per task. |

```text
backend=hc
backend_detect=app-terminal
window=<session>:<address>
hc_session=<session>
hc_terminal=<address>
```

`backend_detect=` is `app-terminal` only when that signal automatically selected hc; an explicitly selected hc writes no `backend_detect=` line.

`<address>` is hc's terminal address such as `t7`.
Every adapter call sets exactly the recorded `HC_SESSION` and drops any inherited `HC_SOCKET`, which hc would otherwise prefer, so a task keeps reaching its own core even when the caller's environment names another one.
`FM_HC_SOCKET` is the deliberate socket pin tests and labs use instead of an inherited `HC_SOCKET`.
Task creation refuses an empty home tag, because the terminal would then carry no `firstmate.home` label and no home could tell it from another's.
An input, capture, or close that carries the task label refuses a terminal whose `firstmate.task` or `firstmate.home` label does not match, and a close without a label still refuses a terminal that lacks this home's labels.

## Operations

| Operation | hc command |
| --- | --- |
| Container ensure | `hc server status`, the `hello` generation handshake over `hc connect`, and the `hc schema` check |
| Create task | `hc run --bg --parent <launcher> --outlive-parent --no-notify --cwd <project> --label ...` (`--no-parent` when the launcher is unknown) |
| Capture | `hc read --lines <n>` |
| Visible capture | `hc read --lines 0` |
| Send a line and submit | `hc send` |
| Submit with confirmation | `hc send --wait`; see submit safety under Limits |
| Named key | `hc keys`; on a blocked terminal only Escape and Ctrl+C pass, see Limits |
| Interrupt | `hc interrupt`; see Limits |
| Current path | `hc get`, the foreground process's `cwd` |
| Busy state | `hc get`, native `status.state`: `working` is `busy`, `idle` and `done` are `idle`, `blocked` and `error` keep their own words, anything else is `unknown`; a record with `reported: false` counts as no status |
| Event wait | `hc events --json --label firstmate.home=<tag>`, one reader per watcher cycle; see Push events below |
| Agent state | `hc get`, the foreground process and its process group, through the shared classifier |
| Close | `hc kill`, then `hc wait` for the exit (when the core lists `terminal.wait` in `hello.methods`), then `hc rm`, then `hc get` must answer not found |
| Poll gap in spawn and control | `hc wait --timeout <gap>` instead of `sleep`, when the core lists `terminal.wait` in `hello.methods`; it wakes early on exit or a status change, and a plain `sleep` is the fallback |

## Push events

hc 0.1.22 lists `events` in `hello.features` and streams fact changes with `hc events --json`.
The adapter gates the push path on that feature, never on the version number, because the release that added the stream is not in hc's changelog.
Without the feature, or when the reader fails, the watcher sleeps its poll interval exactly as it does for tmux.
`FM_BACKEND_HC_EVENTS=off` keeps a home on polling.

Each watcher cycle runs one reader scoped to this home with `--label firstmate.home=<tag>`.
The first line is a snapshot of the home's terminals, which is the level read.
A watched terminal missing from it gets one `hc ls --json --label` read, because a snapshot can be empty.
`missed` is followed by a fresh snapshot, which is read the same way.
A `status` event whose state is `blocked` wakes the supervisor once per edge, and a `working` status clears that edge.
A `finished`, `lost` or `removed` event ends the wait early so the poll cycle reconciles the task.
`idle`, `done` and `error` never wake by themselves, and neither do records from Firstmate's own status bridge (`app` `firstmate` or `firstmate-<harness>`).
`bin/fm-transition-lib.sh` owns the record shape, policy and dedupe shared with the other push backends.

## Limits

- `hc send` always presses Enter, so hc cannot type without submitting.
  `bin/fm-spawn.sh` pastes and submits the spawn launch line with `hc send` and consumes the Enter that follows it.
- Submitting a message uses one bounded `hc send --wait`.
  A started turn or a still-working wait confirms it natively; otherwise the adapter falls back to the composer screen, with Enter retries only for a proven pending composer.
  A blocked terminal (exit 9) returns `unknown` without typing or retrying and is never forced.
- A terminal that reports `blocked` is waiting on a permission, question, or auth dialog.
  `hc send` refuses it with exit 9, and the adapter refuses `send_key` the same way for every key except Escape and Ctrl+C, which decline the dialog.
  Enter, `y`, and the arrow keys would answer it, and Firstmate never answers a dialog on a worker's behalf.
- `bin/fm-busy-lib.sh` classifies a task whose terminal reports `blocked` or `error` as `unknown hc-native-blocked` or `unknown hc-native-error`, ahead of any lifecycle record, and `bin/fm-crew-state.sh` reports it as `blocked` naming the dialog's kind (permission, question or auth) and message.
- A live terminal that reports native status is `alive` with no process-table read, and `bin/fm-crew-state.sh` skips the screen read for a terminal that reports `working`, `blocked` or `error`.
- `bin/fm-control.sh interrupt` calls `hc interrupt` when the worker reports status and its harness interrupts with one bare Escape.
  It reports `cancel=confirmed` for the outcome `stopped` and `cancel=unconfirmed hc-outcome=<outcome>` for any other.
  A worker that reports no status keeps the key path, because `hc interrupt` would press Ctrl+C there and could end the program.
- hc reports one foreground process per terminal.
  When that process is a launcher, the adapter also reads the rest of its process group from `ps`, which works only for terminals on the local machine.
- Right after a terminal starts, `hc get` can report no foreground process yet, and agent state reads `unreadable` until the shell is up.
- A secondmate on hc has no `fm-control.sh exit` or `relaunch` yet, and no away daemon runs inside an hc terminal.
  A spawn that fails after the terminal exists leaves that terminal for a manual kill.
- `bin/fm-control.sh relaunch` works on hc for a crewmate or scout whose terminal holds an idle shell, such as after a Herdr core restart: the terminal is adopted and the recorded worktree is reused untouched.
  Its refusals are listed in [`agent-control.md`](agent-control.md).
- A worker inherits `HC_SESSION`, `HC_TERMINAL_ID`, `HC_TERMINAL_SOCKET`, and `HC_SCOPE` from its terminal, and the `config/launch-env-allowlist` floor keeps them.
  Under that launch a Claude Code worker reports native status on hc 0.1.22: `status.app` is `claude-code`, `reported` is true, and `turn` advances.
  A shell pane, and a harness that does not report, keep `status` null, which does not prove the agent is gone.
- Naming a Herdr.app space needs the app window and is not done.
  The `herdr.space`/`herdr.tab` label contract above is the app's documented bridge (its window projects labeled terminals as spaces/tabs and keeps unlabeled ones hidden), verified against a real window: [`verification/runtime-backends.md`](verification/runtime-backends.md#hc) records the live exercise.
- The watcher polls every cycle as the permanent backstop, and the event wait only shortens how long a blocked worker waits to be noticed.

## Tests

`tests/fm-backend-hc.test.sh` pins the adapter against a fake `hc`, including blocked and error status, the blocked-key refusal, interrupt, the schema check, and the empty home tag.
`tests/fm-backend-hc-liveness-live-e2e.test.sh` is the default-on live guard: it launches every installed harness bare in a private core and requires `alive`.
`tests/fm-backend-hc-smoke.test.sh` drives the real binary in an isolated lab; [`bin/fm-hc-lab.sh`](../bin/fm-hc-lab.sh) owns the isolation and metadata-tripwire contract, and [`tests/hc-test-safety.sh`](../tests/hc-test-safety.sh) owns guarded test teardown.
`tests/fm-backend-hc-appdetect-smoke.test.sh` runs a real `bin/fm-spawn.sh` spawn in the same kind of lab for the app-terminal and explicit cases, and checks that a live app window never selects hc for a marker-less process and starts nothing for a session with no running core.
The smokes skip when no resolved Core binary or `jq` is available; provisioning and teardown failures fail the test.
For CI coverage, see [`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend); the workflow requires `jq` and rejects the `hc not found` skip.
[`bin/fm-hc-ci-cleanup.sh`](../bin/fm-hc-ci-cleanup.sh) owns job-end cleanup mechanics.
