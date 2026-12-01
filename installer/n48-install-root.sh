#!/bin/sh
# n48-install-root.sh - the privileged part of "RDNA4 Install" / "RDNA4 Uninstall". Run by the GUI through macOS's administrator dialog.
#
#   n48-install-root.sh find-efi            list EFI partitions that hold OpenCore (one per line: <device>\t<mount point>)
#   n48-install-root.sh plan <efi-mount> <release-dir>      what install would change, in plain words; changes nothing
#   n48-install-root.sh install <efi-mount> <release-dir>
#   n48-install-root.sh uninstall
#   n48-install-root.sh manifest <efi-mount> write only the desktop service's manifest (for a manual install, see README-INSTALL.md;
#                                            run again after replacing a driver file or updating macOS)
#
# Changes ONLY what the receipt lists: our kexts in EFI/OC/Kexts (+ Lilu / AMFIAnchor if the EFI has none), their Kernel -> Add
# entries and our boot-args in config.plist (after a dated backup next to it), our files under /Library and /usr/local/navi48,
# the driver's own NVRAM keys. Never: SIP, other kexts, other config.plist sections, the user's own anchors, a restart.
# `install` detects a valid receipt and performs an in-place update. The original pre-install config/kext baseline is immutable; updates keep one
# error-rollback copy in the transaction and never turn the previous driver release into the uninstall target.
# Uninstall records the EFI device in the receipt for new installs; for older receipts it finds the EFI by the unique backup name.
# It validates the backup and restores config.plist before removing any driver file. If the receipt cannot be resolved, nothing is removed.
# Testing: N48_ROOT=<dir> puts every system path under <dir>; N48_FAKE=1 replaces diskutil / nvram / kmutil / launchctl by log lines.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
HERE=$(cd "$(dirname "$0")" && pwd)
R=${N48_ROOT:-}
PB=/usr/libexec/PlistBuddy
GUID=7C436110-AB2A-4BBB-A880-FE41995C9F82
STATE="$R/Library/Application Support/RDNA4"
RECEIPT_FILE="$STATE/receipt.txt"
RECEIPT="$RECEIPT_FILE"
INSTALL_MODE=fresh
SKIP_UPDATE=0
UPDATE_STAMP=
TX_ACTIVE=0
TX_ACTIONS=
TX_NVRAM=
TX_EFI=
EFI_TX_BACKUP_ROOT=
RELEASE_ID=
RELEASE_LABEL=
BASELINE_BAK=
K=
EXTENSIONS_CHANGED=0
EXTENSION_LOAD_FAILED=0
PROBE_PATH=
LOCK_DIR=
LOCK_HELD=0
log() { echo "rdna4: $*"; }
die() { echo "rdna4: ERROR: $*" >&2; exit 1; }
sys() { if [ "${N48_FAKE:-0}" = 1 ]; then log "(fake) $*"; else "$@"; fi; }
note() {   # receipt line: <kind>\t<value>; EFI paths stay under the original recorded mount
  note_kind=$1; note_value=$2
  case "$note_kind" in
    efi-file|efi-moved-aside)
      if [ "${INSTALL_MODE:-fresh}" = update ] && [ -n "${RECORDED_EFI:-}" ] && [ -n "${EFI:-}" ]; then
        case "$note_value" in
          "$EFI"/*) note_value="$RECORDED_EFI/${note_value#"$EFI"/}" ;;
        esac
      fi
      ;;
  esac
  echo "$note_kind	$note_value" >> "$RECEIPT"
}

[ "$(id -u)" = 0 ] || [ "${N48_FAKE:-0}" = 1 ] || die "must run as administrator (through the installer)"

# ---------- EFI ----------
find_efi() {
  if [ "${N48_FAKE:-0}" = 1 ]; then
    [ -n "${N48_EFI:-}" ] && printf '%s\t%s\n' "${N48_EFI_DEVICE:-fake}" "$N48_EFI"
    [ -n "${N48_EFI2:-}" ] && printf '%s\t%s\n' "${N48_EFI2_DEVICE:-fake}" "$N48_EFI2"
    return 0
  fi
  for dev in $(diskutil list | awk '/EFI/ {print $NF}' | grep '^disk'); do
    mp=$(diskutil info "$dev" | awk -F': *' '/Mount Point/ {print $2}')
    if [ -z "$mp" ]; then diskutil mount "$dev" >/dev/null 2>&1 || continue; mp=$(diskutil info "$dev" | awk -F': *' '/Mount Point/ {print $2}'); fi
    [ -n "$mp" ] && [ -f "$mp/EFI/OC/config.plist" ] && [ -f "$mp/EFI/OC/OpenCore.efi" ] && printf '%s\t%s\n' "$dev" "$mp"
  done
  return 0
}

receipt_value() { awk -F'\t' -v key="$1" '$1==key {print $2; exit}' "$RECEIPT"; }
receipt_records() {   # kind, exact value
  lookup=$2
  case "$1" in
    efi-file|efi-moved-aside)
      if [ -n "${RECORDED_EFI:-}" ] && [ -n "${EFI:-}" ]; then
        case "$lookup" in
          "$EFI"/*) lookup="$RECORDED_EFI/${lookup#"$EFI"/}" ;;
        esac
      fi
      ;;
  esac
  [ -f "$RECEIPT" ] && awk -F'\t' -v kind="$1" -v value="$lookup" '
    $1==kind && $2==value { found=1; exit }
    END { exit !found }
  ' "$RECEIPT"
}

disk_info() {   # $1 = device or mount point, $2 = diskutil -plist key
  if [ "${N48_FAKE:-0}" = 1 ]; then return 1; fi
  diskutil info -plist "$1" 2>/dev/null | plutil -extract "$2" raw -o - - 2>/dev/null
}

map_efi_path() {   # map a path under the recorded mount to the mount found now
  p=$1
  case "$p" in
    "$RECORDED_EFI"/*) printf '%s/%s\n' "$EFI" "${p#"$RECORDED_EFI"/}" ;;
    *) printf '%s\n' "$p" ;;
  esac
}

resolve_receipt_efi() {   # $1: allow-missing-config while a transaction is repaired first
  RECORDED_EFI=$(receipt_value efi)
  old_backup=$(receipt_value config-backup)
  backup_name=${old_backup##*/}
  want_dev=$(receipt_value efi-device)
  want_uuid=$(receipt_value efi-uuid)
  [ -n "$RECORDED_EFI" ] || die "receipt has no EFI mount point"
  [ -n "$backup_name" ] || die "receipt has no config backup"

  EFI=
  if [ -f "$old_backup" ]; then
    if [ "${N48_FAKE:-0}" = 1 ] || [ -z "$want_dev" ] || [ "$(disk_info "$RECORDED_EFI" DeviceIdentifier || true)" = "$want_dev" ]; then
      EFI=$RECORDED_EFI
    fi
  fi
  if [ -z "$EFI" ]; then
    scan="$work/efi-candidates"
    found="$work/efi-found"
    : > "$found"
    find_efi > "$scan"

    if [ -n "$want_dev" ]; then
      while IFS='	' read -r dev mount; do
        [ "$dev" = "$want_dev" ] && printf '%s\t%s\n' "$dev" "$mount" >> "$found"
      done < "$scan"
    fi

    if [ ! -s "$found" ] && [ -n "$want_uuid" ]; then
      while IFS='	' read -r dev mount; do
        have_uuid=$(disk_info "$mount" VolumeUUID || true)
        [ "$have_uuid" = "$want_uuid" ] && printf '%s\t%s\n' "$dev" "$mount" >> "$found"
      done < "$scan"
    fi

    if [ ! -s "$found" ]; then
      while IFS='	' read -r dev mount; do
        [ -f "$mount/EFI/OC/$backup_name" ] && printf '%s\t%s\n' "$dev" "$mount" >> "$found"
      done < "$scan"
    fi

    n=$(wc -l < "$found" | tr -d ' ')
    [ "$n" -eq 1 ] || die "cannot identify the EFI partition holding $backup_name (found $n candidates)"
    IFS='	' read -r efi_dev EFI < "$found"
  fi

  CFG="$EFI/EFI/OC/config.plist"
  BAK="$EFI/EFI/OC/$backup_name"
  [ "${1:-}" = allow-missing-config ] || [ -f "$CFG" ] || die "OpenCore config.plist is missing on $EFI"
  [ -f "$BAK" ] || die "the pre-install config backup is missing on $EFI: nothing was removed"
  log "EFI resolved at $EFI (${efi_dev:-mounted path})"
}

