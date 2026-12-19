#!/bin/bash
# Installs an old macOS (10.14 Mojave or 10.13 High Sierra) in a QEMU virtual machine on a
# GitHub Actions Intel Mac runner (Apple hardware, Hypervisor.framework), then runs this repo's
# end-to-end test inside it.
#
# Phases:
#   prepare   download Apple's Recovery image, add our unattended-install script to it
#   phase1    boot Recovery: erase the VM disk, start Apple's installer (startosinstall)
#   phase2    boot the VM disk: the installer finishes and reaches Setup Assistant
#   phase3    on the host: create a user, enable ssh + auto-login on the VM disk (configure.sh)
#   test      boot the configured VM, copy the repo in over ssh, run tests/e2e-macos.sh
#
# Usage: run-old-macos.sh <mojave|high-sierra> <all|install|test>
set -uo pipefail

VERSION="${1:-mojave}"
WHAT="${2:-all}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
W="${VM_WORK:-$HOME/vm}"
SHOTS="$W/shots"
HOSTLOG="$W/host.log"
MON="$W/qmon.sock"
DISK_RAW="$W/target.img"
DISK_QCOW="$W/disk-$VERSION.qcow2"
KEY="$W/id_ed25519"
VMUSER="tester"
VMPASS="drivemac-ci"
SSH=(ssh -p 2222 -i "$KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR "$VMUSER@127.0.0.1")
QPID=""

mkdir -p "$W" "$SHOTS"
log() { echo "[$(date '+%H:%M:%S')] $*"; }
die() { log "FATAL: $*"; publish "fatal: $*"; stop_vm; exit 1; }

# ---------- screenshots to a branch, so progress can be looked at while the job runs ----------
SHOT_N=0
publish() {
  # $1 = note. Pushes the newest screenshot + log tail to branch vm-screens (force, 1 commit).
  [ -n "${GITHUB_RUN_ID:-}" ] || return 0
  local d="$W/pub"
  rm -rf "$d"; mkdir -p "$d"
  ls -t "$SHOTS"/*.png 2>/dev/null | head -n 6 | while read -r f; do cp "$f" "$d/"; done
  { echo "run $GITHUB_RUN_ID  $VERSION  $(date)"; echo "$1"; echo; echo "--- from the VM ---"; tail -n 200 "$HOSTLOG" 2>/dev/null
    echo; echo "--- qemu ---"; tail -n 30 "$W/qemu.out" 2>/dev/null; echo "--- serial ---"; tail -c 3000 "$W/serial.log" 2>/dev/null; } > "$d/status.txt"
  (
    cd "$d" && git init -q && git checkout -q -b vm-screens \
      && git add -A && git -c user.name=ci -c user.email=ci@localhost commit -qm "vm $VERSION: $1" \
      && git push -qf "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPOSITORY}.git" vm-screens
  ) >/dev/null 2>&1 || true
}

mon() { python3 -c '
import socket,sys,time
s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.2); s.recv(65536)
s.sendall((sys.argv[2]+"\n").encode()); time.sleep(1.0)
try: print(s.recv(65536).decode(errors="replace"))
except Exception: pass
' "$MON" "$1" 2>/dev/null; }

shot() {
  # Takes a screenshot; prints mean brightness 0-255 of it.
  SHOT_N=$((SHOT_N + 1))
  local base; base="$SHOTS/$(printf '%04d' "$SHOT_N")-$1"
  mon "screendump $base.ppm" >/dev/null
  python3 "$REPO/vm/ppm2png.py" "$base.ppm" "$base.png" 2>/dev/null || true
  python3 - "$base.ppm" <<'PY' 2>/dev/null || echo 0
import sys
d=open(sys.argv[1],'rb').read()
# P6 header: magic, width, height, maxval, then RGB bytes
parts=d.split(b'\n',3); px=parts[3]
step=max(1,len(px)//300000)
v=px[::step]; print(int(sum(v)/max(1,len(v))))
PY
  rm -f "$base.ppm"
}

start_vm() {
  # $@ = extra drives
  # Keep the firmware's NVRAM between boots: the installer stores which disk to boot next there.
  [ -f "$W/OVMF_VARS.fd" ] || cp "$W/OVMF_VARS.fd.orig" "$W/OVMF_VARS.fd"
  rm -f "$MON"
  local args=(
    -accel hvf -m 4096 -smp 2,cores=2
    -cpu Penryn,vendor=GenuineIntel,+invtsc,vmware-cpuid-freq=on,+ssse3,+sse4.2,+popcnt,+avx,+aes,+xsave,+xsaveopt,check
    -machine q35
    -device qemu-xhci,id=xhci -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0
    -device isa-applesmc,osk="ourhardworkbythesewordsguardedpleasedontsteal(c)AppleComputerInc"
    -drive if=pflash,format=raw,readonly=on,file="$W/OVMF_CODE.fd"
    -drive if=pflash,format=raw,file="$W/OVMF_VARS.fd"
    -smbios type=2
    -device ich9-ahci,id=sata
    -drive id=OpenCoreBoot,if=none,snapshot=on,format=raw,file="${OCIMG:-$W/OpenCore.img}"
    -device ide-hd,bus=sata.2,drive=OpenCoreBoot
    "$@"
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 -device vmxnet3,netdev=net0,id=net0,mac=52:54:00:c9:18:27
    -device vmware-svga
    -display none -vnc 127.0.0.1:1
    -monitor unix:"$MON",server,nowait
    -serial file:"$W/serial.log"
  )
  log "starting QEMU: $*"
  qemu-system-x86_64 "${args[@]}" > "$W/qemu.out" 2>&1 &
  QPID=$!
  sleep 5
  kill -0 "$QPID" 2>/dev/null || { cat "$W/qemu.out"; die "QEMU did not start"; }
}

stop_vm() {
  [ -n "$QPID" ] || return 0
  mon "quit" >/dev/null 2>&1 || true
  sleep 3
  kill "$QPID" 2>/dev/null || true
  wait "$QPID" 2>/dev/null || true
  QPID=""
}

make_opencore() {
  # Two copies of OSX-KVM's OpenCore:
  #  OpenCore-rec.img  (phase 1) ScanPolicy 0x10F0303 hides the "EFI" entry (OpenCore's own disk,
  #                    which loops back to the picker), so the Recovery image boots by itself.
  #  OpenCore.img      (later)   ScanPolicy 0, needed to see Mojave's APFS disk; the disk to
  #                    boot comes from the NVRAM the installer writes, which is kept between boots.
  oc_variant "$1" "$W/OpenCore-rec.img" 17760771
  oc_variant "$1" "$W/OpenCore.img" 0
}

oc_variant() {
  local raw="$2" dev efi
  qemu-img convert -O raw "$1" "$raw" || die "OpenCore convert failed"
  dev="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$raw" | awk 'NR==1{print $1}')"
  efi="$(diskutil list "$dev" | awk '/EFI/ {print $NF; exit}')"
  [ -n "$efi" ] || efi="${dev}s1"
  mkdir -p "$W/ocmnt"
  diskutil mount -mountPoint "$W/ocmnt" "$efi" >/dev/null || sudo diskutil mount -mountPoint "$W/ocmnt" "$efi" >/dev/null || die "OpenCore mount failed"
  local cfg="$W/ocmnt/EFI/OC/config.plist" PB=/usr/libexec/PlistBuddy
  [ -f "$cfg" ] || die "OpenCore config.plist not found"
  $PB -c "Set :Misc:Security:ScanPolicy $3" "$cfg"
  $PB -c "Set :Misc:Boot:ShowPicker false" "$cfg"
  $PB -c "Set :Misc:Boot:Timeout 0" "$cfg"
  if [ -f "$W/apfs.efi" ]; then
    # OpenCore could not read Mojave's APFS disk on its own; load Mojave's own APFS driver
    cp "$W/apfs.efi" "$W/ocmnt/EFI/OC/Drivers/apfs.efi"
    $PB -c "Add :UEFI:Drivers:0 dict" "$cfg"
    $PB -c "Add :UEFI:Drivers:0:Path string apfs.efi" "$cfg"
    $PB -c "Add :UEFI:Drivers:0:Enabled bool true" "$cfg"
    $PB -c "Add :UEFI:Drivers:0:LoadEarly bool false" "$cfg"
    $PB -c "Add :UEFI:Drivers:0:Arguments string" "$cfg"
    $PB -c "Add :UEFI:Drivers:0:Comment string Mojave APFS driver" "$cfg"
    log "OpenCore $(basename "$raw"): added Mojave's apfs.efi"
  fi
  log "OpenCore $(basename "$raw"): ScanPolicy=$($PB -c 'Print :Misc:Security:ScanPolicy' "$cfg") ShowPicker=$($PB -c 'Print :Misc:Boot:ShowPicker' "$cfg")"
  diskutil unmount "$W/ocmnt" >/dev/null || sudo diskutil unmount force "$W/ocmnt" >/dev/null
  hdiutil detach "$dev" >/dev/null || hdiutil detach -force "$dev" >/dev/null
}

install_qemu() {
  # Homebrew no longer has prebuilt packages for Intel Macs (it builds QEMU from source for
  # an hour), so use MacPorts, which still ships prebuilt QEMU for Intel macOS.
  export PATH="/opt/local/bin:/opt/local/sbin:$PATH"
  if ! command -v qemu-system-x86_64 >/dev/null; then
    if ! command -v port >/dev/null; then
      local maj tag name url
      maj="$(sw_vers -productVersion | cut -d. -f1)"
      case "$maj" in 15) name="15-Sequoia" ;; 26) name="26-Tahoe" ;; 14) name="14-Sonoma" ;; *) name="$maj" ;; esac
      tag="$(curl -fsSL https://api.github.com/repos/macports/macports-base/releases/latest | python3 -c 'import json,sys; print(json.load(sys.stdin)["tag_name"])')"
      url="https://github.com/macports/macports-base/releases/download/${tag}/MacPorts-${tag#v}-${name}.pkg"
      log "installing MacPorts $tag ($url)"
      curl -fsSL -o "$W/macports.pkg" "$url" || die "MacPorts download failed"
      sudo installer -pkg "$W/macports.pkg" -target / >/dev/null || die "MacPorts install failed"
    fi
    log "installing QEMU from MacPorts (prebuilt)"
    sudo port -N -q install qemu 2>&1 | tail -n 20 || true
  fi
  command -v qemu-system-x86_64 >/dev/null || die "QEMU is not installed"
  qemu-system-x86_64 --version | head -n 1
  codesign -d --entitlements - "$(command -v qemu-system-x86_64)" 2>&1 | grep -i hypervisor || log "warning: QEMU may lack the hypervisor entitlement"
}

# ---------------------------------------------------------------------------------------------
prepare() {
  log "=== prepare ($VERSION) ==="
  df -h "$HOME" | tail -n 1
  publish "prepare started"
  install_qemu

  local k="$W/osxkvm"
  [ -d "$k" ] || git clone -q --depth 1 https://github.com/kholia/OSX-KVM "$k" || die "clone OSX-KVM failed"
  cp "$k/OVMF_CODE_4M.fd" "$W/OVMF_CODE.fd"
  cp "$k/OVMF_VARS-1024x768.fd" "$W/OVMF_VARS.fd.orig"
  make_opencore "$k/OpenCore/OpenCore.qcow2"

  log "downloading the $VERSION Recovery image from Apple"
  # run under a pseudo-terminal: the script's progress bar needs a terminal size, and its
  # chunklist verification fails without one
  (cd "$W" && script -q /dev/null python3 "$k/fetch-macOS-v2.py" -s "$VERSION" -o "$W/rec" | tr '\r' '\n' | grep -vE "MB \|" ) || die "recovery download failed"
  local bs; bs="$(ls "$W"/BaseSystem.dmg "$W"/RecoveryImage.dmg "$W"/rec/*.dmg 2>/dev/null | head -n 1)"   # the script saves into the current folder
  [ -f "$bs" ] || die "no BaseSystem.dmg"
  ls -l "$W"

  log "adding the unattended-install script to Recovery"
  rm -f "$W/rw.dmg"
  hdiutil convert "$bs" -format UDRW -o "$W/rw.dmg" >/dev/null || die "convert failed"
  hdiutil resize -size 3g "$W/rw.dmg" || log "resize failed (continuing)"
  local mp
  mp="$(hdiutil attach "$W/rw.dmg" -nobrowse -owners on | awk -F'\t' '/\/Volumes\// {print $NF}' | tail -n 1)"
  [ -d "$mp" ] || die "could not mount recovery image"
  log "mounted at: $mp ($(cat "$mp/System/Library/CoreServices/SystemVersion.plist" | grep -A1 ProductVersion | tail -n 1))"
  # Mojave's own APFS boot driver, for OpenCore (see oc_variant)
  cp "$mp/usr/standalone/i386/apfs.efi" "$W/apfs.efi" && log "copied apfs.efi from Recovery" || log "warning: no apfs.efi in Recovery"
  sudo cp "$REPO/vm/recovery-auto.sh" "$mp/var/root/recovery-auto.sh" || sudo cp "$REPO/vm/recovery-auto.sh" "$mp/private/var/root/recovery-auto.sh"
  for d in "$mp/Library/LaunchDaemons" "$mp/System/Library/LaunchDaemons"; do
    sudo mkdir -p "$d"
    sudo cp "$REPO/vm/auto.plist" "$d/ci.drivemac.recovery-auto.plist"
    sudo chown root:wheel "$d/ci.drivemac.recovery-auto.plist"
    sudo chmod 644 "$d/ci.drivemac.recovery-auto.plist"
  done
  ls -la "$mp" | head -n 30
  hdiutil detach "$mp" >/dev/null || hdiutil detach -force "$mp" >/dev/null
  rm -f "$W/base.cdr" "$W/base.img"
  hdiutil convert "$W/rw.dmg" -format UDTO -o "$W/base" >/dev/null || die "convert to raw failed"
  mv "$W/base.cdr" "$W/base.img"
  rm -f "$W/rw.dmg"
  make_opencore "$k/OpenCore/OpenCore.qcow2"
  ls -l "$W"
}

phase1() {
  log "=== phase 1: Recovery erases the disk and starts the installer ==="
  rm -f "$DISK_RAW" "$W/OVMF_VARS.fd"; mkfile -n 64g "$DISK_RAW"
  python3 "$REPO/vm/hostlog.py" "$HOSTLOG" & HLPID=$!
  OCIMG="$W/OpenCore-rec.img" start_vm -device ide-hd,bus=sata.3,drive=Rec -drive id=Rec,if=none,format=raw,file="$W/base.img" \
           -device ide-hd,bus=sata.4,drive=HD -drive id=HD,if=none,format=raw,file="$DISK_RAW"
  local t0; t0=$(date +%s)
  while :; do
    sleep 60
    local el=$(( $(date +%s) - t0 ))
    local b; b="$(shot "p1")"
    log "phase1 ${el}s brightness=$b | $(tail -n 1 "$HOSTLOG" 2>/dev/null)"
    { [ "$el" -lt 700 ] || [ $((el % 300)) -lt 60 ]; } && publish "phase1 ${el}s brightness=$b"
    if grep -q "PREPARED" "$HOSTLOG" 2>/dev/null; then
      log "installer prepared; giving it 30 s to finish writing"; sleep 30; break
    fi
    if grep -q "PHASE1-DONE" "$HOSTLOG" 2>/dev/null; then
      grep -q "startosinstall exited 0" "$HOSTLOG" || { tail -n 40 "$HOSTLOG"; die "startosinstall failed"; }
      break
    fi
    grep -q "ERROR" "$HOSTLOG" 2>/dev/null && { tail -n 40 "$HOSTLOG"; die "recovery script error"; }
    kill -0 "$QPID" 2>/dev/null || { cat "$W/qemu.out"; die "QEMU exited"; }
    [ "$el" -gt 5400 ] && die "phase 1 took over 90 min"
  done
  publish "phase1 done"
  stop_vm
  kill "$HLPID" 2>/dev/null || true
}

phase2() {
  log "=== phase 2: installing macOS from the VM disk (can take 30-90 min) ==="
  start_vm -device ide-hd,bus=sata.4,drive=HD -drive id=HD,if=none,format=raw,file="$DISK_RAW"
  local t0 bright=0; t0=$(date +%s)
  while :; do
    sleep 60
    local el=$(( $(date +%s) - t0 ))
    local b; b="$(shot "p2")"
    log "phase2 ${el}s brightness=$b"
    { [ "$el" -lt 700 ] || [ $((el % 300)) -lt 60 ]; } && publish "phase2 ${el}s brightness=$b"
    # Setup Assistant (install finished) is a bright screen; the installer is dark/grey
    if [ "$b" -gt 150 ]; then bright=$((bright + 1)); else bright=0; fi
    [ "$bright" -ge 3 ] && break
    kill -0 "$QPID" 2>/dev/null || { cat "$W/qemu.out"; die "QEMU exited"; }
    [ "$el" -gt 9000 ] && die "phase 2 took over 150 min"
  done
  publish "phase2 done: Setup Assistant reached"
  mon "system_powerdown" >/dev/null; sleep 60
  stop_vm
}

phase3() {
  log "=== phase 3: configure the installed system (user, ssh, auto-login) ==="
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -f "$KEY"
  local dev
  dev="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$DISK_RAW" | awk 'NR==1{print $1}')"
  [ -n "$dev" ] || die "could not attach VM disk"
  diskutil list "$dev"
  sleep 3
  local vol
  vol="$(diskutil list | awk '/APFS Volume MacHD/ {print $NF}' | head -n 1)"
  [ -n "$vol" ] || vol="$(diskutil list | awk '/MacHD/ {print $NF}' | head -n 1)"
  [ -n "$vol" ] || die "MacHD volume not found"
  sudo mkdir -p /tmp/vmroot
  sudo diskutil mount -mountOptions nobrowse -mountPoint /tmp/vmroot "$vol" || die "mount failed"
  sudo diskutil enableOwnership /tmp/vmroot || true
  sudo mdutil -i off /tmp/vmroot >/dev/null 2>&1 || true
  sudo env DV_ROOT=/tmp/vmroot DV_USER="$VMUSER" DV_PASS="$VMPASS" DV_KEY="$(cat "$KEY.pub")" DV_NAME="CI Tester" DV_HOST="old-mac-ci" \
    sh "$REPO/vm/configure.sh" || die "configure failed"
  sudo diskutil unmount /tmp/vmroot || sudo diskutil unmount force /tmp/vmroot
  hdiutil detach "$dev" || hdiutil detach -force "$dev"
  log "converting the VM disk to compressed qcow2 (for the cache)"
  qemu-img convert -p -O qcow2 -c "$DISK_RAW" "$DISK_QCOW" | tail -n 1 || die "qemu-img convert failed"
  rm -f "$DISK_RAW"
  ls -lh "$W"
}

run_tests() {
  log "=== test: boot the old macOS and run the end-to-end test inside it ==="
  [ -f "$DISK_QCOW" ] || die "no installed VM disk"
  [ -f "$KEY" ] || die "no ssh key (it is cached with the disk)"
  [ -f "$W/OpenCore.img" ] || prepare_boot_only
  start_vm -device ide-hd,bus=sata.4,drive=HD -drive id=HD,if=none,format=qcow2,file="$DISK_QCOW"
  local t0; t0=$(date +%s)
  until "${SSH[@]}" true 2>/dev/null; do
    sleep 20
    local el=$(( $(date +%s) - t0 ))
    [ $((el % 120)) -lt 20 ] && { b="$(shot "boot")"; log "waiting for ssh ${el}s brightness=$b"; publish "boot ${el}s"; }
    [ "$el" -gt 1800 ] && die "ssh did not come up within 30 min"
  done
  log "ssh is up"
  "${SSH[@]}" 'sw_vers; uname -m; id; launchctl print gui/$(id -u) >/dev/null 2>&1 && echo "GUI session: yes" || echo "GUI session: NO"'
  sleep 30   # let the login session settle
  tar -C "$REPO" -czf - --exclude .git . | "${SSH[@]}" 'rm -rf ~/repo && mkdir ~/repo && tar -C ~/repo -xzf -'
  shot "before-tests" >/dev/null
  "${SSH[@]}" 'cd ~/repo && /bin/bash tests/e2e-macos.sh' 2>&1 | tee "$W/e2e.log"
  local rc=${PIPESTATUS[0]}
  "${SSH[@]}" 'echo "--- events ---"; cat ~/Library/Logs/drive-mount-events.log 2>/dev/null; echo "--- rclone log ---"; tail -n 60 ~/Library/Logs/drive-mount.log 2>/dev/null' || true
  shot "after-tests" >/dev/null
  publish "tests finished rc=$rc"
  stop_vm
  return "$rc"
}

prepare_boot_only() {
  local k="$W/osxkvm"
  install_qemu
  [ -d "$k" ] || git clone -q --depth 1 https://github.com/kholia/OSX-KVM "$k" || die "clone OSX-KVM failed"
  cp "$k/OVMF_CODE_4M.fd" "$W/OVMF_CODE.fd"
  cp "$k/OVMF_VARS-1024x768.fd" "$W/OVMF_VARS.fd.orig"
  make_opencore "$k/OpenCore/OpenCore.qcow2"
}

trap 'stop_vm' EXIT
case "$WHAT" in
  install) prepare && phase1 && phase2 && phase3 ;;
  test)    run_tests ;;
  all)     prepare && phase1 && phase2 && phase3 && run_tests ;;
  *) echo "usage: $0 <mojave|high-sierra> <all|install|test>"; exit 2 ;;
esac
