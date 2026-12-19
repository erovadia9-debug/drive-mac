#!/bin/sh
# Runs inside the macOS Recovery (BaseSystem) of the test VM, started by launchd at boot.
# Erases the VM's empty disk and starts Apple's installer unattended. Progress is posted to
# the host (QEMU user networking: the host is 10.0.2.2) so the CI job can follow it.
# This only ever runs inside a throwaway virtual machine.
HOST="http://10.0.2.2:8099"
post() { /usr/bin/curl -s -m 10 --data-binary @- "$HOST/log" >/dev/null 2>&1 || true; }
say() { echo "[recovery] $*" | post; }

sleep 20
say "started: $(sw_vers -productVersion 2>/dev/null) $(date)"
i=0
until /usr/bin/curl -s -m 5 -o /dev/null "$HOST/ping"; do
  i=$((i + 1)); [ "$i" -gt 60 ] && break; sleep 5
done
say "network up"
diskutil list 2>&1 | post

# The VM's target disk: the one physical disk larger than 30 GB
disk=""
for d in $(diskutil list | awk '/^\/dev\/disk[0-9]+ \(.*physical/ {print $1}'); do
  sz=$(diskutil info "$d" | awk -F'[()]' '/Disk Size/ {print $2}' | awk '{print $1}')
  [ -n "$sz" ] && [ "$sz" -gt 30000000000 ] && disk="$d"
done
[ -n "$disk" ] || { say "ERROR no target disk found"; exit 1; }
say "target disk: $disk"

# Already prepared on an earlier boot? Then never erase again: just tell the host.
if [ -d "/Volumes/MacHD/macOS Install Data" ]; then
  say "PREPARED (found macOS Install Data from an earlier boot)"
  exit 0
fi

diskutil eraseDisk APFS "MacHD" GPT "$disk" 2>&1 | post
[ -d "/Volumes/MacHD" ] || { say "ERROR erase failed"; exit 1; }

app=$(ls -d /Install\ macOS*.app 2>/dev/null | head -n 1)
[ -n "$app" ] || { say "ERROR no installer app in Recovery"; ls / | post; exit 1; }
say "installer: $app"
"$app/Contents/Resources/startosinstall" --usage 2>&1 | head -n 40 | post

# startosinstall signals us (SIGUSR1) when the prepare phase is done; the host then powers
# the VM off and boots the VM disk, where the actual install runs.
trap 'say "PREPARED (startosinstall signalled)"' USR1
# Run under a pseudo-terminal so its progress output is not buffered.
set -- "$app/Contents/Resources/startosinstall" --agreetolicense --volume "/Volumes/MacHD" --rebootdelay 300 --pidtosignal $$
if [ -x /usr/bin/script ]; then
  /usr/bin/script -q /tmp/startosinstall.log "$@" >/dev/null 2>&1 &
else
  say "(no 'script' in Recovery; output may be buffered)"
  "$@" > /tmp/startosinstall.log 2>&1 &
fi
pid=$!
while kill -0 "$pid" 2>/dev/null; do
  sleep 20
  tail -c 300 /tmp/startosinstall.log | tr '\r' '\n' | grep -v '^$' | tail -n 1 | post
  [ -d "/Volumes/MacHD/macOS Install Data" ] && [ ! -f /tmp/said-staging ] && { say "staging folder created"; touch /tmp/said-staging; }
done
wait "$pid"; rc=$?
tail -c 2000 /tmp/startosinstall.log | post
say "startosinstall exited $rc"
say "PHASE1-DONE"