# ---------- config.plist (PlistBuddy, one command per call: many -c in one call abort on macOS 26) ----------
pb() { $PB -c "$1" "$CFG" >/dev/null 2>&1; }
pbq() { $PB -c "$1" "$CFG" 2>/dev/null; }
kext_index() {   # index of the Kernel -> Add entry whose BundlePath is $1, or -1
  n=$(pbq "Print :Kernel:Add" | grep -c "BundlePath = " || true); i=0
  while [ $i -lt "$n" ]; do [ "$(pbq "Print :Kernel:Add:$i:BundlePath")" = "$1" ] && { echo $i; return; }; i=$((i + 1)); done
  echo -1
}
kext_entries() {   # number of Kernel -> Add entries whose BundlePath is $1
  pbq "Print :Kernel:Add" | awk -v p="$1" '
    /BundlePath = / { n++; if ($0 ~ ("BundlePath = " p "$")) matches++ }
    END { print matches + 0 }
  '
}
kext_count() { pbq "Print :Kernel:Add" | grep -c "BundlePath = " || true; }
add_kext_entry() {   # $1 index (insert position), $2 BundlePath, $3 ExecutablePath ('' = codeless), $4 MinKernel, $5 MaxKernel
  pb "Add :Kernel:Add:$1 dict" || die "config.plist: cannot add a Kernel -> Add entry"
  e=":Kernel:Add:$1"
  pb "Add $e:Arch string Any"; pb "Add $e:BundlePath string $2"; pb "Add $e:Comment string RDNA4 driver"
  pb "Add $e:Enabled bool true"; pb "Add $e:ExecutablePath string $3"; pb "Add $e:MaxKernel string $5"
  pb "Add $e:MinKernel string $4"; pb "Add $e:PlistPath string Contents/Info.plist"
  [ "$(pbq "Print $e:BundlePath")" = "$2" ] || die "config.plist: entry for $2 did not stick"
}
set_config_value() {   # path, type, value; replacing also repairs a field whose old type was wrong
  value=$3
  if pbq "Print $1" >/dev/null 2>&1; then pb "Delete $1" || die "config.plist: cannot replace $1"; fi
  if [ -n "$value" ]; then
    pb "Add $1 $2 $value" || die "config.plist: cannot add $1"
  else
    pb "Add $1 $2 \"\"" || die "config.plist: cannot add $1"
  fi
}
reset_owned_kext_entries() {
  for k in Lilu.kext AMFIAnchor.kext Navi48LocalAnchor.kext Navi48Bringup.kext; do
    while :; do
      i=$(kext_index "$k")
      [ "$i" -ge 0 ] || break
      pb "Delete :Kernel:Add:$i" || die "config.plist: cannot normalize $k"
    done
  done
}
ensure_kext() {   # $1 BundlePath $2 ExecutablePath $3 Min $4 Max $5 position: "after:<BundlePath>" or "end"
  i=$(kext_index "$1")
  if [ "$i" -ge 0 ]; then
    e=":Kernel:Add:$i"
    set_config_value "$e:Arch" string Any
    set_config_value "$e:BundlePath" string "$1"
    set_config_value "$e:Comment" string "RDNA4 driver"
    set_config_value "$e:Enabled" bool true
    set_config_value "$e:ExecutablePath" string "$2"
    set_config_value "$e:MaxKernel" string "$4"
    set_config_value "$e:MinKernel" string "$3"
    set_config_value "$e:PlistPath" string Contents/Info.plist
    log "config: $1 existing entry normalized and enabled"
    return
  fi
  case "$5" in
    after:*) a=$(kext_index "${5#after:}"); [ "$a" -ge 0 ] || die "config: ${5#after:} missing before $1"; pos=$((a + 1)) ;;
    first) pos=0 ;;   # Lilu: every Lilu plugin already in the list must load after it
    *) pos=$(kext_count) ;;
  esac
  add_kext_entry "$pos" "$1" "$2" "$3" "$4"; note config-kext "$1"; log "config: added $1 at $pos"
}

tool_index() {   # index of Misc -> Tools whose Path is $1, or -1 (RealPath does not count)
  n=$(pbq "Print :Misc:Tools" 2>/dev/null | grep -c "^ *Path = " || true); i=0
  while [ "$i" -lt "$n" ]; do [ "$(pbq "Print :Misc:Tools:$i:Path")" = "$1" ] && { echo "$i"; return; }; i=$((i + 1)); done
  echo -1
}
tool_entries() {
  pbq "Print :Misc:Tools" 2>/dev/null | awk -v p="$1" '
    /^ *Path = / { if ($0 ~ ("Path = " p "$")) matches++ }
    END { print matches + 0 }
  '
}
assert_unique_owned_entries() {
  for k in Lilu.kext AMFIAnchor.kext Navi48LocalAnchor.kext Navi48Bringup.kext; do
    n=$(kext_entries "$k")
    [ "$n" -le 1 ] || die "config.plist contains $n Kernel -> Add entries for $k; repair the duplicates before updating"
  done
  n=$(tool_entries RDNA4/RDNA4Remove.efi)
  [ "$n" -le 1 ] || die "config.plist contains $n recovery-tool entries; repair the duplicates before updating"
}
owned_config_healthy() {
  for k in Lilu.kext AMFIAnchor.kext Navi48LocalAnchor.kext Navi48Bringup.kext; do
    [ "$(kext_entries "$k")" -eq 1 ] || return 1
  done
  if [ -f "$P/EFI-Tools/OpenShell.efi" ]; then
    [ "$(tool_entries RDNA4/RDNA4Remove.efi)" -eq 1 ] || return 1
  fi
  return 0
}
prune_recovery_tool_duplicates() {
  p=RDNA4/RDNA4Remove.efi
  first=$(tool_index "$p")
  [ "$first" -ge 0 ] || return 0
  i=$((first + 1))
  n=$(pbq "Print :Misc:Tools" | grep -c "^ *Path = " || true)
  while [ "$i" -lt "$n" ]; do
    if [ "$(pbq "Print :Misc:Tools:$i:Path")" = "$p" ]; then
      pb "Delete :Misc:Tools:$i" || die "config.plist: cannot remove a duplicate recovery-tool entry"
      n=$((n - 1))
    else
      i=$((i + 1))
    fi
  done
}
upsert_recovery_tool() {
  p=RDNA4/RDNA4Remove.efi
  pbq "Print :Misc:Tools" >/dev/null || pb "Add :Misc:Tools array"
  prune_recovery_tool_duplicates
  i=$(tool_index "$p")
  if [ "$i" -ge 0 ]; then
    t=":Misc:Tools:$i"
    log "config: boot-picker entry '$RECOVERY_NAME' already present, fields updated"
  else
    n=$(pbq "Print :Misc:Tools" | grep -c "^ *Path = " || true); t=":Misc:Tools:$n"
    pb "Add $t dict" || die "config.plist: cannot add a Misc -> Tools entry"
    note config-tool "$p"
    log "config: boot-picker entry '$RECOVERY_NAME' added"
  fi
  set_tool_field "$t:Arguments" string ""
  set_tool_field "$t:Auxiliary" bool false
  set_tool_field "$t:Comment" string "RDNA4 driver: restore the OpenCore config of before the install"
  set_tool_field "$t:Enabled" bool true
  set_tool_field "$t:Flavour" string "OpenShell:UEFIShell:Shell"
  set_tool_field "$t:FullNvramAccess" bool false
  set_tool_field "$t:Name" string "$RECOVERY_NAME"
  set_tool_field "$t:Path" string "$p"
  set_tool_field "$t:RealPath" bool true
  set_tool_field "$t:TextMode" bool false
  [ "$(pbq "Print $t:Path")" = "$p" ] || die "config: recovery entry did not stick"
  log "config: boot-picker entry '$RECOVERY_NAME' is present"
}
set_tool_field() {   # path, type, value
  set_config_value "$1" "$2" "$3"
}
bootargs_merge() {   # replace / append tokens key=value; keep everything else the user has
  path=":NVRAM:Add:$GUID:boot-args"
  cur=$(pbq "Print $path" || true)
  [ -n "$(pbq "Print :NVRAM:Add:$GUID" || true)" ] || pb "Add :NVRAM:Add:$GUID dict" || die "config: no NVRAM -> Add"
  # this driver's own earlier switches (navi48*, rdna4-*) are replaced by the card's default set; every other boot-arg stays
  new=" $(printf '%s' "$cur" | tr ' ' '\n' | grep -v -E '^(navi48|rdna4-)' | tr '\n' ' ') "
  for t in "$@"; do
    k=${t%%=*}
    new=$(printf '%s' "$new" | sed -E "s/ $k(=[^ ]*)? / /g")
    new="$new$t "
  done
  new=$(printf '%s' "$new" | sed -E 's/^ +//; s/ +$//; s/  +/ /g')
  if [ -z "$cur" ] && ! pbq "Print $path" >/dev/null; then pb "Add $path string $new"; else pb "Set $path $new"; fi
  [ "$(pbq "Print $path")" = "$new" ] || die "config: boot-args did not stick"
  note config-bootargs-before "$cur"
  # OpenCore only overwrites an NVRAM variable that is listed in NVRAM -> Delete
  delete_path=":NVRAM:Delete:$GUID"
  if ! pbq "Print $delete_path" | grep -qx " *boot-args"; then
    pbq "Print $delete_path" >/dev/null || pb "Add $delete_path array"
    delete_index=0
    while pbq "Print $delete_path:$delete_index" >/dev/null 2>&1; do delete_index=$((delete_index + 1)); done
    pb "Add $delete_path:$delete_index string boot-args" || die "config: cannot add boot-args to NVRAM -> Delete"
    note config-delete boot-args
  fi
  pbq "Print $delete_path" | grep -qx " *boot-args" || die "config: boot-args is missing from NVRAM -> Delete"
  log "config: boot-args = $new"
}

# ---------- card ----------
card_kind() {
  if [ -n "${N48_CARD:-}" ]; then echo "$N48_CARD"; return; fi
  ids=$(ioreg -r -c IOPCIDevice -d 1 -l 2>/dev/null | awk '/"vendor-id" = <02100000>/ {v=1} v && /"device-id"/ {print; v=0}' | sed -E 's/.*<(..)(..)....>.*/\2\1/')
  for id in $ids; do case $id in 7550|7551) echo navi48; return ;; 7590) echo navi44; return ;; esac; done
  echo none
}

nvram_has() {
  key=$1
  if [ "${N48_FAKE:-0}" = 1 ]; then
    [ -n "${N48_FAKE_NVRAM:-}" ] && [ -f "$N48_FAKE_NVRAM" ] &&
      grep -q "^$key=" "$N48_FAKE_NVRAM"
  else
    nvram "$key" >/dev/null 2>&1
  fi
}

