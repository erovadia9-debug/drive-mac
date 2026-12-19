#!/bin/bash
# Connect Google Drive: one-click installer / reconnect.
clear
echo "=== Connect Google Drive ==="
echo

osascript <<'OSA' >/dev/null 2>&1 || { echo "Cancelled. Nothing was changed."; exit 0; }
display dialog "Connect your Google Drive to this Mac?

• Your browser will open so you can sign in to Google and click Allow.
• No administrator password is needed.
• Drive will reconnect automatically every time you log in.
• Nothing on your Google Drive will be changed or deleted." with title "Connect Google Drive" buttons {"Cancel", "Connect"} default button "Connect" with icon note
OSA

INSTALLED="$HOME/.local/bin/drive-mount.sh"
mkdir -p "$HOME/.local/bin"
# rclone build for macOS 10.13/10.14, shipped inside the zip (used only on those Macs)
RCLONE_LEGACY_BIN="$(cd "$(dirname "$0")" && pwd)/bin/rclone-legacy-macos10.13-amd64"
export RCLONE_LEGACY_BIN

cat > "$INSTALLED" <<'__DRIVE_MOUNT_SCRIPT__'
#!/bin/bash
# drive-mount.sh - Google Drive as an on-demand virtual drive on an older Mac (rclone mount)
#
# Files appear in Finder but are downloaded only when opened ("stream" mode, like
# Google Drive for desktop). Saves are uploaded about 1 second after you save, and
# changes made elsewhere are picked up every ~30 seconds. A desktop notification is
# shown if the connection breaks, and the drive reconnects by itself.
#
# Usage:
#   ./drive-mount.sh setup      one-time install + Google login + auto-start at login
#   ./drive-mount.sh status     show mount state and the last log lines
#   ./drive-mount.sh diagnose   short report to copy/paste when something is wrong
#   ./drive-mount.sh disconnect safely disconnect this Google account (deletes NOTHING)
#   ./drive-mount.sh stop       unmount and stop
#   ./drive-mount.sh start      mount again
#   ./drive-mount.sh account    show which Google account is connected
#   ./drive-mount.sh uninstall  remove auto-start (your Drive data is NOT touched)

set -euo pipefail

# ---------- settings you may change ----------
LOCAL_DIR="$HOME/GoogleDrive"            # where the drive is really mounted
LINK_DIR="$HOME/Documents/Google Drive"  # shortcut folder shown inside Documents ("" = none)
REMOTE_NAME="gdrive"            # name of the rclone connection
REMOTE_PATH=""                  # empty = all of My Drive; or e.g. "Documents" for one folder
MOUNT_CMD="nfsmount"            # "nfsmount" = no extra software needed (recommended)
                                # "mount"    = needs FUSE-T installed (fuse-t.org)
CACHE_MAX_SIZE="20G"            # max disk space used for cached files
POLL_INTERVAL="30s"             # how often changes made on Drive elsewhere are noticed
WRITE_BACK="1s"                 # delay before a saved file starts uploading
READ_ONLY="no"                  # "yes" = trial mode: nothing can be changed or deleted on Drive
# ---------------------------------------------

# rclone builds to try, in order; the first one that runs on this Mac is kept.
# What each needs (rclone is built with Go, and Go sets the minimum macOS):
#   v1.70.3  Go 1.24  macOS 11 Big Sur or newer
#   v1.67.0  Go 1.22  macOS 10.15 Catalina (last build that runs there)
#   bundled  v1.67.0 rebuilt with Go 1.20, for macOS 10.13 High Sierra / 10.14 Mojave.
#            The official builds don't run there (Go 1.21+ needs 10.15), so the zip
#            ships its own copy in "bin/" (Intel only; those macOS versions are Intel-only).
RCLONE_VERSIONS="${RCLONE_VERSIONS:-v1.70.3 v1.67.0}"
RCLONE_LEGACY_BIN="${RCLONE_LEGACY_BIN:-}"   # set by the Connect installer if the zip has it
BIN_DIR="$HOME/.local/bin"
RCLONE="$BIN_DIR/rclone"
INSTALLED_SCRIPT="$BIN_DIR/drive-mount.sh"
STATE_DIR="$HOME/.local/state/drive-mount"
LABEL="com.user.drivemount"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/drive-mount.log"
EVENTS="$HOME/Library/Logs/drive-mount-events.log"
CHECK_INTERVAL="${CHECK_INTERVAL:-10}"   # seconds between health checks
REMOTE="${REMOTE_NAME}:${REMOTE_PATH}"

