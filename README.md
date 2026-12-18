# zigkvm

A local-only, software-defined KVM switch for two Macs (display via `m1ddc`
DDC/CI, Logitech mouse and keyboard via HID++ 2.0 `ChangeHost`).

## Build

Requires Zig 0.17.1 and `m1ddc` at `/opt/homebrew/bin/m1ddc`
(`brew install zig m1ddc`).

```sh
zig build
zig build test
```

## Configure each Mac

Each Mac needs its own config at
`~/Library/Application Support/ZigKVM/config.yaml`; only `local_host` differs.

```sh
mkdir -p "$HOME/Library/Application Support/ZigKVM"
sed 's/^local_host: macmini/local_host: macbook/' \
  configs/config.example.yaml \
  > "$HOME/Library/Application Support/ZigKVM/config.yaml"
chmod 600 "$HOME/Library/Application Support/ZigKVM/config.yaml"
```

Use `local_host: macmini` on the Mac Mini and `local_host: macbook` on the
MacBook. The sample display selector is the monitor's AN Serial (`BQ80T63`),
which is stable across both hosts. If the display changes, run
`m1ddc display list detailed` on that Mac and use its `AN Serial` or
`System UUID`.

**Permissions:** grant **Input Monitoring** (`System Settings → Privacy &
Security → Input Monitoring`) to the terminal running ZigKVM, or to the
installed binary if running as a LaunchAgent.

## Install as a LaunchAgent (both Macs)

1. Stop any foreground `zigkvm daemon` (Ctrl+C) and make sure GoKVM is disabled:

   ```sh
   launchctl bootout gui/$(id -u)/com.gokvm.daemon
   launchctl disable gui/$(id -u)/com.gokvm.daemon
   ```

2. Copy a stable binary and install the agent (run from the repo root):

   ```sh
   cp zig-out/bin/zigkvm "$HOME/Library/Application Support/ZigKVM/zigkvm"
   mkdir -p "$HOME/Library/LaunchAgents"
   sed "s|__ZIGKVM_BIN__|$HOME/Library/Application Support/ZigKVM/zigkvm|" \
     scripts/com.zigkvm.daemon.plist \
     > "$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
   launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
   ```

3. Verify it started and registered the hotkey:

   ```sh
   pgrep -fl zigkvm
   cat /tmp/zigkvm-daemon.err.log
   ```

   Expect `hotkey registered: Ctrl+Option+Cmd+O` and
   `daemon listening on .../daemon.sock`.

To update the binary after a rebuild:

```sh
launchctl bootout gui/$(id -u)/com.zigkvm.daemon
cp zig-out/bin/zigkvm "$HOME/Library/Application Support/ZigKVM/zigkvm"
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
```

To uninstall:

```sh
launchctl bootout gui/$(id -u)/com.zigkvm.daemon
rm "$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
```

## Usage

```sh
./zig-out/bin/zigkvm discover [--json]
./zig-out/bin/zigkvm status [--config path] [--json]
./zig-out/bin/zigkvm switch <target-host> [--dry-run] [--only ...] [--config path] [--json]
./zig-out/bin/zigkvm toggle [--dry-run] [--config path] [--json]
./zig-out/bin/zigkvm daemon [--config path]
```

With the daemon running, the global shortcut `Ctrl+Option+Cmd+O` toggles
between the two hosts. See [`ZIG_PLAN.md`](ZIG_PLAN.md) for the design and
status, [`ZIG2_PLAN.md`](ZIG2_PLAN.md) for the future event-driven design, and
[`MACBOOK_SETUP.md`](MACBOOK_SETUP.md) for MacBook test steps.