nvram_set_default() {   # $1 key, $2 value; updates fill missing keys, fresh installs set the release defaults
  key=$1; val=$2
  if nvram_has "$key"; then
    if receipt_records nvram "$key"; then
      note nvram "$key"
    else
      log "NVRAM: kept pre-existing $key; uninstall will leave it in place"
    fi
    return
  fi
  if [ "$TX_ACTIVE" = 1 ]; then
    printf '%s\n' "$key" >> "$TX_NVRAM"
  fi
  if [ "${N48_FAKE:-0}" = 1 ] && [ -n "${N48_FAKE_NVRAM:-}" ]; then
    mkdir -p "$(dirname "$N48_FAKE_NVRAM")"
    grep -v "^$key=" "$N48_FAKE_NVRAM" > "$N48_FAKE_NVRAM.tmp" 2>/dev/null || :
    printf '%s=%s\n' "$key" "$val" >> "$N48_FAKE_NVRAM.tmp"
    mv "$N48_FAKE_NVRAM.tmp" "$N48_FAKE_NVRAM"
    log "(fake) nvram $key=$val"
  else
    sys nvram "$key=$val"
  fi
  note nvram "$key"
}

# ---------- the desktop service's manifest (identities of what THIS install put on the disk; startup.py / watcher.py check it) ----------
le32() { xxd -s "$2" -l 4 -p "$1" | sed -E 's/(..)(..)(..)(..)/\4\3\2\1/'; }
macho_uuid() {   # LC_UUID of a thin 64-bit Mach-O, as 8-4-4-4-12 upper case (no developer tools needed)
  [ "$(xxd -l 4 -p "$1")" = cffaedfe ] || { echo ""; return; }
  n=$((0x$(le32 "$1" 16))); off=32; i=0
  while [ $i -lt "$n" ]; do
    cmd=$((0x$(le32 "$1" $off))); size=$((0x$(le32 "$1" $((off + 4)))))
    if [ $cmd -eq 27 ]; then
      xxd -s $((off + 8)) -l 16 -p "$1" | tr 'a-f' 'A-F' | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'; return
    fi
    off=$((off + size)); i=$((i + 1))
  done
  echo ""
}
sha_of() { openssl dgst -sha256 "$1" | awk '{print $NF}'; }
gen_desktop_manifest() {   # $1 = the EFI kext dir, $2 = optional output path
  D="$R/usr/local/navi48/desktop"; out=${2:-"$D/manifest.json"}
  build=$(sw_vers -buildVersion)
  drv() {   # bundle id, kext path (on disk here), executable
    v=$($PB -c "Print :CFBundleVersion" "$2/Contents/Info.plist" 2>/dev/null); u=$(macho_uuid "$2/Contents/MacOS/$3")
    [ -n "$v" ] && [ -n "$u" ] || die "cannot read the identity of $2"
    printf '  "%s": ["%s", "%s"]' "$1" "$v" "$u"
  }
  {
    printf '{\n "version": 2,\n "native_only": true,\n "os_build": "%s",\n' "$build"
    printf ' "aux_kext": "/Library/Extensions/Navi48Accel.kext",\n "aux_sha256": "%s",\n' "$(sha_of "$R/Library/Extensions/Navi48Accel.kext/Contents/MacOS/Navi48Accel")"
    printf ' "drivers": {\n'
    drv com.navi48.bringup "$1/Navi48Bringup.kext" Navi48Bringup; printf ',\n'
    drv com.hackintosh.RDNA4FB "$R/Library/Extensions/RDNA4FB.kext" RDNA4FB; printf ',\n'
    drv com.navi48.accelprobe "$R/Library/Extensions/Navi48Accel.kext" Navi48Accel; printf '\n },\n'
    printf ' "helpers": {'; sep=''
    for h in n48nub n48display n48prepare n48activate navi48test; do printf '%s\n  "%s": "%s"' "$sep" "$h" "$(sha_of "$D/$h")"; sep=','; done
    printf '\n },\n "package_files": {'; sep=''
    for f in startup.py watcher.py hdmi_stage.py native_health.py; do printf '%s\n  "%s": "%s"' "$sep" "$f" "$(sha_of "$D/$f")"; sep=','; done
    for f in com.navi48.desktop-startup.plist com.navi48.desktop-watch.plist; do printf ',\n  "%s": "%s"' "$f" "$(sha_of "$R/Library/LaunchDaemons/$f")"; done
    printf '\n },\n "installed_files": {'; sep=''
    for f in /Library/Extensions/Navi48Accel.kext/Contents/Info.plist /Library/Extensions/Navi48Accel.kext/Contents/MacOS/Navi48Accel \
             /Library/Extensions/RDNA4FB.kext/Contents/Info.plist /Library/Extensions/RDNA4FB.kext/Contents/MacOS/RDNA4FB \
             /Library/GPUBundles/Navi48Metal.bundle/Contents/Info.plist /Library/GPUBundles/Navi48Metal.bundle/Contents/_CodeSignature/CodeResources \
             /Library/GPUBundles/Navi48Metal.bundle/Contents/MacOS/Navi48Metal /Library/GPUBundles/Navi48Metal.bundle/Contents/Resources/libvulkan_radeon.dylib \
             /Library/GPUBundles/Navi48Metal.bundle/Contents/Resources/libn48xlate.dylib /usr/local/navi48/pc-translate.py /usr/local/navi48/pc-translate.sh \
             /usr/local/navi48/n48-translate-one /usr/local/navi48/libn48xlate.dylib /usr/local/navi48/spirv-val /usr/local/navi48/n48-translate.sb \
             /Library/LaunchDaemons/com.navi48.translate.plist /usr/local/navi48/desktop/native_counter_reader.py; do
      [ -f "$R$f" ] || continue
      printf '%s\n  "%s": "%s"' "$sep" "$f" "$(sha_of "$R$f")"; sep=','
    done
    printf '\n }\n}\n'
  } > "$out.tmp"
  plutil -lint -s "$out.tmp" >/dev/null 2>&1 || plutil -convert xml1 -o /dev/null "$out.tmp" >/dev/null 2>&1 || die "desktop manifest is not valid JSON"
  mv "$out.tmp" "$out"; chmod 644 "$out"; chown 0:0 "$out" 2>/dev/null || true
  log "desktop service manifest written (macOS $build)"
}
# apps service: its state says "installed" (the old per-machine installer wrote this; the release installer does)
mark_apps_installed() {
  st="$R/Library/Application Support/Navi48/apps-state"; out=${1:-"$st/installed.json"}; mkdir -p "$(dirname "$out")"
  printf '{"boot_id": "release-install", "time": "%s"}\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$out"
}

release_identity() {   # stable identity for every shipped file, not only the kernel/Metal version
  if [ -f "$REL/SHA256SUMS" ]; then
    sha_of "$REL/SHA256SUMS"
    return
  fi
  manifest="$work/release-content.sha256"
  : > "$manifest"
  (
    cd "$REL"
    find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r entry; do
      if [ -L "$entry" ]; then
        printf 'L\t%s\t%s\n' "$entry" "$(readlink "$entry")"
      else
        printf 'F\t%s\t%s\n' "$entry" "$(sha_of "$entry")"
      fi
    done
  ) > "$manifest"
  sha_of "$manifest"
}

release_version_summary() {   # keep the human-facing summary separate from the content identity
  b=$($PB -c 'Print :CFBundleVersion' "$P/EFI-Kexts/Navi48Bringup.kext/Contents/Info.plist" 2>/dev/null || echo unknown)
  m=$($PB -c 'Print :CFBundleVersion' "$P/GPUBundles/Navi48Metal.bundle/Contents/Info.plist" 2>/dev/null || echo unknown)
  v=$($PB -c 'Print :CFBundleVersion' "$P/GPUBundles/Navi48VADriver.bundle/Contents/Info.plist" 2>/dev/null || echo unknown)
  printf 'Navi48Bringup %s, Navi48Metal %s, Navi48VADriver %s' "$b" "$m" "$v"
}

