#!/bin/bash
# End-to-end test of drive-mount.sh on a real Mac (GitHub Actions macOS runner).
#
# Google sign-in can't happen in CI, so the "gdrive" rclone remote is pre-created as an
# alias to a local folder. Everything else is the real program: the real rclone download,
# the real LaunchAgent, the real NFS mount, real uploads (write-back), disconnect, uninstall.
#
# Runs with macOS's own /bin/bash (3.2), exactly like the .command files on a user's Mac.
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
CONNECT="$REPO/Google Drive/Connect Google Drive.command"
WORK="$(mktemp -d)"
FAKE_DRIVE="$HOME/fake-google-drive"
SCRIPT="$HOME/.local/bin/drive-mount.sh"
MNT="$HOME/GoogleDrive"
FAILS=0

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
step() { echo; echo "=== $* ==="; }
is_mounted() { mount | grep -F " on $MNT " >/dev/null 2>&1; }

step "Environment"
sw_vers
uname -m
/bin/bash --version | head -n 1

step "Syntax check with macOS /bin/bash"
for f in "$REPO/Google Drive/"*.command; do
  if /bin/bash -n "$f"; then pass "syntax: $(basename "$f")"; else fail "syntax: $(basename "$f")"; fi
done

# Pull the embedded drive-mount.sh out of the Connect installer, exactly as it installs it
awk '/^cat > "\$INSTALLED" <<.__DRIVE_MOUNT_SCRIPT__.$/{f=1;next} /^__DRIVE_MOUNT_SCRIPT__$/{f=0} f' \
  "$CONNECT" > "$WORK/drive-mount.sh"
chmod +x "$WORK/drive-mount.sh"
if [ -s "$WORK/drive-mount.sh" ] && /bin/bash -n "$WORK/drive-mount.sh"; then
  pass "embedded drive-mount.sh extracted ($(wc -l < "$WORK/drive-mount.sh" | tr -d ' ') lines) and parses"
else
  fail "could not extract embedded drive-mount.sh"
  exit 1
fi

step "Pre-create a fake 'gdrive' remote (stands in for the Google sign-in)"
mkdir -p "$FAKE_DRIVE" "$HOME/.config/rclone"
echo "hello from the cloud" > "$FAKE_DRIVE/already-on-drive.txt"
cat > "$HOME/.config/rclone/rclone.conf" <<EOF
[gdrive]
type = alias
remote = $FAKE_DRIVE
EOF

# Same as the Connect installer: point at the rclone build bundled in the zip, if present
if [ -f "$REPO/Google Drive/bin/rclone-legacy-macos10.13-amd64" ]; then
  export RCLONE_LEGACY_BIN="$REPO/Google Drive/bin/rclone-legacy-macos10.13-amd64"
fi

step "drive-mount.sh setup (downloads rclone, installs LaunchAgent, mounts)"
mkdir -p "$HOME/.local/bin"
cp "$WORK/drive-mount.sh" "$SCRIPT"
if "$SCRIPT" setup; then pass "setup exited 0"; else fail "setup exited non-zero"; fi

"$HOME/.local/bin/rclone" version | head -n 3 || fail "installed rclone does not run"
if [ -n "${RCLONE_EXPECT:-}" ]; then
  if "$HOME/.local/bin/rclone" version | head -n 1 | grep -qF "rclone $RCLONE_EXPECT"; then pass "using expected rclone $RCLONE_EXPECT"; else fail "expected rclone $RCLONE_EXPECT"; fi
  "$HOME/.local/bin/rclone" version
fi

step "Mount appears"
for _ in $(seq 1 30); do is_mounted && break; sleep 2; done
if is_mounted; then pass "drive is mounted at $MNT"; mount | grep -F " on $MNT "; else fail "drive is NOT mounted"; fi

step "Read a file that is already on the drive"
if [ "$(cat "$MNT/already-on-drive.txt" 2>/dev/null)" = "hello from the cloud" ]; then
  pass "read existing file"
else
  fail "could not read existing file"
fi

step "Save a new file (should upload ~1s later)"
echo "saved on the Mac" > "$MNT/new-from-mac.txt" 2>/dev/null || fail "could not write to the drive"
mkdir -p "$MNT/folder with spaces/עברית" 2>/dev/null && echo "x" > "$MNT/folder with spaces/עברית/קובץ.txt" 2>/dev/null
uploaded=0
for _ in $(seq 1 20); do
  if [ -f "$FAKE_DRIVE/new-from-mac.txt" ] && [ -f "$FAKE_DRIVE/folder with spaces/עברית/קובץ.txt" ]; then uploaded=1; break; fi
  sleep 1
done
if [ "$uploaded" -eq 1 ]; then pass "new files reached the drive (incl. Hebrew names)"; else fail "new files did not reach the drive within 20s"; ls -laR "$FAKE_DRIVE"; fi

