<h1 align="center">
  <img src="docs/assets/kiwa.svg" alt="Kiwa · 際（きわ）" width="760">
</h1>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MITNC--1.0-red.svg" alt="License: MITNC-1.0"></a>
  <a href="https://github.com/delip/declauded"><img src="https://raw.githubusercontent.com/delip/declauded/main/declauded.svg" alt="declauded"></a>
</p>

Kiwa is a lightweight terminal multiplexer with a workspace sidebar, [OSC 7501 agent status](docs/usage.md#agent-status), and [native CLI pane control](#control-panes-from-the-cli). It runs inside your terminal on Linux and Apple silicon macOS.

I wanted Herdr's workspace sidebar without a background loop reading pane text. In Kiwa, programs report when they're working, blocked, or done. The sidebar shows those reports without guessing from the screen. Quiet panes need no polling.

Kiwa leaves orchestration to you. Its CLI gives scripts, tools, and AI agents a small set of commands to create panes, send input, and read output by ID. You can use them to set up a development layout or send a change to several agents for parallel reviews and collect their replies.

The name comes from the Japanese 際（きわ）, meaning "edge" or "boundary". A fitting name for the bit of UI I wanted on the left.

## Features

- A persistent workspace sidebar, with tabs and split panes for each project.
- [Agent status](docs/usage.md#agent-status) under each workspace, from pi or any program that speaks OSC 7501: working, waiting on you, done, or failed. Click a row, or use `prefix w`, to jump to that agent's pane.
- [CLI control](#control-panes-from-the-cli) for scripts and agents, even while detached.
- Useful defaults. Install it, run `kiwa`, and start working. No config file required.
- Keyboard navigation and mouse controls. Click to switch, drag to resize, right-click for actions.
- Compact dividers or [individual pane frames](docs/configuration.md#pane-style). Zoomed tabs show `[Z]`.
- [19 built-in themes](docs/configuration.md#theme), previewed live from the sidebar menu.
- Detach without stopping your programs. Reattach when you need them.
- Layout restore after a server restart, including workspace directories, splits, names, and zoom. Restored panes start new shells, not the old programs.
- Scrollback, keyboard selection, and clipboard copy through OSC 52.
- Directory and foreground-program tab names, Git branch display, and unread-output markers.

Kiwa is written in Zig and uses Ghostty's `ghostty-vt` terminal engine.

## Install and start

On Linux x86_64 or ARM64, or an Apple silicon Mac running macOS 13 or later:

```sh
curl -fsSL https://raw.githubusercontent.com/txchen/kiwa/master/install.sh | sh
kiwa
```

The installer verifies the release checksum and puts `kiwa` in `~/.local/bin`. Make sure that directory is on your `PATH`. Set `KIWA_INSTALL_DIR` for another location or `KIWA_VERSION` to pin a release.

Kiwa starts its background server if needed, then attaches. Click **+ new** in the sidebar to create a workspace, or use the shortcuts below. New workspaces ask for a directory. New tabs use the workspace directory; splits inherit the focused pane's directory.

## Everyday keys

The default prefix is `Ctrl+b`. Release it, then press the next key. Press `Ctrl+b` twice to send it to the pane.

| Keys | Action |
| --- | --- |
| `prefix c` | New tab |
| `prefix \` / `prefix \|` / `prefix v` | Split left/right (new pane on the right) |
| `prefix -` | Split top/bottom (new pane below) |
| `prefix h/j/k/l` or arrows | Focus a pane by direction |
| `prefix z` | Zoom or unzoom a pane |
| `prefix f` | Toggle between compact and framed pane styles |
| `prefix x` | Close a pane |
| `prefix Shift+n` | New workspace |
| `prefix w` | Navigate the sidebar's workspaces and agents |
| `prefix b` | Collapse or expand the sidebar |
| `prefix [` | Copy mode; `v` selects, `y` copies |
| `prefix d` / `prefix q` | Detach, leaving programs running |
| `prefix ?` | Show current keybindings |
| `Alt+h` / `Alt+l` | Previous / next tab, without prefix |
| `Alt+Shift+h` / `Alt+Shift+l` | Move the tab left / right, without prefix |
| `Alt+j` / `Alt+k` | Next / previous pane, without prefix |
| `Ctrl+Alt+j` / `Ctrl+Alt+k` | Next / previous workspace, without prefix |

Mouse selection copies to your clipboard when the outer terminal allows OSC 52 writes. Programs that request mouse input receive it inside their panes.

```sh
kiwa              # attach or start
kiwa ls           # list workspaces and tabs
kiwa --version    # print version and pinned Ghostty release or commit
kiwa --remote dev # attach to Kiwa on the SSH host dev
```

After upgrading, `kiwa kill-server` stops the old server **and its pane programs**. The next `kiwa` restores the layout with new shells. Detach instead when you want programs to keep running.

[Full usage guide](docs/usage.md) covers all shortcuts, agent status, workspace directories, mouse behavior, copy mode, session restore, and environment variables.

## Control panes from the CLI

If you omit a target ID or give one Kiwa doesn't recognize, the command fails rather than acting on whatever has focus. New panes open without taking focus by default, and agents can report live status through OSC 7501 directly to Kiwa without a nested tmux session. An AI agent can learn the CLI from `kiwa --help` and `kiwa COMMAND --help` without an external skill.

Run `kiwa panes` to discover numeric IDs. It prints one JSON object per pane, including the workspace, tab, current directory, foreground program, focus, and reported agent status. `kiwa ls` is the human-readable overview.

```sh
kiwa panes
p=$(kiwa new-workspace -n demo -c .)
kiwa send-text "$p" 'git status'
kiwa send-key "$p" enter
kiwa capture "$p" -n 40
side=$(kiwa split "$p" right -- cat)
kiwa kill-pane "$side"
```

Inside a Kiwa pane, use its exported IDs explicitly. To open a tab in the same workspace and switch to it:

```sh
kiwa new-tab "$KIWA_WORKSPACE" -n editor --focus -- vim
```

Creation prints just the new pane ID and preserves focus and zoom unless you pass `--focus`. Text is pasted, not submitted. Input commands don't wait for the program to finish; capture is a snapshot. Commands work detached and never start a server.

```sh
ssh host kiwa panes
ssh host kiwa capture 3 -n 40           # use a pane ID from that host
printf %s 'hello' | ssh host kiwa send-text 3 --stdin
```

See `kiwa --help`, `kiwa panes --help`, or the [CLI guide](docs/usage.md#control-panes-from-the-cli) for flags, key names, output fields, and exit codes.

## Agent status

Run a program that reports through OSC 7501, such as pi 1.1.0 or later, directly in a Kiwa pane. No configuration is needed. A row appears under its workspace with the tab number and the program's name:

| Icon | State |
| --- | --- |
| `●` | Working |
| `!` `?` `*` | Waiting on you: a permission, a question, or a login |
| `✓` | Done |
| `✗` | Failed |
| `·` | Idle |

Click the row, or press `prefix w`, move to it with `j`/`k`, and press Enter. A program inside tmux in a Kiwa pane does not show, because tmux does not pass the reports on.

## Configure only what you want

First startup creates a commented example at `~/.config/kiwa/config.toml`, or under `$XDG_CONFIG_HOME`. Omitted settings keep their built-in defaults.

```toml
[keys]
prefix = "ctrl+a"

[ui]
sidebar_width = 30
```

```sh
kiwa config path      # find your config file
kiwa config check     # validate edits
kiwa reload-config    # apply without restarting pane programs
```

Saving alone does not reload. Invalid configuration leaves live settings unchanged.

[Complete configuration reference](docs/configuration.md) covers every setting, action, key syntax, and reload rule. `kiwa config guide` provides the reference for your installed version without network access.

## Size and idle cost

Kiwa **0.6.0** builds to **2.54 MB** as a stripped, static Linux x86_64 executable with Zig 0.17.1, Ghostty VT 1.1.0, and `ReleaseFast`. In a 10-second quiet-pane test on Linux the server recorded **zero context switches and zero CPU ticks**, with no output to the outer terminal.

Run `mise exec -- zig build e2e-perf -Doptimize=ReleaseFast` to check idle behavior and output costs. [Historical comparisons with tmux, Zellij, and Herdr](docs/benchmarks.md) include the versions, workloads, and measurement limits.

## How to develop

Install [mise](https://mise.jdx.dev/), then use the Zig version pinned in `mise.toml`:

```sh
mise install
mise exec -- zig build
mise exec -- zig build test
mise exec -- zig build e2e
mise exec -- zig build -Doptimize=ReleaseFast
```

The binary is `zig-out/bin/kiwa`. The default target is static `x86_64-linux-musl`. On an Apple silicon Mac, add `-Dtarget=aarch64-macos.13.0` to build and test commands.

End-to-end tests need git, Python 3, less, Vim, htop, fzf, and ncurses utilities and terminfo. They use private sockets and state directories, not your running session. Do not use `--watch` or `-fincremental`; Zig 0.17 incremental compilation fails on this project.

To reproduce the comparison on Linux with Python 3 and tmux installed:

```sh
mise exec -- zig build bench -Doptimize=ReleaseFast -- --runs 5
```

The benchmark downloads pinned Zellij and Herdr releases on its first run. `bench-check` also checks Kiwa's CPU and memory budgets against tmux.

Kiwa's main design constraint is [work only in response to events](docs/adr/0002-work-only-on-events.md). An idle pane should not need a babysitter, including one written in Zig.

[Development guide](docs/development.md) covers testing, cross-compilation, CI, and releases. [GLOSSARY.md](GLOSSARY.md) defines the model; [architecture decisions](docs/adr/) explain the implementation choices.

## License

Licensed under [MITNC-1.0](LICENSE) (`LicenseRef-MITNC-1.0`).