# ---------- install ----------
normalize_tree() {
  chown -R 0:0 "$1" 2>/dev/null || true; chmod -R go-w "$1"
  # rc4f: an unpacker may have given every file owner-only permissions (700 / 600). Root-owned copies of those cannot be
  # read by the user: apps "may be damaged or incomplete", Metal bundles do not load. X = execute only where it already is.
  chmod -R a+rX "$1"
}
tx_record() {
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$TX_ACTIONS"
  sync
}
adopt_before_update() {   # preserve a pre-existing path before any staged install (fresh or update)
  target=$1; kind=$2
  if [ "$kind" = efi-file ]; then
    backup="$target.rdna4-old-$UPDATE_STAMP"
    receipt_kind=efi-moved-aside
  else
    backup="$target.rdna4-old"
    receipt_kind=moved-aside
  fi
  [ ! -e "$backup" ] && [ ! -L "$backup" ] || die "cannot adopt $target: permanent backup already exists at $backup"
  tx_record adopt "$backup" "$target"
  mv "$target" "$backup" || die "cannot set aside the existing $target"
  if [ "$receipt_kind" = efi-moved-aside ]; then
    note efi-moved-aside "$backup"
  else
    note moved-aside "$target"
  fi
  log "set aside the existing $target; uninstall will restore it"
}
scratch_add() {
  [ -z "${work:-}" ] || printf '%s\n' "$1" >> "$work/scratch-paths"
}
cleanup_scratch() {
  [ -f "${work:-}/scratch-paths" ] || return 0
  while IFS= read -r p; do
    [ -z "$p" ] || rm -rf "$p"
  done < "$work/scratch-paths"
}
tx_install_staged() {   # $1 staged file/tree in the destination's directory, $2 final path
  stage=$1; target=$2; prev="$target.rdna4-update-prev-$UPDATE_STAMP"
  [ ! -e "$prev" ] && [ ! -L "$prev" ] || die "update transaction path already exists: $prev"
  if [ -e "$target" ] || [ -L "$target" ]; then
    tx_record replace "$prev" "$target"
    mv "$target" "$prev" || die "cannot stage the existing $target for update"
  else
    tx_record create - "$target"
  fi
  mv "$stage" "$target" || die "cannot install $target"
}
efi_tx_backup_root() {
  [ -n "$EFI_TX_BACKUP_ROOT" ] && return 0
  suffix=${TX_ACTIONS##*/update-journal-}
  EFI_TX_BACKUP_ROOT="$STATE/update-efi-prev-$suffix"
}
tx_install_efi_tree() {   # stage on EFI only after its owned previous copy is safe on the system disk
  tx_source=$1; tx_target=$2; had_target=0
  if [ -e "$tx_target" ] || [ -L "$tx_target" ]; then
    had_target=1
    efi_tx_backup_root
    mkdir -p "$EFI_TX_BACKUP_ROOT" || die "cannot create the EFI rollback folder $EFI_TX_BACKUP_ROOT"
    tx_key=$(printf '%s' "$tx_target" | openssl dgst -sha256 | awk '{print $NF}')
    tx_backup="$EFI_TX_BACKUP_ROOT/${tx_key}:${tx_target##*/}"
    tx_backup_stage="$tx_backup.copying"
    rm -rf "$tx_backup_stage" "$tx_backup"
    cp -pR "$tx_target" "$tx_backup_stage" || die "cannot preserve the previous EFI copy of $tx_target"
    mv "$tx_backup_stage" "$tx_backup" || die "cannot finalize the EFI rollback copy of $tx_target"
    tx_record replace "$tx_backup" "$tx_target"
    rm -rf "$tx_target" || die "cannot remove the previous EFI copy of $tx_target"
    log "moved the previous EFI copy of $tx_target to the system-disk transaction backup"
  fi
  tx_stage="$tx_target.rdna4-stage-$UPDATE_STAMP"
  rm -rf "$tx_stage"; scratch_add "$tx_stage"
  cp -R "$tx_source" "$tx_stage" || die "cannot stage $tx_target on the EFI partition"
  normalize_tree "$tx_stage"
  [ "$had_target" = 1 ] || tx_record create - "$tx_target"
  mv "$tx_stage" "$tx_target" || die "cannot install $tx_target"
}
map_transaction_path() {
  entry_path=$1
  if [ -n "$TX_EFI" ] && [ -n "${EFI:-}" ]; then
    case "$entry_path" in
      "$TX_EFI"/*) printf '%s/%s\n' "$EFI" "${entry_path#"$TX_EFI"/}"; return ;;
    esac
  fi
  if [ -n "${RECORDED_EFI:-}" ] && [ -n "${EFI:-}" ]; then
    case "$entry_path" in
      "$RECORDED_EFI"/*) map_efi_path "$entry_path"; return ;;
    esac
  fi
  printf '%s\n' "$entry_path"
}
rollback_update() {
  [ "$TX_ACTIVE" = 1 ] || return 0
  efi_tx_backup_root
  log "install transaction failed: restoring the previous files"
  rollback_ok=1
  if [ -f "$TX_ACTIONS" ]; then
    awk -F'\t' '{a[NR]=$0} END {for (i=NR;i>=1;i--) print a[i]}' "$TX_ACTIONS" > "$TX_ACTIONS.reverse"
    while IFS='	' read -r kind prev target; do
      [ -n "$target" ] || continue
      actual_target=$(map_transaction_path "$target")
      case "$kind" in
        replace)
          actual_prev=$(map_transaction_path "$prev")
          if [ ! -e "$actual_prev" ] && [ ! -L "$actual_prev" ]; then
            if [ -e "$actual_target" ] || [ -L "$actual_target" ]; then
              log "rollback: $actual_target was not moved (or was already restored)"
            else
              log "ERROR: rollback source missing: $actual_prev (kept $actual_target)"
              rollback_ok=0
            fi
            continue
          fi
          if rm -rf "$actual_target" && mv "$actual_prev" "$actual_target"; then log "rolled back $actual_target"
          else log "ERROR: could not roll back $actual_target"; rollback_ok=0
          fi
          ;;
        create)
          if rm -rf "$actual_target"; then log "removed partially installed $actual_target"
          else log "ERROR: could not remove partially installed $actual_target"; rollback_ok=0
          fi
          ;;
        adopt)
          actual_prev=$(map_transaction_path "$prev")
          if [ -e "$actual_prev" ] || [ -L "$actual_prev" ]; then
            if rm -rf "$actual_target" && mv "$actual_prev" "$actual_target"; then log "restored adopted $actual_target"
            else log "ERROR: could not restore adopted $actual_target"; rollback_ok=0
            fi
          elif [ -e "$actual_target" ] || [ -L "$actual_target" ]; then
            log "rollback: adopted $actual_target was not moved (or was already restored)"
          else
            log "ERROR: adopted rollback source missing: $actual_prev"; rollback_ok=0
          fi
          ;;
      esac
    done < "$TX_ACTIONS.reverse"
  fi
  if [ -n "$TX_NVRAM" ] && [ -f "$TX_NVRAM" ]; then
    while IFS= read -r key; do
      [ -n "$key" ] || continue
      if [ "${N48_FAKE:-0}" = 1 ] && [ -n "${N48_FAKE_NVRAM:-}" ] && [ -f "$N48_FAKE_NVRAM" ]; then
        grep -v "^$key=" "$N48_FAKE_NVRAM" > "$N48_FAKE_NVRAM.tmp" || true
        mv "$N48_FAKE_NVRAM.tmp" "$N48_FAKE_NVRAM"
      elif ! nvram -d "$key" >/dev/null 2>&1; then
        log "ERROR: could not remove NVRAM key written by this update: $key"
        rollback_ok=0
      fi
    done < "$TX_NVRAM"
  fi
  if [ "$rollback_ok" = 1 ]; then
    TX_ACTIVE=0
    rm -f "$TX_ACTIONS" "$TX_ACTIONS.reverse" "$TX_NVRAM"
    [ -z "$EFI_TX_BACKUP_ROOT" ] || rm -rf "$EFI_TX_BACKUP_ROOT"
  else
    log "rollback is incomplete; transaction journal kept at $TX_ACTIONS"
    return 1
  fi
}
commit_update() {
  [ "$TX_ACTIVE" = 1 ] || return 0
  efi_tx_backup_root
  # Everything that matters has already switched successfully. From here on a
  # cleanup error must leave the new, complete install in place instead of
  # starting a rollback with already-deleted previous copies.
  printf 'committed\t-\t-\n' >> "$TX_ACTIONS"
  sync
  TX_ACTIVE=0
  if [ -f "$TX_ACTIONS" ]; then
    awk -F'\t' '$1=="replace" {print $2}' "$TX_ACTIONS" | while IFS= read -r prev; do
      [ -z "$prev" ] || prev=$(map_transaction_path "$prev")
      [ -z "$prev" ] || rm -rf "$prev" || log "warning: could not remove committed update backup $prev"
    done
  fi
  [ -z "$EFI_TX_BACKUP_ROOT" ] || rm -rf "$EFI_TX_BACKUP_ROOT"
  rm -f "$TX_ACTIONS" "$TX_ACTIONS.reverse" "$TX_NVRAM"
}
cleanup_committed_update() {
  journal=$1
  tx_nvram=$2
  efi_backup_root="$STATE/update-efi-prev-${journal##*/update-journal-}"
  awk -F'\t' '$1=="replace" {print $2}' "$journal" | while IFS= read -r prev; do
    [ -z "$prev" ] || prev=$(map_transaction_path "$prev")
    [ -z "$prev" ] || rm -rf "$prev" || log "warning: could not remove committed update backup $prev"
  done
  rm -rf "$efi_backup_root"
  rm -f "$journal" "$journal.reverse" "$tx_nvram"
  sync
}
ensure_parent_dir() {
  [ -d "$1" ] && return 0
  [ ! -e "$1" ] && [ ! -L "$1" ] || die "cannot install under non-directory $1"
  ensure_parent_dir "$(dirname "$1")"
  tx_record create - "$1"
  mkdir "$1" || die "cannot create $1"
}
recover_incomplete_updates() {
  for journal in "$STATE"/update-journal-*; do
    [ -e "$journal" ] || continue
    suffix=${journal##*/update-journal-}
    tx_nvram="$STATE/update-nvram-$suffix"
    TX_EFI=$(awk -F'\t' '$1=="mount" {print $2; exit}' "$journal")
    if awk -F'\t' '$1=="committed" {found=1} END {exit !found}' "$journal"; then
      log "completing cleanup of a committed install transaction"
      cleanup_committed_update "$journal" "$tx_nvram"
      continue
    fi
    log "restoring files left by an interrupted install transaction"
    TX_ACTIONS=$journal
    TX_NVRAM=$tx_nvram
    TX_ACTIVE=1
    rollback_update || die "an interrupted install transaction could not be restored; journal kept at $journal"
  done
}
acquire_lock() {
  lock_token=$(printf '%s' "$R" | openssl dgst -sha256 | awk '{print $NF}')
  LOCK_DIR="/tmp/rdna4-installer-$(id -u)-$lock_token.lock"
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -z "$lock_pid" ]; then
      sleep 1
      lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    fi
    if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
      die "another RDNA4 install, update, plan, or uninstall is running (pid $lock_pid)"
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" || die "cannot create the installer lock at $LOCK_DIR"
  fi
  LOCK_HELD=1
  printf '%s\n' "$$" > "$LOCK_DIR/pid" || die "cannot write the installer lock at $LOCK_DIR"
}
release_lock() {
  [ "$LOCK_HELD" = 1 ] || return 0
  rm -rf "$LOCK_DIR"
  LOCK_HELD=0
}
cleanup_install() {
  status=$?
  trap - EXIT HUP INT TERM
  if [ "$TX_ACTIVE" = 1 ]; then rollback_update || status=1; fi
  [ -z "$PROBE_PATH" ] || rm -f "$PROBE_PATH"
  cleanup_scratch
  release_lock
  [ -z "${work:-}" ] || rm -rf "$work"
  exit "$status"
}
prepare_work() {
  work=$(mktemp -d "${TMPDIR:-/tmp}/n48-install.XXXXXX")
  trap cleanup_install EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}
