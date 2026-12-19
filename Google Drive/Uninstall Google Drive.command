#!/bin/bash
# Uninstall Google Drive: disconnects safely, then removes the program files.
# Never deletes files on Google Drive. Never deletes the backup of unsent cached data.
clear
echo "=== Uninstall Google Drive ==="
echo
SCRIPT="$HOME/.local/bin/drive-mount.sh"
RCLONE="$HOME/.local/bin/rclone"

if [ ! -e "$SCRIPT" ] && [ ! -e "$RCLONE" ]; then
  osascript -e 'display dialog "Google Drive is not installed on this Mac, so there is nothing to remove." with title "Uninstall Google Drive" buttons {"OK"} default button "OK"' >/dev/null 2>&1 || true
  exit 0
fi

osascript <<'OSA' >/dev/null 2>&1 || { echo "Cancelled. Nothing was changed."; exit 0; }
display dialog "Remove Google Drive completely from this Mac?

• Your files on Google Drive will NOT be deleted.
• The drive is disconnected and the program files are removed.
• To use it again later, run Connect Google Drive." with title "Uninstall Google Drive" buttons {"Cancel", "Uninstall"} default button "Cancel" with icon caution
OSA

if [ -x "$SCRIPT" ]; then
  out="$("$SCRIPT" disconnect 2>&1)"
  rc=$?
  echo "$out"
  if [ "$rc" -ne 0 ]; then
    msg="$(printf '%s' "$out" | tr -d '"\\' | tail -n 4)"
    osascript -e "display dialog \"Could not uninstall. Nothing was deleted. $msg\" with title \"Uninstall Google Drive\" buttons {\"OK\"} default button \"OK\" with icon stop" >/dev/null 2>&1 || true
    echo; echo "Press Enter to close."; read -r _
    exit 1
  fi
fi

# Remove only the program's own files (not user data)
rm -f "$SCRIPT" "$RCLONE" "$RCLONE.new"
rm -f "$HOME/Library/Logs/drive-mount.log" "$HOME/Library/Logs/drive-mount.log.old" \
      "$HOME/Library/Logs/drive-mount-events.log" "$HOME/Library/Logs/drive-mount-events.log.old"
rm -f "$HOME/.local/state/drive-mount/last_notify"
# These only succeed if the folders are empty, so nothing of yours can be removed
chmod 755 "$HOME/GoogleDrive" 2>/dev/null
rmdir "$HOME/GoogleDrive" 2>/dev/null
rmdir "$HOME/.local/state/drive-mount" 2>/dev/null

echo
echo "Google Drive was removed from this Mac. Your files on Google Drive were not touched."
if [ -d "$HOME/.local/state/drive-mount/old-cache" ]; then
  echo "A backup of unsent cached data was kept in: ~/.local/state/drive-mount/old-cache (safe to delete)."
fi
osascript -e 'display dialog "Google Drive was removed from this Mac. Your files on Google Drive were not deleted." with title "Uninstall Google Drive" buttons {"Close"} default button "Close" with icon note' >/dev/null 2>&1 || true
echo; echo "Finished. You can close this window."
