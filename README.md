# zigkvm

A local-only, software-defined KVM switch for two Macs (display via `m1ddc`
DDC/CI, Logitech mouse and keyboard via HID++ 2.0 `ChangeHost`).

Current limitations:

- Exactly two hosts are supported.
- Logitech devices must use a direct BLE transport; receiver-paired USB slots
  are not supported.
- The `require_all_devices: false` configuration mode is not supported.

## Requirements

Building and testing require macOS and Zig 0.17.1.

Display control additionally requires `m1ddc`, which can be installed with:

```sh
brew install m1ddc
```

It is not required to compile the project or run the tests. The default path is
`/opt/homebrew/bin/m1ddc`; a different location can be set with
`display.executable` in the configuration.

## Build

```sh
zig build
zig build test
```

## Configure each Mac

Each Mac needs its own config at
`~/Library/Application Support/ZigKVM/config.yaml`. When both Macs use the same
display and device selectors, only `local_host` differs.

Run these commands from the repository root to create the directory and secure
its permissions:

```sh
mkdir -p "$HOME/Library/Application Support/ZigKVM"
chmod 700 "$HOME/Library/Application Support/ZigKVM"
```

On the **Mac Mini**, copy the example unchanged:

```sh
cp configs/config.example.yaml \
  "$HOME/Library/Application Support/ZigKVM/config.yaml"
chmod 600 "$HOME/Library/Application Support/ZigKVM/config.yaml"
```

On the **MacBook**, change only `local_host`:

```sh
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

1. Stop any existing instance. Press Ctrl+C to stop a foreground daemon, or
   unload an existing LaunchAgent:

   ```sh
   launchctl bootout gui/$(id -u)/com.zigkvm.daemon 2>/dev/null || true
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

To update the binary after a rebuild, unload the agent, replace the binary, and
load it again:

```sh
launchctl bootout gui/$(id -u)/com.zigkvm.daemon
cp zig-out/bin/zigkvm "$HOME/Library/Application Support/ZigKVM/zigkvm"
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
```

To uninstall the LaunchAgent while leaving the binary, configuration, state,
and logs intact:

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

Replace `<target-host>` with `macmini` or `macbook`. To perform preflight and
readback without writing to the devices, use `--dry-run`:

```sh
./zig-out/bin/zigkvm switch macbook --dry-run
./zig-out/bin/zigkvm toggle --dry-run
```

For `switch`, `--only` accepts a comma-separated subset of
`display,mouse,keyboard`; the default is all three. When the daemon is running,
`switch` and `toggle` requests are sent to it. Otherwise, they execute directly.

With the daemon running, the global shortcut `Ctrl+Option+Cmd+O` toggles
between the two hosts.