seed_update_receipt() {
  : > "$work/receipt"
  awk -F'\t' '
    $1=="efi" ||
    $1=="config-backup" || $1=="config-backup-sha256" ||
    $1=="moved-aside" || $1=="efi-moved-aside" || $1=="signing" ||
    $1=="efi-file" || $1=="file" || $1=="nvram" { print }
  ' "$RECEIPT_FILE" >> "$work/receipt"
  RECEIPT="$work/receipt"
}
finalize_receipt() {   # $1 = final receipt output
  out=$1
  awk -F'\t' '$1!="done" && !seen[$0]++ { print }' "$RECEIPT" > "$out"
  printf 'done\tok\n' >> "$out"
}
copy_tree() {   # $1 source, $2 destination (replaced), $3 receipt kind (default file)
  kind=${3:-file}
  ensure_parent_dir "$(dirname "$2")"
  if { [ -e "$2" ] || [ -L "$2" ]; } && ! receipt_records "$kind" "$2"; then
    adopt_before_update "$2" "$kind"
  fi
  if [ "$kind" = efi-file ]; then
    tx_install_efi_tree "$1" "$2"
  else
    stage="$2.rdna4-stage-$UPDATE_STAMP"; rm -rf "$stage"; scratch_add "$stage"; cp -R "$1" "$stage"
    normalize_tree "$stage"
    tx_install_staged "$stage" "$2"
  fi
  note "$kind" "$2"
}
merge_navi48_tree() {   # update in place while preserving allow/exclude/roots, guard flags and service state
  src=$1; dst=$2
  if [ "$INSTALL_MODE" = update ]; then
    stage="$dst.rdna4-stage-$UPDATE_STAMP"; rm -rf "$stage"; scratch_add "$stage"
    cp -R "$dst" "$stage"
    preserve="$work/navi48-preserve"; rm -rf "$preserve"; mkdir -p "$preserve"
    for rel in apps/allow.txt apps/exclude.txt apps/roots.txt apps/auto.off; do
      if [ -e "$dst/$rel" ] || [ -L "$dst/$rel" ]; then
        mkdir -p "$preserve/$(dirname "$rel")"
        cp -pR "$dst/$rel" "$preserve/$rel"
      fi
    done
    if [ -d "$dst/nb" ]; then
      mkdir -p "$preserve/nb"
      for f in "$dst/nb"/* "$dst/nb"/.[!.]* "$dst/nb"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        rel="nb/${f##*/}"
        case "$rel" in nb/nbguard.sh|nb/applist.py) continue ;; esac
        cp -pR "$f" "$preserve/$rel"
      done
    fi
    cp -R "$src/." "$stage/"
    if [ -d "$preserve" ]; then cp -R "$preserve/." "$stage/"; fi
    if [ -f "$src/apps/allow.txt" ] && [ -f "$stage/apps/allow.txt" ]; then
      grep -v '^#' "$src/apps/allow.txt" | while IFS= read -r name; do
        [ -n "$name" ] || continue
        if ! grep -Fxq "$name" "$stage/apps/allow.txt"; then
          [ ! -s "$stage/apps/allow.txt" ] || [ -z "$(tail -c 1 "$stage/apps/allow.txt")" ] || printf '\n' >> "$stage/apps/allow.txt"
          printf '%s\n' "$name" >> "$stage/apps/allow.txt"
        fi
      done
    fi
    normalize_tree "$stage"
    tx_install_staged "$stage" "$dst"
  else
    copy_tree "$src" "$dst"
  fi
  note file "$dst"
}
install_file() {   # $1 source $2 destination $3 receipt kind
  ensure_parent_dir "$(dirname "$2")"
  if { [ -e "$2" ] || [ -L "$2" ]; } && ! receipt_records "${3:-file}" "$2"; then
    adopt_before_update "$2" "${3:-file}"
  fi
  stage="$2.rdna4-stage-$UPDATE_STAMP"; rm -rf "$stage"; scratch_add "$stage"; cp -p "$1" "$stage"
  tx_install_staged "$stage" "$2"
  chmod 644 "$2" 2>/dev/null || true
  note "${3:-file}" "$2"
}
RECOVERY_NAME="RDNA4: Remove the driver (restore the pre-install config)"   # ASCII only: the OpenCore picker font
verify_payload() {   # $1 release dir: every file listed in SHA256SUMS must match; with the project's public key the list must be signed
  rel=$1
  if [ -f "$HERE/release-key.pub" ]; then
    [ -f "$rel/SHA256SUMS" ] && [ -f "$rel/SHA256SUMS.sig" ] || die "this release is not signed: refusing (official builds always are)"
    openssl dgst -sha256 -verify "$HERE/release-key.pub" -signature "$rel/SHA256SUMS.sig" "$rel/SHA256SUMS" >/dev/null 2>&1 || die "the release signature does not match the project key: refusing"
  elif [ -f "$rel/SHA256SUMS" ]; then log "development build: file list checked, no release signature"
  else log "development build: no file list"; return 0; fi
  ( cd "$rel" && while IFS= read -r line; do
      h=${line%%  *}; f=${line#*  }
      [ "$(openssl dgst -sha256 "$f" 2>/dev/null | awk '{print $NF}')" = "$h" ] || { echo "rdna4: ERROR: $f does not match the release file list" >&2; exit 1; }
    done < SHA256SUMS ) || die "the release files were changed after it was built: refusing"
  log "release files verified"
}
preconditions() {   # shared by plan and install; an interrupted prior transaction may be repaired here
  EFI=$1; REL=$2; P="$REL/payload"; CFG="$EFI/EFI/OC/config.plist"
  K="$EFI/EFI/OC/Kexts"
  [ -d "$P" ] || die "release payload missing"
  # A transaction can be interrupted exactly between moving config.plist away
  # and installing its staged replacement. Recover before requiring it to exist.
  recover_incomplete_updates
  if [ -f "$RECEIPT_FILE" ]; then
    RECEIPT="$RECEIPT_FILE"
    resolve_receipt_efi
  fi
  [ -f "$CFG" ] || die "no OpenCore config.plist in $EFI"
  plutil -lint "$CFG" >/dev/null 2>&1 || die "config.plist is not a valid property list: nothing changed"
  verify_payload "$REL"
  card=$(card_kind); [ "$card" != none ] || die "no supported card (RX 9070 / 9070 XT / 9060 XT) found"
  RELEASE_ID=$(release_identity)
  [ -n "$RELEASE_ID" ] || die "cannot identify the release payload"
  RELEASE_LABEL=$(release_version_summary)
  INSTALL_MODE=fresh; SKIP_UPDATE=0
  if [ -f "$RECEIPT_FILE" ]; then
    INSTALL_MODE=update
    RECEIPT="$RECEIPT_FILE"
    [ "$(receipt_value done)" = ok ] || die "the existing receipt is incomplete; uninstall it or repair it before updating"
    [ "$EFI" = "$1" ] || die "the selected EFI is not the EFI recorded by the existing installation ($EFI): nothing changed"
    BASELINE_BAK="$BAK"
    want_sha=$(receipt_value config-backup-sha256)
    if [ -n "$want_sha" ] && [ "$(sha_of "$BASELINE_BAK")" != "$want_sha" ]; then
      die "the original pre-install config backup checksum no longer matches: repair or uninstall before updating"
    fi
    plutil -lint -s "$BASELINE_BAK" >/dev/null 2>&1 || die "the original pre-install config backup is invalid: repair or uninstall before updating"
    [ -d "$R/usr/local/navi48" ] || die "the existing /usr/local/navi48 installation is incomplete: uninstall and reinstall"
    [ -d "$R/Library/GPUBundles/Navi48Metal.bundle" ] || die "the existing Navi48Metal.bundle is missing: uninstall and reinstall"
    [ -d "$R/Library/GPUBundles/Navi48VADriver.bundle" ] || die "the existing Navi48VADriver.bundle is missing: uninstall and reinstall"
    receipt_records file "$R/usr/local/navi48" || die "the existing receipt does not own /usr/local/navi48: uninstall it before updating"
    [ -d "$STATE/Signing" ] && [ -f "$STATE/Signing/root.cert.pem" ] || die "the existing signing chain is missing: uninstall and reinstall"
    [ -d "$K/Navi48Bringup.kext" ] || die "the existing Navi48Bringup.kext is missing from the EFI: uninstall and reinstall"
    [ -d "$K/Navi48LocalAnchor.kext" ] || die "the existing Navi48LocalAnchor.kext is missing from the EFI: uninstall and reinstall"
    [ "$(kext_index Navi48Bringup.kext)" -ge 0 ] || die "the existing config no longer lists Navi48Bringup.kext: repair or uninstall before updating"
    root_tag=$(openssl x509 -in "$STATE/Signing/root.cert.pem" -noout -subject 2>/dev/null | awk '{print $NF}' | tr -cd '0-9a-fA-F' | cut -c1-16)
    anchor_tag=$($PB -c "Print :CFBundleIdentifier" "$K/Navi48LocalAnchor.kext/Contents/Info.plist" 2>/dev/null | sed 's/^com\.navi48\.localanchor\.//')
    [ -n "$root_tag" ] && [ "$anchor_tag" = "$root_tag" ] ||
      die "the EFI signing anchor does not match the stored signing chain: uninstall and reinstall"
    have_release=$(receipt_value installed-release)
    if [ "$have_release" = "$RELEASE_ID" ] && [ "${N48_FORCE_UPDATE:-0}" != 1 ] && owned_config_healthy; then
      SKIP_UPDATE=1
      log "this release is already installed ($RELEASE_LABEL; identity $RELEASE_ID); no files will be changed (N48_FORCE_UPDATE=1 re-applies it)"
    elif [ "$have_release" = "$RELEASE_ID" ] && [ "${N48_FORCE_UPDATE:-0}" != 1 ]; then
      log "this release is already installed, but its owned OpenCore entries need normalization; re-applying it in place"
    else
      log "existing installation detected: update in place (the original uninstall baseline stays unchanged)"
    fi
  else
    # A driver installed by hand (the developer's machine, a manual test setup) is never touched: no receipt, so nothing could undo it.
    [ -e "$R/usr/local/navi48" ] && die "a driver installation not made by this installer exists (/usr/local/navi48): nothing changed"
    [ "$(kext_index Navi48Bringup.kext)" -ge 0 ] && die "config.plist already lists Navi48Bringup.kext (not installed by this installer): nothing changed"
    if [ -e "$STATE/Signing" ]; then
      [ -f "$STATE/Signing/root.cert.pem" ] || die "an incomplete signing chain exists from an earlier install; repair or remove $STATE/Signing first"
    fi
  fi
  # OpenCore Vault signs the EFI's files: adding any file would make OpenCore refuse to boot
  v=$(pbq "Print :Misc:Security:Vault" || echo Optional)
  [ "$v" = Optional ] || die "OpenCore Vault is '$v': adding files would stop OpenCore from booting. Set Vault to Optional first: nothing changed"
}
edit_config() {   # every config.plist change; CFG may be a copy (plan)
  reset_owned_kext_entries
  ensure_kext Lilu.kext Contents/MacOS/Lilu "" "" first
  ensure_kext AMFIAnchor.kext Contents/MacOS/AMFIAnchor 20.0.0 25.99.99 after:Lilu.kext
  ensure_kext Navi48LocalAnchor.kext "" 20.0.0 25.99.99 after:AMFIAnchor.kext
  ensure_kext Navi48Bringup.kext Contents/MacOS/Navi48Bringup "" "" end
  # shellcheck disable=SC2046
  bootargs_merge $(grep -v '^#' "$P/defaults/$card.bootargs" | tr '\n' ' ')
  if [ -f "$P/EFI-Tools/OpenShell.efi" ]; then   # the boot-picker way back (OpenCore's own shell + our startup.nsh, its own folder)
    upsert_recovery_tool
  fi
  assert_unique_owned_entries
}
do_plan() {
  prepare_work
  acquire_lock
  preconditions "$1" "$2"
  echo "Mode: $([ "$INSTALL_MODE" = update ] && echo in-place update || echo first install)"
  if [ "$SKIP_UPDATE" = 1 ]; then
    echo "Status: already up to date ($RELEASE_LABEL; release $RELEASE_ID); no files will be changed."
    return
  fi
  cp -p "$CFG" "$work/config.plist"; CFG="$work/config.plist"
  if [ "$INSTALL_MODE" = update ]; then seed_update_receipt; else : > "$work/receipt"; RECEIPT="$work/receipt"; fi
  edit_config > "$work/log" 2>&1 || { cat "$work/log"; die "plan failed"; }
  echo "Card: $card"
  if [ "$INSTALL_MODE" = update ]; then
    echo "OpenCore config.plist (staged and verified; the original uninstall backup stays unchanged):"
  else
    echo "OpenCore config.plist (backed up first):"
  fi
  sed -n 's/^rdna4: config: added \(.*\) at .*/  + kext \1/p; s/^rdna4: config: \(.*\) existing entry normalized and enabled/  = kext \1 (normalized and enabled)/p' "$work/log"
  if grep -q "boot-picker entry .* added" "$work/log"; then
    echo "  + boot-menu entry: $RECOVERY_NAME"
  elif grep -q "boot-picker entry .* already present" "$work/log"; then
    echo "  = boot-menu entry: $RECOVERY_NAME (normalized; duplicates removed)"
  fi
  echo "  boot-args before: $(awk -F'\t' '$1=="config-bootargs-before" {print $2}' "$RECEIPT")"
  echo "  boot-args after:  $(pbq "Print :NVRAM:Add:$GUID:boot-args")"
  grep -q "^config-delete" "$RECEIPT" && echo "  + NVRAM -> Delete: boot-args"
  echo "Files:"
  K="$EFI/EFI/OC/Kexts"
  echo "  EFI/OC/Kexts: Navi48Bringup.kext, Navi48LocalAnchor.kext (this Mac's own signing key)$([ -e "$K/Lilu.kext" ] || echo ", Lilu.kext")$([ -e "$K/AMFIAnchor.kext" ] || echo ", AMFIAnchor.kext")"
  for k in "$P"/Extensions/*.kext; do [ -e "$k" ] && echo "  /Library/Extensions/$(basename "$k")"; done
  echo "  /Library/GPUBundles: Navi48Metal.bundle, Navi48VADriver.bundle (signed on this Mac)"
  [ -d "$P/navi48" ] && echo "  /usr/local/navi48 (services)"
  echo "  /Applications/RDNA4: RDNA4 Settings, RDNA4 Report, RDNA4 Uninstall"
  keys=$(grep -v '^#' "$P/defaults/$card.nvram" 2>/dev/null | cut -d= -f1 | grep '^navi48-' | tr '\n' ' ')
  [ -n "$keys" ] && echo "NVRAM: $keys"
  echo "Not changed: SIP, AMFI (stays on), your other kexts, the other parts of config.plist."
}
install_efi_kexts() {
  copy_tree "$P/EFI-Kexts/Navi48Bringup.kext" "$K/Navi48Bringup.kext" efi-file
  for k in Lilu.kext AMFIAnchor.kext; do
    if [ ! -e "$K/$k" ]; then
      copy_tree "$P/EFI-Kexts/$k" "$K/$k" efi-file
      log "added $k (the EFI had none)"
      continue
    fi
    have=$($PB -c "Print :CFBundleVersion" "$K/$k/Contents/Info.plist" 2>/dev/null || echo 0)
    want=$($PB -c "Print :CFBundleVersion" "$P/EFI-Kexts/$k/Contents/Info.plist" 2>/dev/null || echo 0)
    if [ "$have" != "$want" ] && [ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | head -1)" = "$have" ]; then
      copy_tree "$P/EFI-Kexts/$k" "$K/$k" efi-file
      log "replaced $k $have with $want (the EFI's copy was too old)"
    fi
  done
}

install_fresh_anchor() {
  export N48_KEYS="$STATE/Signing" N48_RCODESIGN="$P/tools/rcodesign"
  if [ ! -d "$N48_KEYS" ]; then
    tx_record create - "$N48_KEYS"
    "$HERE/n48-sign.sh" init
    note signing "$N48_KEYS"
  fi
  if [ -e "$K/Navi48LocalAnchor.kext" ]; then
    want=$(openssl x509 -in "$N48_KEYS/root.cert.pem" -noout -subject | awk '{print $NF}' | tr -cd '0-9a-fA-F' | cut -c1-16)
    have=$($PB -c "Print :CFBundleIdentifier" "$K/Navi48LocalAnchor.kext/Contents/Info.plist" 2>/dev/null | sed 's/^com\.navi48\.localanchor\.//')
    if [ -n "$want" ] && [ "$have" != "$want" ]; then
      adopt_before_update "$K/Navi48LocalAnchor.kext" efi-file
      log "the EFI's earlier anchor ($have) was set aside; this Mac's anchor ($want) will be used"
    fi
  fi
  if [ ! -e "$K/Navi48LocalAnchor.kext" ]; then
    out="$work/Navi48LocalAnchor.kext"
    "$HERE/n48-sign.sh" anchor "$out"
    copy_tree "$out" "$K/Navi48LocalAnchor.kext" efi-file
  fi
}

install_efi_file_if_changed() {   # $1 source, $2 EFI destination
  if [ -f "$2" ] && cmp -s "$1" "$2"; then
    if receipt_records efi-file "$2"; then
      note efi-file "$2"
    else
      log "kept the existing $2; it is not owned by this installation"
    fi
    return
  fi
  copy_tree "$1" "$2" efi-file
}

install_recovery() {
  T="$EFI/EFI/OC/Tools/RDNA4"
  tools="$work/RDNA4Tools"; rm -rf "$tools"; mkdir -p "$tools"
  cp "$P/EFI-Tools/OpenShell.efi" "$tools/RDNA4Remove.efi"
  cp "$HERE/rdna4-startup.nsh" "$tools/startup.nsh"
  copy_tree "$tools" "$T" efi-file
  install_efi_file_if_changed "$BASELINE_BAK" "$EFI/EFI/OC/config.plist.rdna4-pre"
  marker="$work/rdna4-restore.txt"
  echo "RDNA4 recovery marker: the boot-picker entry restores config.plist.rdna4-pre on this volume" > "$marker"
  install_efi_file_if_changed "$marker" "$EFI/EFI/OC/rdna4-restore.txt"
}

ensure_marker_file() {   # $1 path, $2 short text
  f=$1
  if [ -e "$f" ] || [ -L "$f" ]; then
    if receipt_records file "$f"; then
      note file "$f"
    else
      log "kept the existing $f; it is not owned by this installation"
    fi
    return
  fi
  ensure_parent_dir "$(dirname "$f")"
  stage="$f.rdna4-stage-$STAMP"; rm -f "$stage"; scratch_add "$stage"
  printf '%s\n' "$2" > "$stage"; chmod 644 "$stage"
  tx_install_staged "$stage" "$f"
  chown 0:0 "$f" 2>/dev/null || true
  note file "$f"
}

ensure_directory() {   # $1 path
  d=$1
  if [ -d "$d" ]; then
    if receipt_records file "$d"; then note file "$d"; else log "kept the existing $d; it is not owned by this installation"; fi
    return
  fi
  if [ -e "$d" ] || [ -L "$d" ]; then
    if receipt_records file "$d"; then
      die "the driver-owned $d is not a directory: uninstall before updating"
    fi
    adopt_before_update "$d" file
  fi
  ensure_parent_dir "$(dirname "$d")"
  stage="$d.rdna4-stage-$STAMP"; rm -rf "$stage"; scratch_add "$stage"; mkdir -p "$stage"; chmod 755 "$stage"
  tx_install_staged "$stage" "$d"
  note file "$d"
}

install_python_tree() {
  src="$P/python"; dst="$R/usr/local/navi48/python"
  ensure_parent_dir "$(dirname "$dst")"
  stage="$dst.rdna4-stage-$STAMP"; rm -rf "$stage"; scratch_add "$stage"
  cp -R "$src" "$stage"
  normalize_tree "$stage"
  xattr -dr com.apple.quarantine "$stage" 2>/dev/null || true
  while IFS='	' read -r l t; do
    [ -n "$l" ] || continue
    rm -f "$stage/$l"; ln -s "$t" "$stage/$l"
  done <<'N48LINKS'
bin/2to3	2to3-3.12
bin/idle3	idle3.12
bin/pydoc3	pydoc3.12
bin/python	python3.12
bin/python3	python3.12
bin/python3-config	python3.12-config
lib/pkgconfig/python3-embed.pc	python-3.12-embed.pc
lib/pkgconfig/python3.pc	python-3.12.pc
share/man/man1/python.1	python3.12.1
share/man/man1/python3.1	python3.12.1
N48LINKS
  chmod +x "$stage/bin/python3.12" 2>/dev/null || true
  py="$stage/bin/python3"
  perr=$("$py" -I -c 'import sqlite3, ctypes, plistlib, hashlib, json' 2>&1) ||
    die "the bundled Python does not run on this Mac: $(printf '%s' "$perr" | tail -3 | tr '\n' ' ' | cut -c1-400)"
  version=$("$py" -I -c 'import sys; print(sys.version.split()[0])')
  tx_install_staged "$stage" "$dst"
  note file "$dst"
  xattr -dr com.apple.quarantine "$dst" 2>/dev/null || true
  log "services' Python installed ($version)"
}

install_config_transition() {
  source_cfg="$CFG"; stage="$CFG.rdna4-stage-$STAMP"
  rm -f "$stage"; scratch_add "$stage"; cp -p "$source_cfg" "$stage"
  CFG="$stage"
  edit_config
  assert_unique_owned_entries
  plutil -lint -s "$CFG" >/dev/null 2>&1 || die "the updated config.plist is not a valid property list"
  CFG="$source_cfg"
  tx_install_staged "$stage" "$CFG"
  plutil -lint -s "$CFG" >/dev/null 2>&1 || die "config.plist is invalid after installation"
}

do_install() {
  prepare_work
  acquire_lock
  preconditions "$1" "$2"
  if [ "$SKIP_UPDATE" = 1 ]; then
    echo "already up to date for $card ($RELEASE_LABEL; release $RELEASE_ID); no files were changed"
    return
  fi

  # SIP guards /Library/GPUBundles (rootless.conf: KernelExtensionManagement). This probe runs before any durable write.
  if [ "$INSTALL_MODE" = fresh ]; then mkdir -p "$R/Library/GPUBundles" 2>/dev/null || true; fi
  PROBE_PATH=$(mktemp "$R/Library/GPUBundles/.rdna4-probe.XXXXXX" 2>/dev/null) ||
    die "System Integrity Protection guards /Library/GPUBundles, so the driver cannot be installed yet. In EFI/OC/config.plist set NVRAM -> Add -> $GUID -> csr-active-config to 03000000, add csr-active-config under NVRAM -> Delete -> $GUID, restart and run RDNA4 Install again: nothing changed"
  rm -f "$PROBE_PATH"; PROBE_PATH=

  if [ "$INSTALL_MODE" = fresh ]; then mkdir -p "$STATE" "$R/Library/GPUBundles"; chmod 755 "$STATE"; fi
  [ -d "$STATE" ] || die "the installation state folder is missing: nothing changed"
  STAMP="$(date '+%Y%m%d-%H%M%S')-$$"; UPDATE_STAMP=$STAMP
  TX_ACTIONS="$STATE/update-journal-$STAMP"
  TX_NVRAM="$STATE/update-nvram-$STAMP"
  : > "$TX_ACTIONS"; : > "$TX_NVRAM"; TX_ACTIVE=1
  TX_EFI=$EFI
  tx_record mount "$EFI" -
  if [ "$INSTALL_MODE" = update ]; then
    prior_efi_device=$(receipt_value efi-device)
    prior_efi_uuid=$(receipt_value efi-uuid)
    seed_update_receipt
    efi_device=$(disk_info "$EFI" DeviceIdentifier || true)
    efi_uuid=$(disk_info "$EFI" VolumeUUID || true)
    [ -n "$efi_device" ] || efi_device=$prior_efi_device
    [ -n "$efi_uuid" ] || efi_uuid=$prior_efi_uuid
    [ -n "$efi_device" ] && note efi-device "$efi_device"
    [ -n "$efi_uuid" ] && note efi-uuid "$efi_uuid"
    note update-date "$(date '+%Y-%m-%d %H:%M:%S')"
    log "updating $RELEASE_LABEL (release identity $RELEASE_ID); the original uninstall baseline stays unchanged"
  else
    RECEIPT="$work/receipt"; : > "$RECEIPT"
    note date "$(date '+%Y-%m-%d %H:%M:%S')"; note efi "$EFI"
    efi_device=$(disk_info "$EFI" DeviceIdentifier || true)
    efi_uuid=$(disk_info "$EFI" VolumeUUID || true)
    [ -n "$efi_device" ] && note efi-device "$efi_device"
    [ -n "$efi_uuid" ] && note efi-uuid "$efi_uuid"
    BASELINE_BAK="$CFG.rdna4-backup-$STAMP"
    baseline_stage="$work/config-baseline"; cp -p "$CFG" "$baseline_stage"
    tx_install_staged "$baseline_stage" "$BASELINE_BAK"
    note config-backup "$BASELINE_BAK"
    note config-backup-sha256 "$(sha_of "$BASELINE_BAK")"
    log "config.plist backed up"
  fi
  note card "$card"

  install_efi_kexts

  export N48_KEYS="$STATE/Signing" N48_RCODESIGN="$P/tools/rcodesign"
  if [ "$INSTALL_MODE" = fresh ]; then
    install_fresh_anchor
  fi

  for b in Navi48Metal Navi48VADriver; do
    signed="$work/$b.bundle"; rm -rf "$signed"
    "$HERE/n48-sign.sh" sign "$P/GPUBundles/$b.bundle" "$signed"
    copy_tree "$signed" "$R/Library/GPUBundles/$b.bundle"
  done
  ensure_marker_file "$R/Library/GPUBundles/Navi48Metal.metal4-on" "Metal 4 trial is enabled"
  ensure_marker_file "$R/Library/GPUBundles/Navi48Metal.metal4-family" "Metal 4 GPU family trial is enabled"

  V2="$R/Library/GPUBundles/AMDRadeonVADriver2.bundle"
  if [ ! -e "$V2" ]; then
    stage="$V2.rdna4-stage-$STAMP"; rm -rf "$stage"; scratch_add "$stage"; mkdir -p "$stage/Contents/MacOS"
    ln -s /Library/GPUBundles/Navi48VADriver.bundle/Contents/MacOS/Navi48VADriver "$stage/Contents/MacOS/AMDRadeonVADriver2"
    chmod -R go-w "$stage"; chmod 755 "$stage" "$stage/Contents" "$stage/Contents/MacOS"
    tx_install_staged "$stage" "$V2"
    note file "$V2"
  elif receipt_records file "$V2"; then
    note file "$V2"
  else
    log "kept the existing $V2; it is not owned by this installation"
  fi

  if [ -f "$P/EFI-Tools/OpenShell.efi" ]; then
    install_recovery
  fi

  install_config_transition

  for k in "$P"/Extensions/*.kext; do
    [ -e "$k" ] || continue
    target="$R/Library/Extensions/$(basename "$k")"
    if [ ! -e "$target" ] || ! diff -qr "$k" "$target" >/dev/null 2>&1; then
      printf '%s\n' "$(basename "$k")" >> "$work/changed-extensions"
      EXTENSIONS_CHANGED=1
    fi
    copy_tree "$k" "$target"
  done
  if [ -d "$P/navi48" ]; then
    merge_navi48_tree "$P/navi48" "$R/usr/local/navi48"
  fi
  if [ -d "$P/python" ]; then
    install_python_tree
  fi

  for d in "$P"/LaunchDaemons/*.plist; do
    [ -e "$d" ] || continue
    install_file "$d" "$R/Library/LaunchDaemons/$(basename "$d")"
  done
  ensure_directory "$R/Library/Logs/RDNA4"

  if [ -s "$P/defaults/$card.always" ]; then
    ensure_parent_dir "$R/usr/local/navi48/nb"
    grep -v '^#' "$P/defaults/$card.always" | while IFS='=' read -r flag val; do
      case "$flag" in
        always|always-[a-z0-9]*)
          f="$R/usr/local/navi48/nb/$flag"
          ensure_marker_file "$f" "$val"
          ;;
        ?*) log "skipped unknown guard flag $flag" ;;
      esac
    done
  fi
  if [ -f "$P/defaults/$card.nvram" ]; then
    grep -v '^#' "$P/defaults/$card.nvram" | while IFS='=' read -r key val; do
      [ -n "$key" ] || continue
      case "$key" in navi48-*) nvram_set_default "$key" "$val" ;; *) log "skipped non-driver NVRAM key $key" ;; esac
    done
  fi

  if [ -d "$R/usr/local/navi48/desktop" ]; then
    manifest="$work/manifest.json"
    gen_desktop_manifest "$K" "$manifest"
    install_file "$manifest" "$R/usr/local/navi48/desktop/manifest.json"
  fi
  if [ -d "$R/usr/local/navi48/apps" ]; then
    state_json="$work/apps-installed.json"
    mark_apps_installed "$state_json"
    support="$R/Library/Application Support/Navi48"
    if receipt_records file "$support" || [ ! -e "$support" ]; then
      note file "$support"
    elif [ ! -e "$support/apps-state" ]; then
      note file "$support/apps-state"
    fi
    install_file "$state_json" "$R/Library/Application Support/Navi48/apps-state/installed.json"
  fi
  for a in "$REL"/apps/*.app; do
    [ -e "$a" ] && copy_tree "$a" "$R/Applications/RDNA4/$(basename "$a")"
  done
  for d in "$R/usr/local/navi48" "$R/Library/GPUBundles/Navi48Metal.bundle" \
           "$R/Library/GPUBundles/Navi48VADriver.bundle" "$R/Applications/RDNA4"; do
    [ -e "$d" ] && xattr -dr com.apple.quarantine "$d" 2>/dev/null || true
  done

  note installed-release "$RELEASE_ID"
  note last-updated "$(date '+%Y-%m-%d %H:%M:%S')"
  receipt_stage="$RECEIPT_FILE.rdna4-stage-$STAMP"; rm -f "$receipt_stage"; scratch_add "$receipt_stage"
  finalize_receipt "$receipt_stage"; chmod 644 "$receipt_stage"
  tx_install_staged "$receipt_stage" "$RECEIPT_FILE"
  RECEIPT="$RECEIPT_FILE"
  commit_update
  if [ "$INSTALL_MODE" = update ]; then
    log "update complete for $card ($RELEASE_LABEL; release $RELEASE_ID); restart once to load the new kernel driver"
  else
    log "installed for $card; restart to start the driver"
  fi

  if [ "$INSTALL_MODE" = fresh ]; then
    : > "$work/changed-extensions"
    for k in "$P"/Extensions/*.kext; do
      [ -e "$k" ] && printf '%s\n' "$(basename "$k")" >> "$work/changed-extensions"
    done
  fi
  if [ -s "$work/changed-extensions" ]; then
    while IFS= read -r extension_name; do
      load_log="$work/kmutil-$extension_name.log"
      if ! sys kmutil load -p "$R/Library/Extensions/$extension_name" > "$load_log" 2>&1; then
        EXTENSION_LOAD_FAILED=1
        detail=$(tail -n 3 "$load_log" | tr '\n' ' ')
        log "warning: macOS did not load updated $extension_name${detail:+: $detail}"
      fi
    done < "$work/changed-extensions"
  fi
  if [ "$INSTALL_MODE" = update ] && { [ "$EXTENSIONS_CHANGED" = 1 ] || [ "$EXTENSION_LOAD_FAILED" = 1 ]; }; then
    echo "RDNA4_EXTENSION_APPROVAL_REQUIRED macOS must approve the updated kernel extension"
  fi
}


# ---------- uninstall ----------
do_uninstall() {
  [ -f "$RECEIPT" ] || die "nothing to uninstall (no receipt)"
  prepare_work
  acquire_lock
  resolve_receipt_efi allow-missing-config
  recover_incomplete_updates
  if [ ! -f "$RECEIPT" ]; then
    log "recovered an interrupted first install; there is no completed receipt to uninstall"
    return
  fi
  [ -f "$CFG" ] || die "OpenCore config.plist is missing on $EFI: nothing was removed"

  want_sha=$(receipt_value config-backup-sha256)
  if [ -n "$want_sha" ] && [ "$(sha_of "$BAK")" != "$want_sha" ]; then
    die "the pre-install config backup checksum does not match: nothing was removed"
  fi
  plutil -lint -s "$BAK" >/dev/null 2>&1 || die "the pre-install config backup is not a valid property list: nothing was removed"

  awk -F'\t' '$1=="moved-aside" {print $2}' "$RECEIPT" > "$work/moved-aside"
  while IFS= read -r f; do
    [ -z "$f" ] || [ -e "$f.rdna4-old" ] || [ -L "$f.rdna4-old" ] || die "cannot restore $f: $f.rdna4-old is missing; nothing was removed"
  done < "$work/moved-aside"

  awk -F'\t' '$1=="efi-moved-aside" {print $2}' "$RECEIPT" > "$work/efi-moved-aside"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    mapped=$(map_efi_path "$f")
    [ -e "$mapped" ] || [ -L "$mapped" ] || die "cannot restore $(map_efi_path "${f%.rdna4-old-*}"): $mapped is missing; nothing was removed"
  done < "$work/efi-moved-aside"

  restore="$CFG.rdna4-restoring.$$"
  cp -p "$BAK" "$restore" || die "cannot stage the pre-install config: nothing was removed"
  plutil -lint -s "$restore" >/dev/null 2>&1 || { rm -f "$restore"; die "the staged config is invalid: nothing was removed"; }
  mv -f "$restore" "$CFG" || { rm -f "$restore"; die "cannot replace config.plist: nothing was removed"; }
  plutil -lint -s "$CFG" >/dev/null 2>&1 || die "config.plist is invalid after restore; files were kept"
  sync
  log "config.plist restored from $BAK"

  awk -F'\t' '$1=="efi-file" || $1=="file" {print $2}' "$RECEIPT" | while IFS= read -r f; do
    f=$(map_efi_path "$f")
    case "$f" in */EFI/OC/Kexts/*|*/EFI/OC/Tools/RDNA4|*/EFI/OC/config.plist.rdna4-pre|*/EFI/OC/rdna4-restore.txt|"$R"/Library/*|"$R"/usr/local/navi48*|"$R"/Applications/RDNA4/*) rm -rf "$f"; log "removed $f" ;; *) log "kept unexpected path $f" ;; esac
  done
  awk -F'\t' '$1=="moved-aside" {print $2}' "$RECEIPT" | while IFS= read -r f; do
    { [ -e "$f.rdna4-old" ] || [ -L "$f.rdna4-old" ]; } && mv "$f.rdna4-old" "$f" && log "restored $f"
  done
  awk -F'\t' '$1=="efi-moved-aside" {print $2}' "$RECEIPT" | while IFS= read -r f; do
    f=$(map_efi_path "$f"); mv "$f" "${f%.rdna4-old-*}" && log "restored ${f%.rdna4-old-*}"
  done
  awk -F'\t' '$1=="nvram" {print $2}' "$RECEIPT" | while IFS= read -r k; do sys nvram -d "$k" 2>/dev/null || true; done   # a key already gone (one-boot switch) must not stop the uninstall
  if [ -z "$(receipt_value installed-release)" ]; then
    # Older receipts did not register every key the Settings app may have written.
    for k in navi48-s3 navi48-s3one navi48-s3multi navi48-s3regdiff navi48-n44 navi48-fan-curve navi48-fan-zero navi48-nativeboot navi48-gfxmax navi48-gfxcg navi48-idlex navi48-gva navi48-vcnrt; do sys nvram -d "$k" 2>/dev/null || true; done
  fi
  rmdir "$R/Applications/RDNA4" 2>/dev/null || true
  if receipt_records signing "$STATE/Signing"; then
    if rm -rf "$STATE/Signing"; then
      log "removed this installer's local signing chain"
    else
      log "warning: the local signing chain could not be removed"
    fi
  fi
  mv "$RECEIPT" "$RECEIPT.uninstalled-$(date +%Y%m%d-%H%M%S)"
  log "uninstalled; restart to finish"
}

case "${1:-}" in
  find-efi) find_efi ;;
  plan) [ $# -eq 3 ] || die "usage: plan <efi-mount> <release-dir>"; do_plan "$2" "$3" ;;
  install) [ $# -eq 3 ] || die "usage: install <efi-mount> <release-dir>"; do_install "$2" "$3" ;;
  uninstall) do_uninstall ;;
  manifest) [ $# -eq 2 ] || die "usage: manifest <efi-mount>"
            [ -f "$2/EFI/OC/Kexts/Navi48Bringup.kext/Contents/Info.plist" ] || die "no Navi48Bringup.kext in $2/EFI/OC/Kexts"
            [ -d "$R/usr/local/navi48/desktop" ] || die "/usr/local/navi48/desktop is missing: copy the services first"
            gen_desktop_manifest "$2/EFI/OC/Kexts" ;;
  *) die "usage: find-efi | plan <efi-mount> <release-dir> | install <efi-mount> <release-dir> | uninstall | manifest <efi-mount>" ;;
esac