step "Change made elsewhere shows up"
echo "made on another computer" > "$FAKE_DRIVE/from-elsewhere.txt"
seen=0
for _ in $(seq 1 40); do
  if [ -f "$MNT/from-elsewhere.txt" ]; then seen=1; break; fi
  sleep 3
done
# local alias has no change polling, so dir-cache-time (5m) may hide it; report, don't fail
if [ "$seen" -eq 1 ]; then pass "remote change visible"; else echo "INFO: remote change not visible within 2 min (expected with a local test remote; real Google Drive uses 30s polling)"; fi

step "Documents shortcut"
if [ -L "$HOME/Documents/Google Drive" ]; then pass "shortcut in Documents"; else echo "INFO: no shortcut in Documents (macOS privacy may block it in CI)"; fi

step "status / diagnose / account"
"$SCRIPT" status || true
"$SCRIPT" diagnose || true
"$SCRIPT" account || true

step "Self-healing: kill rclone, LaunchAgent should bring it back"
pkill -f "$HOME/.local/bin/rclone" || true
sleep 5
back=0
for _ in $(seq 1 45); do is_mounted && { back=1; break; }; sleep 2; done
if [ "$back" -eq 1 ]; then pass "drive came back by itself"; else fail "drive did not come back after rclone was killed"; fi

step "Disconnect"
if "$SCRIPT" disconnect; then pass "disconnect exited 0"; else fail "disconnect exited non-zero"; fi
if is_mounted; then fail "still mounted after disconnect"; else pass "unmounted"; fi
if [ -f "$FAKE_DRIVE/new-from-mac.txt" ] && [ -f "$FAKE_DRIVE/already-on-drive.txt" ]; then
  pass "files on the drive were NOT deleted"
else
  fail "files on the drive are missing after disconnect"
fi
if "$HOME/.local/bin/rclone" listremotes | grep -q '^gdrive:$'; then fail "gdrive remote still configured"; else pass "account removed from this Mac"; fi
if [ -e "$HOME/Library/LaunchAgents/com.user.drivemount.plist" ]; then fail "LaunchAgent still present"; else pass "LaunchAgent removed"; fi

step "Locked when not connected: a save into the empty folder must fail (not land only on this Mac)"
if echo "x" > "$MNT/should-fail.txt" 2>/dev/null; then
  fail "could write into $MNT while disconnected"; rm -f "$MNT/should-fail.txt"
else
  pass "writing into the folder while disconnected is refused"
fi

step "Reconnect / disconnect cycles (x2), with a save right before each disconnect"
for cycle in 1 2; do
  cat > "$HOME/.config/rclone/rclone.conf" <<EOF2
[gdrive]
type = alias
remote = $FAKE_DRIVE
EOF2
  if "$SCRIPT" setup >/dev/null 2>&1; then pass "cycle $cycle: setup ok"; else fail "cycle $cycle: setup failed"; fi
  for _ in $(seq 1 30); do is_mounted && break; sleep 2; done
  is_mounted && pass "cycle $cycle: mounted" || fail "cycle $cycle: not mounted"
  f="last-second-save-$cycle.txt"
  echo "saved just before disconnect $cycle" > "$MNT/$f" 2>/dev/null || fail "cycle $cycle: write failed"
  # disconnect immediately, while the upload may still be pending
  if "$SCRIPT" disconnect >/dev/null 2>&1; then pass "cycle $cycle: disconnect ok"; else fail "cycle $cycle: disconnect failed"; fi
  is_mounted && fail "cycle $cycle: still mounted" || pass "cycle $cycle: unmounted"
  if [ -f "$FAKE_DRIVE/$f" ]; then
    pass "cycle $cycle: last-second save reached the drive"
  elif find "$HOME/.local/state/drive-mount/old-cache" -name "$f" 2>/dev/null | grep -q .; then
    pass "cycle $cycle: last-second save was kept in the backup cache (not lost)"
  else
    fail "cycle $cycle: last-second save was LOST"
  fi
done

step "Uninstall keeps every file"
before="$(cd "$FAKE_DRIVE" && find . -type f | sort | shasum)"
"$SCRIPT" uninstall >/dev/null 2>&1 || true
after="$(cd "$FAKE_DRIVE" && find . -type f | sort | shasum)"
[ "$before" = "$after" ] && pass "no file on the drive changed or disappeared" || fail "files on the drive changed after uninstall"
[ -f "$FAKE_DRIVE/already-on-drive.txt" ] && [ -f "$FAKE_DRIVE/new-from-mac.txt" ] && pass "original files still there" || fail "original files missing"

step "Result"
if [ "$FAILS" -eq 0 ]; then echo "ALL CHECKS PASSED"; else echo "$FAILS CHECK(S) FAILED"; fi
exit "$FAILS"
