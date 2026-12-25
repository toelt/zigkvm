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

Installing the LaunchAgent uses a persistent code-signing identity named
`ZigKVM Local Signing` by default. Development builds do not require this
identity; it is only needed for the signed app-bundle installer.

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
Security → Input Monitoring`) to the terminal running ZigKVM during development,
or to `ZigKVM.app` when running as a LaunchAgent. Raw ad-hoc binaries are tied
to a build-specific CDHash and can require re-approval after replacement; the
signed app bundle avoids that recurring step.

## Install as a LaunchAgent (both Macs)

The signed-app builder compiles and tests ZigKVM, then creates and verifies a
signed app bundle under `zig-out`. It uses the bundle identifier `local.zigkvm`
and never stops or replaces the running LaunchAgent. Installation is a separate,
backup-first procedure.

### One-time signing identity

1. Open **Keychain Access → Certificate Assistant → Create a Certificate**.
2. Use the name `ZigKVM Local Signing`, identity type **Self Signed Root**, and
   certificate type **Code Signing**. Keep the certificate and its private key
   in your login keychain.
3. Confirm that both objects are present:

   ```sh
   security find-certificate -c "ZigKVM Local Signing"
   security find-key -s -t private -l "ZigKVM Local Signing"
   ```

The builder selects these objects directly and signs by certificate hash, so
broad **Always Trust** is not required for designated-requirement stability. If
your macOS policy requests trust during signing or verification, scope it
specifically to **Code Signing** rather than enabling broad trust. The identity
name is case-sensitive; if you chose a different name, set
`ZIGKVM_SIGNING_IDENTITY` when running the builder.

### Build the signed app

After configuring each Mac, run from the repository root:

```sh
scripts/build-signed-app.sh
```

The builder compares against `/Applications/ZigKVM.app` by default. The defaults
can be overridden with `ZIGKVM_SIGNING_IDENTITY`, `ZIGKVM_BUNDLE_ID`,
`ZIGKVM_INSTALLED_APP`, and `ZIGKVM_VERSION`. For example:

```sh
ZIGKVM_SIGNING_IDENTITY="My Code Signing Identity" scripts/build-signed-app.sh
```

The script prints the signed app's path and designated requirement. It compares
the requirement with the installed app and refuses an unexpected change unless
`ZIGKVM_ALLOW_REQUIREMENT_CHANGE=1` is explicitly set. It does not change the
running LaunchAgent.

### Install or update manually

Set the build, destination, and backup paths. The backup directory must be new:

```sh
SIGNED_APP=/absolute/path/from/the/builder
APP_DIR="/Applications/ZigKVM.app"
PLIST="$HOME/Library/LaunchAgents/com.zigkvm.daemon.plist"
SUPPORT_DIR="$HOME/Library/Application Support/ZigKVM"
BACKUP_DIR="/Applications/ZigKVM-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR" "/Applications" "$(dirname "$PLIST")"
```

1. **Stop and verify the agent.** If `launchctl print` shows it running, run
   `launchctl bootout` and confirm that a subsequent `launchctl print` reports
   that the service is absent. Do not continue while it is still running:

   ```sh
   launchctl print gui/$(id -u)/com.zigkvm.daemon
   launchctl bootout gui/$(id -u)/com.zigkvm.daemon
   launchctl print gui/$(id -u)/com.zigkvm.daemon
   ```

2. **Back up the current installation.** An existing app is moved into the
   backup directory; the raw binary and plist are copied if present:

   ```sh
   if [[ -d "$APP_DIR" ]]; then mv "$APP_DIR" "$BACKUP_DIR/ZigKVM.app"; fi
   if [[ -f "$SUPPORT_DIR/zigkvm" ]]; then cp -p "$SUPPORT_DIR/zigkvm" "$BACKUP_DIR/zigkvm.raw"; fi
   if [[ -f "$PLIST" ]]; then cp -p "$PLIST" "$BACKUP_DIR/agent.plist"; fi
   ```

3. **Install into a nonexistent destination.** Stage a copy beside the target,
   then rename it. This does not merge into an older app:

   ```sh
   APP_NEW="/Applications/.ZigKVM.new.app"
   cp -R "$SIGNED_APP" "$APP_NEW"
   mv "$APP_NEW" "$APP_DIR"
   codesign --verify --deep --strict --verbose=2 "$APP_DIR"
   ```

   If `APP_NEW` already exists, stop and inspect it before choosing another name.

4. **Prepare the plist without overwriting the original until verification.**
   For a first installation, use the first command; for an update, use the
   second. Then run the shared commands:

   ```sh
   PLIST_NEW="$HOME/Library/LaunchAgents/.com.zigkvm.daemon.new.plist"
   cp scripts/com.zigkvm.daemon.plist "$PLIST_NEW"  # first installation
   cp -p "$PLIST" "$PLIST_NEW"                      # update
   /usr/libexec/PlistBuddy -c "Set :ProgramArguments:0 \"$APP_DIR/Contents/MacOS/zigkvm\"" "$PLIST_NEW"
   /usr/libexec/PlistBuddy -c 'Print :ProgramArguments' "$PLIST_NEW"
   mv "$PLIST_NEW" "$PLIST"
   ```

   The printed array must contain exactly the app executable and `daemon`.

5. **Start and verify the new agent.** Check that launchd reports the intended
   program and a live PID, and look for fresh startup messages:

   ```sh
   launchctl bootstrap gui/$(id -u) "$PLIST"
   launchctl print gui/$(id -u)/com.zigkvm.daemon
   tail -n 20 /tmp/zigkvm-daemon.err.log
   ```

   Expect `hotkey registered: Ctrl+Option+Cmd+O` and a new
   `daemon listening on .../daemon.sock` line.

On the first signed installation, approve **Input Monitoring** for
`ZigKVM.app` (`local.zigkvm`) when macOS prompts, or in **System Settings →
Privacy & Security → Input Monitoring**. Remove the obsolete raw-binary entry
if one is present. Future builds signed with the same identity should retain
the new grant.

### Roll back a failed installation

Keep `BACKUP_DIR` until the new agent and shortcut are verified. To roll back,
stop the new agent, preserve the failed app for inspection, restore the backed
up app/raw binary and plist, then restart the previous agent if a plist existed:

```sh
launchctl bootout gui/$(id -u)/com.zigkvm.daemon
mv "$APP_DIR" "$BACKUP_DIR/Failed-ZigKVM.app"
if [[ -d "$BACKUP_DIR/ZigKVM.app" ]]; then mv "$BACKUP_DIR/ZigKVM.app" "$APP_DIR"; fi
if [[ -f "$BACKUP_DIR/zigkvm.raw" ]]; then cp -p "$BACKUP_DIR/zigkvm.raw" "$SUPPORT_DIR/zigkvm"; fi
if [[ -f "$BACKUP_DIR/agent.plist" ]]; then
    cp -p "$BACKUP_DIR/agent.plist" "$PLIST"
    launchctl bootstrap gui/$(id -u) "$PLIST"
else
    rm -f "$PLIST"
fi
```

To uninstall the LaunchAgent while leaving the app, configuration, state, and
logs intact:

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

## Temporary hotkey diagnostics

Versions that support `hotkey.log_results` can log trigger dispatch, the overall
operation result, and each selected component's status. Add this only after
installing a binary that supports the field; older versions reject unknown keys.
Merge it into the existing `hotkey` mapping without replacing `enabled` or
`shortcut`, and do not create a second `hotkey` mapping:

```yaml
hotkey:
  enabled: true
  shortcut: Ctrl+Option+Cmd+O
  log_results: true
```

Restart the agent to apply the setting:

```sh
launchctl kickstart -k gui/$(id -u)/com.zigkvm.daemon
```

LaunchAgent diagnostics are written to `/tmp/zigkvm-daemon.err.log`. The default
is `false`. Set `log_results: false` and restart the agent again when the
troubleshooting period is over.
