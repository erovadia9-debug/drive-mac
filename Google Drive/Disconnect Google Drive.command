#!/bin/bash
# Disconnect Google Drive: safe. Never deletes files on Google Drive or on this Mac.
clear
echo "=== Disconnect Google Drive ==="
echo
SCRIPT="$HOME/.local/bin/drive-mount.sh"

if [ ! -x "$SCRIPT" ]; then
  osascript -e 'display dialog "Google Drive is not connected on this Mac, so there is nothing to disconnect." with title "Disconnect Google Drive" buttons {"OK"} default button "OK"' >/dev/null 2>&1 || true
  exit 0
fi

osascript <<'OSA' >/dev/null 2>&1 || { echo "Cancelled. Nothing was changed."; exit 0; }
display dialog "Disconnect Google Drive from this Mac?

• Your files on Google Drive will NOT be deleted.
• The Google Drive folder will disappear from Finder.
• To connect again (same or another account), use Connect Google Drive." with title "Disconnect Google Drive" buttons {"Cancel", "Disconnect"} default button "Cancel" with icon caution
OSA

out="$("$SCRIPT" disconnect 2>&1)"
rc=$?
echo "$out"

if [ "$rc" -eq 0 ]; then
  btn="$(osascript -e 'display dialog "Disconnected. Your files on Google Drive were not deleted." with title "Disconnect Google Drive" buttons {"Close", "Open Google permissions page"} default button "Close" with icon note' 2>/dev/null || true)"
  if printf '%s' "$btn" | grep -q "permissions"; then
    open "https://myaccount.google.com/permissions"
  fi
else
  msg="$(printf '%s' "$out" | tr -d '"\\' | tail -n 4)"
  osascript -e "display dialog \"Could not disconnect. Nothing was deleted. $msg\" with title \"Disconnect Google Drive\" buttons {\"OK\"} default button \"OK\" with icon stop" >/dev/null 2>&1 || true
fi
echo; echo "Finished. You can close this window."
