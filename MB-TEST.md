➜  zigkvm git:(main) zig build
➜  zigkvm git:(main) zig build test
➜  zigkvm git:(main) mkdir -p "$HOME/Library/Application Support/ZigKVM"
/Users/toel/Library/Application Support/ZigKVM
➜  zigkvm git:(main) sed 's/^local_host: macmini/local_host: macbook/' \
      configs/config.example.yaml \
      > "$HOME/Library/Application Support/ZigKVM/config.yaml"
➜  zigkvm git:(main) chmod 600 "$HOME/Library/Application Support/ZigKVM/config.yaml"
➜  zigkvm git:(main) ./zig-out/bin/zigkvm status
Local host: macbook

Observed Display:
  DELL S3422DW (879808C3-3F53-43A6-A040-281D800ACD64): input=17

Observed Peripherals:
  mouse:    unavailable (OpenFailed)
  keyboard: unavailable (OpenFailed)

Last Operation:
  (none recorded)
➜  zigkvm git:(main) ./zig-out/bin/zigkvm daemon
hotkey registered: Ctrl+Option+Cmd+O (keycode=0x1f modifiers=0x1900)
daemon listening on /Users/toel/Library/Application Support/ZigKVM/daemon.sock
^C%                                                                                                 ➜  zigkvm git:(main) ./zig-out/bin/zigkvm switch macmini
Operation op-0: macbook -> macmini [failed]
  display: not_attempted
  mouse: not_attempted
  keyboard: not_attempted
error: DisplayNotFound
