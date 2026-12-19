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

diskutil eraseDisk APFS "MacHD" GPT "$disk" 2>&1 | post
[ -d "/Volumes/MacHD" ] || { say "ERROR erase failed"; exit 1; }

app=$(ls -d /Install\ macOS*.app 2>/dev/null | head -n 1)
[ -n "$app" ] || { say "ERROR no installer app in Recovery"; ls / | post; exit 1; }
say "installer: $app"
"$app/Contents/Resources/startosinstall" --usage 2>&1 | head -n 40 | post

# Stream installer output to the host every 20 s
"$app/Contents/Resources/startosinstall" --agreetolicense --volume "/Volumes/MacHD" --nointeraction \
  --rebootdelay 600 > /tmp/startosinstall.log 2>&1 &
pid=$!
while kill -0 "$pid" 2>/dev/null; do
  sleep 20
  tail -c 300 /tmp/startosinstall.log | tr '\r' '\n' | tail -n 2 | post
done
wait "$pid"; rc=$?
tail -c 2000 /tmp/startosinstall.log | post
say "startosinstall exited $rc"
say "PHASE1-DONE"