MOUNT_FLAGS=(
  --vfs-cache-mode full
  --vfs-cache-max-size "$CACHE_MAX_SIZE"
  --vfs-cache-max-age 72h
  --vfs-cache-min-free-space 5G
  --vfs-write-back "$WRITE_BACK"
  --poll-interval "$POLL_INTERVAL"
  --dir-cache-time 5m
  --timeout 60s
  --volname "Google Drive"
  # Google Docs/Sheets/Slides appear as small shortcut files that open in the browser
  --drive-export-formats webloc
  --log-file "$LOG"
  --log-level INFO
)
if [ "$READ_ONLY" = "yes" ]; then
  MOUNT_FLAGS+=(--read-only)
fi
add_version_dependent_flags() {
  # keep NFS file handles on disk so they survive restarts (rclone v1.68+ only;
  # the older build used on macOS 10.15 keeps them in memory instead)
  local help
  help="$("$RCLONE" nfsmount --help 2>/dev/null || true)"
  case "$help" in
    *--nfs-cache-type*) [ "$MOUNT_CMD" = "nfsmount" ] && MOUNT_FLAGS+=(--nfs-cache-type disk) ;;
  esac
  return 0
}

die() { echo "ERROR: $*" >&2; exit 1; }

log_event() {
  mkdir -p "$(dirname "$EVENTS")"
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$EVENTS"
}

notify() {
  # Desktop notification, at most once per 30 minutes to avoid spam
  local msg="$1" stamp="$STATE_DIR/last_notify" now last=0
  mkdir -p "$STATE_DIR"
  now="$(date +%s)"
  if [ -f "$stamp" ]; then last="$(cat "$stamp" 2>/dev/null || echo 0)"; fi
  if [ $((now - last)) -ge 1800 ]; then
    osascript -e "display notification \"$msg\" with title \"Google Drive\"" >/dev/null 2>&1 || true
    echo "$now" > "$stamp"
  fi
}

is_mounted() { mount | grep -F " on $LOCAL_DIR " >/dev/null 2>&1; }

force_unmount() {
  umount "$LOCAL_DIR" 2>/dev/null \
    || diskutil unmount force "$LOCAL_DIR" >/dev/null 2>&1 \
    || true
}

# While the drive is NOT mounted, the empty mount folder is made read-only so that a
# file saved there fails loudly instead of silently landing on this Mac only.
# It is unlocked again just before mounting (macOS needs write access to mount on it).
lock_mountpoint() {
  if [ -d "$LOCAL_DIR" ] && ! is_mounted; then chmod 555 "$LOCAL_DIR" 2>/dev/null || true; fi
}
unlock_mountpoint() {
  if [ -d "$LOCAL_DIR" ] && ! is_mounted; then chmod 755 "$LOCAL_DIR" 2>/dev/null || true; fi
}

account_email() {
  { "$RCLONE" config userinfo "${REMOTE_NAME}:" 2>/dev/null | sed -n 's/^[Ee]mail: *//p' | head -n 1; } || true
}

cache_dir_path() {
  local p=""
  if [ -x "$RCLONE" ]; then
    p="$("$RCLONE" config paths 2>/dev/null | sed -n 's/^Cache dir: *//p' | head -n 1 || true)"
  fi
  [ -n "$p" ] || p="$HOME/Library/Caches/rclone"
  echo "$p"
}

