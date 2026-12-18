# ZigKVM — MacBook setup & reverse handoff test

Prerequisites: Zig 0.17.1 (`zig version`), `m1ddc` at `/opt/homebrew/bin/m1ddc`.
If missing: `brew install zig` and `brew install m1ddc`.

**Input Monitoring permission:** grant it to the terminal/app you run ZigKVM
from in **System Settings → Privacy & Security → Input Monitoring** (enable
Terminal, then quit and reopen Terminal). Without it HID opens fail with
`NotPermitted`.

## 0. Pre-flight: stop GoKVM on the MacBook

GoKVM's daemon must not run alongside the ZigKVM test (its KeepAlive launchd
job would otherwise keep the hotkey/service active).

```sh
launchctl bootout gui/$(id -u)/com.gokvm.daemon
pgrep -fl gokvm   # expect no output
```

## 1. Get the code and build

First time on the MacBook:

```sh
git clone git@github.com:toelt/zigkvm.git
cd zigkvm
```

Already cloned (updates the portable display selector and error names):

```sh
cd ~/zigkvm
git pull
```

Build and test:

```sh
zig build
zig build test
```

Expected: all 15 tests pass.

## 2. Create the MacBook config

The example config is pre-filled for the Mac Mini; only `local_host` changes
(same portable monitor AN Serial selector, device serials, and channel maps).

```sh
mkdir -p "$HOME/Library/Application Support/ZigKVM"
sed 's/^local_host: macmini/local_host: macbook/' \
  configs/config.example.yaml \
  > "$HOME/Library/Application Support/ZigKVM/config.yaml"
chmod 600 "$HOME/Library/Application Support/ZigKVM/config.yaml"
```

If preflight reports `DisplayNotFound`, run `m1ddc display list detailed` on
the MacBook and put a value it reports (the `AN Serial` or `System UUID`) into
`display.selector` in the MacBook config.

## 3. Move the peripherals to the MacBook

On the **Mac Mini**, switch to the MacBook first (hotkey `Ctrl+Option+Cmd+O`
while its daemon runs, or `./zig-out/bin/zigkvm switch macbook`). The mouse and
keyboard are then connected to the MacBook's channel (2), so ZigKVM on the
MacBook can see them.

## 4. Reverse handoff test on the MacBook

With the MacBook owning the peripherals:

```sh
./zig-out/bin/zigkvm status
```

Expect display input `17`, mouse and keyboard on channel `2`. Then switch back:

```sh
./zig-out/bin/zigkvm switch macmini
```

Or via the daemon/hotkey:

```sh
./zig-out/bin/zigkvm daemon
# press Ctrl+Option+Cmd+O to toggle back to macmini
# Ctrl+C to stop; confirm daemon.sock is gone
```

Result: display input `18`, peripherals on channel `1` (Mac Mini active). The
MacBook losing the mouse/keyboard is expected after the switch; `status` on the
MacBook still reports the last operation from `state.json`.

## Troubleshooting

- `mouse/keyboard: unavailable (NotPermitted)` — Input Monitoring is not
  granted to the terminal running ZigKVM; enable it and reopen Terminal.
- `mouse/keyboard: unavailable (ExclusiveAccess)` — another process holds the
  HID device; quit it (e.g. a still-running GoKVM/service) and retry.
- `display: not_attempted` / `error: DisplayNotFound` — update
  `display.selector` as described in step 2.
- Hotkey does nothing — make sure no other global shortcut uses
  `Ctrl+Option+Cmd+O` and that the daemon printed `hotkey registered`.

## Recovery

Re-enable GoKVM after the test (or for a fallback):

```sh
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.gokvm.daemon.plist"
```

Also available: the Easy-Switch buttons on the mouse/keyboard and the monitor's
input selection. If something fails, note the terminal output and bring it back
to the Mac Mini session.