# Moves (never deletes) rclone's cache aside. The cache can hold files that were saved
# but not uploaded yet; keeping them separate guarantees they can never be uploaded to a
# different Google account later. Prints the new location, or nothing if there was none.
move_cache_aside() {
  local c dest
  c="$(cache_dir_path)"
  case "$c" in
    */rclone|*/rclone/*) ;;
    *) return 0 ;;
  esac
  if [ -d "$c" ] && [ -n "$(ls -A "$c" 2>/dev/null)" ]; then
    dest="$STATE_DIR/old-cache/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$dest"
    find "$c" -mindepth 1 -maxdepth 1 -exec mv {} "$dest"/ \;
    echo "$dest"
  fi
}

wait_rclone_exit() {
  local i=0
  while pgrep -f "$RCLONE" >/dev/null 2>&1; do
    i=$((i + 1))
    [ "$i" -ge 40 ] && return 1
    sleep 1
  done
  return 0
}

install_rclone() {
  if [ -x "$RCLONE" ] && "$RCLONE" version >/dev/null 2>&1; then
    return 0
  fi
  case "$(uname -m)" in
    x86_64) ARCH="amd64" ;;
    arm64)  ARCH="arm64" ;;
    *) die "Unsupported CPU type: $(uname -m)" ;;
  esac
  mkdir -p "$BIN_DIR"
  local ver tmp found osver
  osver="$(sw_vers -productVersion 2>/dev/null || echo 0)"
  # On macOS older than 10.15 the downloads can't run, so use the bundled build directly
  case "$osver" in
    10.[0-9].*|10.1[0-4]|10.1[0-4].*) install_legacy_rclone && return 0 ;;
  esac
  for ver in $RCLONE_VERSIONS; do
    [ "$ver" = "none" ] && continue
    echo "Downloading rclone $ver ..."
    tmp="$(mktemp -d)"
    if curl -fsSL -o "$tmp/rclone.zip" "https://downloads.rclone.org/${ver}/rclone-${ver}-osx-${ARCH}.zip" \
       && unzip -q "$tmp/rclone.zip" -d "$tmp"; then
      found="$(find "$tmp" -name rclone -type f | head -n 1)"
      if [ -n "$found" ]; then
        cp "$found" "$RCLONE.new"
        chmod +x "$RCLONE.new"
        if "$RCLONE.new" version >"$tmp/out" 2>&1; then
          mv -f "$RCLONE.new" "$RCLONE"
          rm -rf "$tmp"
          echo "rclone $ver works on this Mac."
          return 0
        fi
        echo "  $ver does not run on this Mac. Error was:"
        head -n 5 "$tmp/out" | sed 's/^/    /'
        rm -f "$RCLONE.new"
      fi
    else
      echo "  Download of $ver failed."
    fi
    rm -rf "$tmp"
  done
  install_legacy_rclone && return 0
  die "Could not get a working rclone for this macOS version ($osver). Copy the text above and ask for help."
}

install_legacy_rclone() {
  if [ -z "$RCLONE_LEGACY_BIN" ] || [ ! -f "$RCLONE_LEGACY_BIN" ]; then
    echo "  No bundled rclone for older macOS found next to the installer."
    return 1
  fi
  echo "Using the bundled rclone for older macOS ..."
  cp "$RCLONE_LEGACY_BIN" "$RCLONE.new"
  chmod +x "$RCLONE.new"
  # A file unzipped from a browser download is marked "quarantined", and macOS would
  # refuse to run it from a script. This only removes that mark from our own copy.
  xattr -d com.apple.quarantine "$RCLONE.new" 2>/dev/null || true
  if "$RCLONE.new" version >"$BIN_DIR/.rclone-test" 2>&1; then
    mv -f "$RCLONE.new" "$RCLONE"
    rm -f "$BIN_DIR/.rclone-test"
    echo "Bundled rclone works on this Mac."
    return 0
  fi
  echo "  The bundled rclone does not run on this Mac. Error was:"
  head -n 5 "$BIN_DIR/.rclone-test" | sed 's/^/    /'
  rm -f "$RCLONE.new" "$BIN_DIR/.rclone-test"
  return 1
}

connect_google() {
  if "$RCLONE" listremotes | grep -q "^${REMOTE_NAME}:$"; then
    echo "Already connected to Google Drive as: $(account_email)"
    echo "(To use a different Google account, run 'Disconnect Google Drive' first.)"
    return
  fi
  echo "A browser window will open. Sign in to Google and click Allow."
  "$RCLONE" config create "$REMOTE_NAME" drive scope=drive
}

wait_for_network() {
  local i=0
  while ! curl -fsS -m 5 -o /dev/null https://www.google.com/generate_204 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -ge 12 ] && return 1
    sleep 5
  done
  return 0
}

make_documents_link() {
  # A shortcut inside Documents that points to the real mount. The real mount stays
  # outside Documents on purpose: background programs are blocked from Documents unless
  # approved, and iCloud could try to sync a mounted drive.
  [ -n "$LINK_DIR" ] || return 0
  if [ -L "$LINK_DIR" ]; then
    ln -sfn "$LOCAL_DIR" "$LINK_DIR" 2>/dev/null || true
  elif [ -e "$LINK_DIR" ]; then
    echo "Note: '$LINK_DIR' already exists, so I left it alone."
  elif ln -s "$LOCAL_DIR" "$LINK_DIR" 2>/dev/null; then
    echo "Shortcut created: $LINK_DIR"
  else
    echo "Could not create the shortcut in Documents (macOS may need to allow Terminal to access Documents)."
    echo "The drive itself works at: $LOCAL_DIR"
  fi
}

remove_documents_link() {
  if [ -n "$LINK_DIR" ] && [ -L "$LINK_DIR" ]; then
    rm -f "$LINK_DIR"
  fi
}

write_launch_agent() {
  mkdir -p "$(dirname "$PLIST")"
  cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${INSTALLED_SCRIPT}</string>
    <string>run</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>15</integer>
  <key>ExitTimeOut</key>
  <integer>30</integer>
  <key>StandardErrorPath</key>
  <string>${LOG}</string>
</dict>
</plist>
EOF
}

load_agent() {
  launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
}

# ---- commands ----

cmd_setup() {
  install_rclone
  "$RCLONE" "$MOUNT_CMD" --help >/dev/null 2>&1 \
    || die "This rclone build has no '$MOUNT_CMD' command."
  connect_google

  if [ -d "$LOCAL_DIR" ] && ! is_mounted && [ -n "$(ls -A "$LOCAL_DIR" 2>/dev/null)" ]; then
    die "$LOCAL_DIR already contains files. Move them elsewhere or change LOCAL_DIR at the top of this script."
  fi
  mkdir -p "$LOCAL_DIR" "$STATE_DIR"

  self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  if [ "$self" != "$INSTALLED_SCRIPT" ]; then
    cp "$self" "$INSTALLED_SCRIPT"
  fi
  chmod +x "$INSTALLED_SCRIPT"

  write_launch_agent
  load_agent

  echo "Mounting Google Drive (this can take up to 2 minutes)..."
  for _ in $(seq 1 60); do
    if is_mounted; then
      make_documents_link
      echo "Connected as: $(account_email)"
      echo "Done. Your Drive is available at: $LOCAL_DIR (also in the Finder sidebar)."
      echo "It will mount automatically every time you log in."
      return 0
    fi
    sleep 2
  done
  echo "The mount did not appear yet. Run: $0 diagnose"
}

stop_child() {
  log_event "stop requested"
  if [ -n "${RPID:-}" ]; then
    kill -TERM "$RPID" 2>/dev/null || true
    wait "$RPID" 2>/dev/null || true
  fi
  force_unmount
  lock_mountpoint
  exit 0
}

cmd_run() {
  [ -x "$RCLONE" ] || die "rclone not installed. Run: $0 setup"
  mkdir -p "$STATE_DIR" "$LOCAL_DIR"

  # keep the logs from growing forever
  local f size
  for f in "$LOG" "$EVENTS"; do
    if [ -f "$f" ]; then
      size="$(wc -c < "$f" | tr -d ' ')"
      if [ "$size" -gt 5000000 ]; then mv -f "$f" "$f.old"; fi
    fi
  done

  if ! wait_for_network; then
    log_event "no internet connection at start - will retry"
    notify "No internet connection - Google Drive is not mounted yet. Will keep retrying."
    exit 1
  fi

  if is_mounted; then force_unmount; fi
  unlock_mountpoint

  add_version_dependent_flags
  log_event "starting ($MOUNT_CMD, $("$RCLONE" version 2>/dev/null | head -n 1))"
  "$RCLONE" "$MOUNT_CMD" "$REMOTE" "$LOCAL_DIR" "${MOUNT_FLAGS[@]}" &
  RPID=$!
  trap stop_child TERM INT

  # Health check: if the drive never appears, or macOS drops it while rclone keeps
  # running, restart everything instead of leaving a dead drive.
  local seen=0 missing=0 waited=0 reason=""
  while kill -0 "$RPID" 2>/dev/null; do
    if is_mounted; then
      seen=1
      missing=0
    elif [ "$seen" -eq 1 ]; then
      missing=$((missing + 1))
      if [ "$missing" -ge 3 ]; then reason="the drive was disconnected by macOS"; break; fi
    else
      waited=$((waited + CHECK_INTERVAL))
      if [ "$waited" -ge 120 ]; then reason="the drive did not appear within 2 minutes"; break; fi
    fi
    sleep "$CHECK_INTERVAL" &
    wait $! 2>/dev/null || true
  done

  if [ -n "$reason" ]; then
    log_event "problem: $reason - restarting"
    kill -TERM "$RPID" 2>/dev/null || true
  fi
  rc=0
  wait "$RPID" 2>/dev/null || rc=$?

  log_event "rclone stopped (exit code $rc${reason:+, $reason})"
  if [ -f "$LOG" ]; then
    { grep -E "ERROR|CRITICAL|Fatal|fatal|panic" "$LOG" | tail -n 3 | sed 's/^/    last error: /' >> "$EVENTS"; } || true
  fi
  if is_mounted; then force_unmount; fi
  lock_mountpoint
  notify "Google Drive was disconnected - reconnecting now. Details: $EVENTS"
  exit 1
}

cmd_status() {
  if is_mounted; then echo "Mounted at $LOCAL_DIR"; else echo "NOT mounted"; fi
  if [ -f "$EVENTS" ]; then
    echo "--- recent events ---"
    tail -n 10 "$EVENTS"
  fi
  if [ -f "$LOG" ]; then
    echo "--- last log lines ---"
    tail -n 15 "$LOG"
  fi
}

cmd_diagnose() {
  echo "macOS:  $(sw_vers -productVersion 2>/dev/null || echo unknown)"
  echo "rclone: $("$RCLONE" version 2>&1 | head -n 1)"
  if is_mounted; then echo "State:  mounted at $LOCAL_DIR"; else echo "State:  NOT mounted"; fi
  echo "--- connection events (last 25) ---"
  { tail -n 25 "$EVENTS" 2>/dev/null; } || true
  echo "--- errors in rclone log (last 15) ---"
  { grep -E "ERROR|CRITICAL|Fatal|fatal|panic" "$LOG" 2>/dev/null | tail -n 15; } || true
  echo "--- end of report ---"
}

cmd_stop() {
  launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
  force_unmount
  lock_mountpoint
  echo "Stopped and unmounted."
}

cmd_start() {
  [ -f "$PLIST" ] || die "Not set up yet. Run: $0 setup"
  load_agent
  echo "Starting..."
}

cmd_account() {
  local e
  e="$(account_email)"
  if [ -n "$e" ]; then echo "$e"; fi
}

cmd_disconnect() {
  [ -x "$RCLONE" ] || die "Nothing to disconnect: Google Drive is not installed."
  echo "Stopping Google Drive safely..."
  launchctl bootout "gui/$(id -u)" "$PLIST" 2>/dev/null || true
  if ! wait_rclone_exit; then
    die "Google Drive is still busy (a file may be uploading). NOTHING was deleted. Wait a minute and try again."
  fi
  if is_mounted; then force_unmount; fi
  if is_mounted; then
    die "The drive is still in use by another app. Close apps that use Google Drive files and try again. NOTHING was deleted."
  fi
  lock_mountpoint

  local moved
  moved="$(move_cache_aside)"

  if "$RCLONE" listremotes | grep -q "^${REMOTE_NAME}:$"; then
    "$RCLONE" config delete "$REMOTE_NAME"
  fi
  remove_documents_link
  rm -f "$PLIST"
  log_event "disconnected by user"

  echo "Disconnected. Your files on Google Drive were NOT touched or deleted."
  if [ -n "$moved" ]; then
    echo "A backup of the temporary cache was kept in: $moved ($(du -sh "$moved" 2>/dev/null | cut -f1))."
    echo "It is safe to delete that folder later."
  fi
  echo "To also remove Google's permission for this Mac: https://myaccount.google.com/permissions"
}

cmd_uninstall() {
  cmd_stop
  remove_documents_link
  rm -f "$PLIST"
  echo "Auto-start removed. Your files on Google Drive were not touched."
}

case "${1:-}" in
  setup)     cmd_setup ;;
  run)       cmd_run ;;
  status)    cmd_status ;;
  diagnose)  cmd_diagnose ;;
  stop)      cmd_stop ;;
  start)     cmd_start ;;
  account)   cmd_account ;;
  disconnect) cmd_disconnect ;;
  uninstall) cmd_uninstall ;;
  *) echo "Usage: $0 {setup|status|diagnose|disconnect|account|stop|start|uninstall}"; exit 1 ;;
esac
__DRIVE_MOUNT_SCRIPT__
chmod +x "$INSTALLED"

echo "Connecting... (a browser window may open for Google sign-in)"
echo
if ! "$INSTALLED" setup; then
  osascript -e 'display dialog "The connection did not finish. Details are in the Terminal window. Copy the Terminal text and send it for help." with title "Connect Google Drive" buttons {"OK"} default button "OK" with icon stop' >/dev/null 2>&1 || true
  echo; echo "Press Enter to close."; read -r _
  exit 1
fi

# Test notification (this also lets macOS ask for notification permission, if needed)
osascript -e 'display notification "Google Drive is connected. You will see alerts here if the connection breaks." with title "Google Drive"' >/dev/null 2>&1 || true

ok=0
for _ in $(seq 1 20); do
  if mount | grep -F " on $HOME/GoogleDrive " >/dev/null 2>&1; then ok=1; break; fi
  sleep 3
done

if [ "$ok" -eq 1 ]; then
  target="$HOME/GoogleDrive"
  [ -e "$HOME/Documents/Google Drive" ] && target="$HOME/Documents/Google Drive"
  acct="$("$INSTALLED" account 2>/dev/null | tr -d '"\\' | head -n 1 || true)"
  txt="Connected! Your Google Drive is in Documents > Google Drive (and in the Finder sidebar)."
  [ -n "$acct" ] && txt="$txt Account: $acct"
  if osascript -e "display dialog \"$txt\" with title \"Connect Google Drive\" buttons {\"Close\", \"Open Drive\"} default button \"Open Drive\" with icon note" 2>/dev/null | grep -q "Open Drive"; then
    open "$target"
  fi
else
  osascript -e 'display dialog "Connected, but the drive has not appeared yet. Open Terminal and run: ~/.local/bin/drive-mount.sh diagnose   and send me the text." with title "Connect Google Drive" buttons {"OK"} default button "OK"' >/dev/null 2>&1 || true
fi

echo; echo "Finished. You can close this window."
