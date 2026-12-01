#!/bin/sh
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
AUDIT=$(mktemp -d /tmp/n48-update-test.XXXXXX)
INST="$AUDIT/installer"
TESTROOT="$AUDIT/root"
EFI="$AUDIT/efi"
CFG="$EFI/EFI/OC/config.plist"
RECEIPT="$TESTROOT/Library/Application Support/RDNA4/receipt.txt"
FAKE_NVRAM="$AUDIT/fake-nvram.txt"
PB=/usr/libexec/PlistBuddy
TESTS=0
LOCK_TEST_PID=
LOCK_TEST_DIR=

cleanup() {
  status=$?
  if [ -n "$LOCK_TEST_PID" ]; then kill "$LOCK_TEST_PID" 2>/dev/null || true; wait "$LOCK_TEST_PID" 2>/dev/null || true; fi
  if [ -n "$LOCK_TEST_DIR" ]; then rm -rf "$LOCK_TEST_DIR"; fi
  if [ "$status" -eq 0 ] && [ "${KEEP_UPDATE_AUDIT:-0}" != 1 ]; then
    rm -rf "$AUDIT"
  else
    echo "update test artifacts: $AUDIT" >&2
  fi
  exit "$status"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_eq() {
  [ "$1" = "$2" ] || fail "expected '$2', got '$1': $3"
}

expect_file() {
  [ -f "$1" ] || fail "missing file: $1"
}

expect_dir() {
  [ -d "$1" ] || fail "missing directory: $1"
}

expect_absent() {
  [ ! -e "$1" ] || fail "unexpected path: $1"
}

sha() {
  openssl dgst -sha256 "$1" | awk '{print $NF}'
}

pb() {
  "$PB" -c "$1" "$2" >/dev/null
}

make_kext() {
  kext_out=$1
  kext_bid=$2
  kext_exe=$3
  kext_version=$4
  kext_marker=$5
  mkdir -p "$kext_out/Contents/MacOS"
  cat > "$kext_out/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$kext_bid</string>
<key>CFBundleVersion</key><string>$kext_version</string>
<key>CFBundleExecutable</key><string>$kext_exe</string>
</dict></plist>
EOF
  printf '%s\n' "$kext_marker" > "$kext_out/Contents/MacOS/$kext_exe"
  chmod +x "$kext_out/Contents/MacOS/$kext_exe"
}

make_bundle() {
  bundle_out=$1
  bundle_bid=$2
  bundle_exe=$3
  bundle_version=$4
  bundle_marker=$5
  mkdir -p "$bundle_out/Contents/MacOS"
  cat > "$bundle_out/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_bid</string>
<key>CFBundleVersion</key><string>$bundle_version</string>
<key>CFBundleExecutable</key><string>$bundle_exe</string>
</dict></plist>
EOF
  printf '%s\n' "$bundle_marker" > "$bundle_out/Contents/MacOS/$bundle_exe"
  chmod +x "$bundle_out/Contents/MacOS/$bundle_exe"
}

make_release() {
  release_dir=$1
  release_version=$2
  release_marker=$3
  payload="$release_dir/payload"
  mkdir -p "$payload/EFI-Kexts" "$payload/GPUBundles" "$payload/Extensions" \
    "$payload/EFI-Tools" "$payload/defaults" "$payload/LaunchDaemons" \
    "$payload/navi48/apps" "$payload/navi48/nb"

  make_kext "$payload/EFI-Kexts/Navi48Bringup.kext" com.navi48.bringup Navi48Bringup "$release_version" "bringup-$release_marker"
  if [ "$release_version" = 1 ]; then
    lilu_version=1.0.0
    amfi_version=0.0.1
  else
    lilu_version=1.7.$((release_version + 1))
    amfi_version=0.1.$release_version
  fi
  make_kext "$payload/EFI-Kexts/Lilu.kext" as.vit9696.Lilu Lilu "$lilu_version" "lilu-$release_marker"
  make_kext "$payload/EFI-Kexts/AMFIAnchor.kext" org.b00t0x.AMFIAnchor AMFIAnchor "$amfi_version" "anchor-$release_marker"
  make_bundle "$payload/GPUBundles/Navi48Metal.bundle" com.navi48.metal Navi48Metal "$release_version" "metal-$release_marker"
  make_bundle "$payload/GPUBundles/Navi48VADriver.bundle" com.navi48.va Navi48VADriver "$release_version" "va-$release_marker"
  make_kext "$payload/Extensions/Navi48Accel.kext" com.navi48.accelprobe Navi48Accel "$release_version" "accel-$release_marker"

  printf 'openshell-%s\n' "$release_marker" > "$payload/EFI-Tools/OpenShell.efi"
  printf 'navi48bringup=1\nnavi48-test=%s\n' "$release_version" > "$payload/defaults/navi44.bootargs"
  printf 'navi48-user-setting=release-%s\nnavi48-release-setting=%s\n' "$release_version" "$release_marker" > "$payload/defaults/navi44.nvram"
  if [ "$release_version" != 1 ]; then printf 'navi48-new-setting=%s\n' "$release_marker" >> "$payload/defaults/navi44.nvram"; fi
  printf 'always=\nalways-gfxmax=1500\n' > "$payload/defaults/navi44.always"
  if [ "$release_version" != 1 ]; then printf 'always-newtest=1\n' >> "$payload/defaults/navi44.always"; fi

  printf 'apps-%s\n' "$release_marker" > "$payload/navi48/apps/apps2.py"
  printf 'release-%s\n' "$release_version" > "$payload/navi48/apps/allow.txt"
printf 'java\n' >> "$payload/navi48/apps/allow.txt"
  printf 'release-%s\n' "$release_version" > "$payload/navi48/apps/exclude.txt"
  printf '/Applications\n' > "$payload/navi48/apps/roots.txt"
  printf 'nbguard-%s\n' "$release_marker" > "$payload/navi48/nb/nbguard.sh"
  printf 'applist-%s\n' "$release_marker" > "$payload/navi48/nb/applist.py"

  cat > "$payload/LaunchDaemons/com.navi48.update-test.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.navi48.update-test.$release_version</string></dict></plist>
EOF
  if [ "$release_version" != 1 ]; then
    cat > "$payload/LaunchDaemons/com.navi48.new-test.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.navi48.new-test.$release_version</string></dict></plist>
EOF
  fi
}

make_signing_stub() {
  cat > "$INST/n48-sign.sh" <<'STUB'
#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
KEYS=${N48_KEYS:?}
case "${1:-}" in
  init)
    [ ! -e "$KEYS" ] || exit 2
    mkdir -p "$KEYS"
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
      -subj '/CN=Nav48 Local Root CA A1234' \
      -keyout "$KEYS/root.key.pem" -out "$KEYS/root.cert.pem" >/dev/null 2>&1
    printf 'test intermediate\n' > "$KEYS/intermediate.cert.pem"
    printf 'test leaf\n' > "$KEYS/leaf.cert.pem"
    printf 'test key\n' > "$KEYS/leaf.key.pem"
    ;;
  anchor)
    out=$2
    mkdir -p "$out/Contents"
    cat > "$out/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.navi48.localanchor.A1234</string>
<key>CFBundleVersion</key><string>1.0.0</string>
</dict></plist>
EOF
    ;;
  sign)
    [ ! -e "$3" ] || exit 2
    cp -R "$2" "$3"
    ;;
  *) exit 2 ;;
esac
STUB
  chmod +x "$INST/n48-sign.sh"
}

make_config() {
  config_file=${1:-$CFG}
  mkdir -p "$(dirname "$config_file")"
  plutil -create xml1 "$config_file"
  pb "Add :Kernel dict" "$config_file"
  pb "Add :Kernel:Add array" "$config_file"
  pb "Add :NVRAM dict" "$config_file"
  pb "Add :NVRAM:Add dict" "$config_file"
  pb "Add :NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82 dict" "$config_file"
  pb "Add :NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args string keepsyms=1" "$config_file"
  pb "Add :NVRAM:Delete dict" "$config_file"
  pb "Add :NVRAM:Delete:7C436110-AB2A-4BBB-A880-FE41995C9F82 array" "$config_file"
  pb "Add :NVRAM:Delete:7C436110-AB2A-4BBB-A880-FE41995C9F82:0 string debug=0x100" "$config_file"
  pb "Add :Misc dict" "$config_file"
  pb "Add :Misc:Security dict" "$config_file"
  pb "Add :Misc:Security:Vault string Optional" "$config_file"
  pb "Add :Misc:Tools array" "$config_file"
  pb "Add :Misc:Tools:0 dict" "$config_file"
  pb "Add :Misc:Tools:0:Path string Tools/UserTool.efi" "$config_file"
  pb "Add :Misc:Tools:0:Name string User Tool" "$config_file"
  pb "Add :Misc:Tools:0:Enabled bool true" "$config_file"
  plutil -lint "$config_file" >/dev/null
}

run_install_at() {
  test_root=$1
  mount_point=$2
  rel=$3
  log=$4
  N48_ROOT="$test_root" N48_FAKE=1 N48_CARD=navi44 N48_FAKE_NVRAM="$FAKE_NVRAM" N48_EFI="$mount_point" \
    /bin/sh "$INST/n48-install-root.sh" install "$mount_point" "$rel" > "$log" 2>&1
}

run_plan_at() {
  test_root=$1
  mount_point=$2
  rel=$3
  log=$4
  N48_ROOT="$test_root" N48_FAKE=1 N48_CARD=navi44 N48_FAKE_NVRAM="$FAKE_NVRAM" N48_EFI="$mount_point" \
    /bin/sh "$INST/n48-install-root.sh" plan "$mount_point" "$rel" > "$log" 2>&1
}

run_install() {
  run_install_at "$TESTROOT" "${3:-$EFI}" "$1" "$2"
}

run_plan() {
  run_plan_at "$TESTROOT" "${3:-$EFI}" "$1" "$2"
}

run_uninstall() {
  N48_ROOT="$TESTROOT" N48_FAKE=1 N48_CARD=navi44 N48_FAKE_NVRAM="$FAKE_NVRAM" N48_EFI="$EFI" \
    /bin/sh "$INST/n48-install-root.sh" uninstall > "$AUDIT/uninstall.log" 2>&1
}

count_kext() {
  "$PB" -c "Print :Kernel:Add" "$CFG" | awk -v p="$1" '
    /BundlePath = / { s=$0; sub(/^.*BundlePath = /, "", s); if (s==p) n++ }
    END { print n+0 }
  '
}

count_tool() {
  "$PB" -c "Print :Misc:Tools" "$CFG" | awk -v p="$1" '
    /^ *Path = / { s=$0; sub(/^.*Path = /, "", s); if (s==p) n++ }
    END { print n+0 }
  '
}

test_kext_index() {
  n=$("$PB" -c "Print :Kernel:Add" "$CFG" | grep -c "BundlePath = " || true)
  i=0
  while [ "$i" -lt "$n" ]; do
    if [ "$("$PB" -c "Print :Kernel:Add:$i:BundlePath" "$CFG")" = "$1" ]; then echo "$i"; return; fi
    i=$((i + 1))
  done
  echo -1
}

assert_config_unique() {
  for k in Lilu.kext AMFIAnchor.kext Navi48LocalAnchor.kext Navi48Bringup.kext; do
    expect_eq "$(count_kext "$k")" 1 "$k must have exactly one Kernel -> Add entry"
  done
  expect_eq "$(count_tool RDNA4/RDNA4Remove.efi)" 1 "the recovery tool must have exactly one entry"
  expect_eq "$(count_tool Tools/UserTool.efi)" 1 "an unrelated user tool changed"
  lilu_i=$(test_kext_index Lilu.kext)
  amfi_i=$(test_kext_index AMFIAnchor.kext)
  anchor_i=$(test_kext_index Navi48LocalAnchor.kext)
  bringup_i=$(test_kext_index Navi48Bringup.kext)
  expect_eq "$lilu_i" 0 "Lilu must be the first Kernel -> Add entry"
  [ "$amfi_i" -gt "$lilu_i" ] && [ "$anchor_i" -gt "$amfi_i" ] && [ "$bringup_i" -gt "$anchor_i" ] ||
    fail "owned Kernel -> Add entries are not in Lilu -> AMFIAnchor -> anchor -> bringup order"
  expect_eq "$(plutil -type "Kernel.Add.$lilu_i.Enabled" "$CFG")" bool "Lilu Enabled must be a Boolean"
}

mkdir -p "$INST" "$TESTROOT" "$EFI/EFI/OC/Kexts"
mkdir -p "$TESTROOT/Library/GPUBundles/AMDRadeonVADriver2.bundle/Contents/MacOS"
printf 'user-compat-bundle\n' > "$TESTROOT/Library/GPUBundles/AMDRadeonVADriver2.bundle/Contents/MacOS/compat"
printf 'user-metal4-marker\n' > "$TESTROOT/Library/GPUBundles/Navi48Metal.metal4-on"
cp "$ROOT/installer/n48-install-root.sh" "$INST/n48-install-root.sh"
cp "$ROOT/installer/rdna4-startup.nsh" "$INST/rdna4-startup.nsh"
if [ "${N48_TEST_DEBUG:-0}" = 1 ]; then
  sed -i '' 's/^set -eu$/set -eux/' "$INST/n48-install-root.sh"
fi
make_signing_stub
mkdir -p "$EFI/EFI/OC/Kexts/Navi48Bringup.kext"
printf 'original-driver\n' > "$EFI/EFI/OC/Kexts/Navi48Bringup.kext/original"
make_kext "$EFI/EFI/OC/Kexts/Lilu.kext" as.vit9696.Lilu Lilu 1.0.0 old-lilu
make_kext "$EFI/EFI/OC/Kexts/AMFIAnchor.kext" org.b00t0x.AMFIAnchor AMFIAnchor 0.0.1 old-amfi
make_config
original_config="$AUDIT/original-config.plist"
cp -p "$CFG" "$original_config"
original_hash=$(sha "$CFG")
cp -p "$original_config" "$EFI/EFI/OC/config.plist.rdna4-pre"
printf 'preexisting recovery marker\n' > "$EFI/EFI/OC/rdna4-restore.txt"
mkdir -p "$EFI/EFI/OC/Tools/RDNA4"
printf 'openshell-A\n' > "$EFI/EFI/OC/Tools/RDNA4/RDNA4Remove.efi"
printf 'preexisting startup\n' > "$EFI/EFI/OC/Tools/RDNA4/startup.nsh"

make_release "$AUDIT/release-a" 1 A
make_release "$AUDIT/release-b" 2 B
make_release "$AUDIT/release-c" 3 C

# A first install uses the same transaction as an update. Fail it after most
# of the files have switched and verify that every durable change is undone.
fresh_fail_root="$AUDIT/fresh-fail-root"
fresh_fail_efi="$AUDIT/fresh-fail-efi"
fresh_fail_cfg="$fresh_fail_efi/EFI/OC/config.plist"
fresh_fail_nvram="$AUDIT/fresh-fail-nvram.txt"
mkdir -p "$fresh_fail_root" "$fresh_fail_efi/EFI/OC/Kexts" "$fresh_fail_root/Applications/RDNA4"
make_config "$fresh_fail_cfg"
make_kext "$fresh_fail_efi/EFI/OC/Kexts/Lilu.kext" as.vit9696.Lilu Lilu 1.0.0 fail-old-lilu
make_kext "$fresh_fail_efi/EFI/OC/Kexts/AMFIAnchor.kext" org.b00t0x.AMFIAnchor AMFIAnchor 0.0.1 fail-old-amfi
printf 'navi48-gfxmax=user-hardcoded\n' > "$fresh_fail_nvram"
mkdir -p "$AUDIT/release-fresh-fail/apps/Test.app/Contents"
cp -R "$AUDIT/release-a/." "$AUDIT/release-fresh-fail/"
printf '<plist><dict/></plist>\n' > "$AUDIT/release-fresh-fail/apps/Test.app/Contents/Info.plist"
fresh_fail_config_before=$(sha "$fresh_fail_cfg")
fresh_fail_nvram_before=$(sha "$fresh_fail_nvram")
chmod 555 "$fresh_fail_root/Applications/RDNA4"
if run_install_at "$fresh_fail_root" "$fresh_fail_efi" "$AUDIT/release-fresh-fail" "$AUDIT/install-fresh-fail.log"; then
  chmod 755 "$fresh_fail_root/Applications/RDNA4"
  fail "a first install with an unwritable app destination unexpectedly succeeded"
fi
chmod 755 "$fresh_fail_root/Applications/RDNA4"
grep -q "failed: restoring the previous files" "$AUDIT/install-fresh-fail.log" ||
  fail "failed first install did not report rollback"
expect_eq "$(sha "$fresh_fail_cfg")" "$fresh_fail_config_before" "failed first install changed config.plist"
expect_eq "$(cat "$fresh_fail_efi/EFI/OC/Kexts/Lilu.kext/Contents/MacOS/Lilu")" fail-old-lilu "failed first install did not restore Lilu"
expect_eq "$(cat "$fresh_fail_efi/EFI/OC/Kexts/AMFIAnchor.kext/Contents/MacOS/AMFIAnchor")" fail-old-amfi "failed first install did not restore AMFIAnchor"
expect_absent "$fresh_fail_efi/EFI/OC/Kexts/Navi48Bringup.kext"
expect_absent "$fresh_fail_root/Library/Application Support/RDNA4/receipt.txt"
expect_absent "$fresh_fail_root/usr/local/navi48"
expect_absent "$fresh_fail_root/Library/GPUBundles/Navi48Metal.bundle"
expect_eq "$(sha "$fresh_fail_nvram")" "$fresh_fail_nvram_before" "failed first install changed NVRAM"
[ -z "$(find "$fresh_fail_efi" "$fresh_fail_root" \( -name 'update-journal-*' -o -name '*.rdna4-update-prev-*' \) -print -quit)" ] ||
  fail "failed first install left transaction state behind"
TESTS=$((TESTS + 1))

# A crash may happen before the first receipt exists. Recover that journal
# against the currently mounted, remapped EFI and continue with a fresh plan.
fresh_recover_root="$AUDIT/fresh-recover-root"
fresh_recover_efi="$AUDIT/fresh-recover-efi"
fresh_recover_cfg="$fresh_recover_efi/EFI/OC/config.plist"
fresh_recover_state="$fresh_recover_root/Library/Application Support/RDNA4"
mkdir -p "$fresh_recover_state" "$fresh_recover_efi/EFI/OC/Kexts"
make_config "$fresh_recover_cfg"
cp -p "$fresh_recover_cfg" "$fresh_recover_cfg.rdna4-update-prev-stale"
rm "$fresh_recover_cfg"
printf 'partial first-install file\n' > "$fresh_recover_efi/EFI/OC/fresh-created.txt"
{
  printf 'mount\t%s\t-\n' "$fresh_recover_efi"
  printf 'replace\t%s\t%s\n' \
    "$fresh_recover_cfg.rdna4-update-prev-stale" \
    "$fresh_recover_cfg"
  printf 'create\t-\t%s\n' "$fresh_recover_efi/EFI/OC/fresh-created.txt"
} > "$fresh_recover_state/update-journal-fresh-stale"
mv "$fresh_recover_efi" "$AUDIT/fresh-recover-remounted"
fresh_recover_efi="$AUDIT/fresh-recover-remounted"
fresh_recover_cfg="$fresh_recover_efi/EFI/OC/config.plist"
run_plan_at "$fresh_recover_root" "$fresh_recover_efi" "$AUDIT/release-a" "$AUDIT/plan-fresh-recovery.log"
grep -q "restoring files left by an interrupted install transaction" "$AUDIT/plan-fresh-recovery.log" ||
  fail "a receiptless interrupted first install was not recovered before planning"
grep -q "Mode: first install" "$AUDIT/plan-fresh-recovery.log" ||
  fail "receiptless recovery did not continue as a first-install plan"
expect_file "$fresh_recover_cfg"
expect_absent "$fresh_recover_cfg.rdna4-update-prev-stale"
expect_absent "$fresh_recover_efi/EFI/OC/fresh-created.txt"
expect_absent "$fresh_recover_state/update-journal-fresh-stale"
TESTS=$((TESTS + 1))

mkdir -p "$TESTROOT/Library/LaunchDaemons"
printf 'preexisting daemon\n' > "$TESTROOT/Library/LaunchDaemons/com.navi48.update-test.plist"
printf 'navi48-gfxmax=user-hardcoded\nnavi48-s3=user-sleep\n' > "$FAKE_NVRAM"

run_install "$AUDIT/release-a" "$AUDIT/install-a.log"
expect_file "$RECEIPT"
[ -z "$(find "$TESTROOT/Library/Application Support/RDNA4" -name 'update-journal-*' -print -quit)" ] ||
  fail "successful first install left a transaction journal"
baseline=$(awk -F'\t' '$1=="config-backup" {print $2}' "$RECEIPT")
baseline_sha=$(awk -F'\t' '$1=="config-backup-sha256" {print $2}' "$RECEIPT")
expect_eq "$(sha "$baseline")" "$original_hash" "first install did not preserve the original config"
baseline_copy="$AUDIT/original-config-baseline.plist"
cp -p "$baseline" "$baseline_copy"
pre_sha=$(sha "$EFI/EFI/OC/config.plist.rdna4-pre")
root_sha=$(sha "$TESTROOT/Library/Application Support/RDNA4/Signing/root.cert.pem")
efi_backup_count=$(awk -F'\t' '$1=="efi-moved-aside" && $2 ~ /Navi48Bringup\.kext\.rdna4-old-/ {n++} END {print n+0}' "$RECEIPT")
assert_config_unique

# Older builds could duplicate the entries they own. An update must migrate
# those configs in place instead of requiring a manual edit or an uninstall.
tool_count=$("$PB" -c "Print :Misc:Tools" "$CFG" | grep -c "^ *Path = " || true)
pb "Add :Misc:Tools:$tool_count dict" "$CFG"
pb "Add :Misc:Tools:$tool_count:Path string RDNA4/RDNA4Remove.efi" "$CFG"
pb "Add :Misc:Tools:$((tool_count + 1)) dict" "$CFG"
pb "Add :Misc:Tools:$((tool_count + 1)):Path string RDNA4/RDNA4Remove.efi" "$CFG"
kext_count=$("$PB" -c "Print :Kernel:Add" "$CFG" | grep -c "BundlePath = " || true)
pb "Add :Kernel:Add:$kext_count dict" "$CFG"
pb "Add :Kernel:Add:$kext_count:BundlePath string Lilu.kext" "$CFG"
pb "Add :Kernel:Add:$kext_count:Enabled string false" "$CFG"

run_install "$AUDIT/release-a" "$AUDIT/install-a-repair.log" "$EFI"
grep -q "re-applying it in place" "$AUDIT/install-a-repair.log" ||
  fail "same-release recovery did not normalize duplicated owned entries"
assert_config_unique
TESTS=$((TESTS + 1))

mv "$EFI" "$AUDIT/efi-remounted"
EFI="$AUDIT/efi-remounted"
CFG="$EFI/EFI/OC/config.plist"
pre_plan_config=$(sha "$CFG")
pre_plan_receipt=$(sha "$RECEIPT")
run_plan "$AUDIT/release-b" "$AUDIT/plan-b.log" "$EFI"
grep -q "Mode: in-place update" "$AUDIT/plan-b.log" || fail "update plan did not identify the in-place mode"
expect_eq "$(sha "$CFG")" "$pre_plan_config" "plan changed config.plist"
expect_eq "$(sha "$RECEIPT")" "$pre_plan_receipt" "plan changed receipt"
expect_eq "$(awk -F'\t' '$1=="efi-moved-aside" && $2 ~ /Navi48Bringup\.kext\.rdna4-old-/ {n++} END {print n+0}' "$RECEIPT")" "$efi_backup_count" "planning while remounted changed the EFI ownership baseline"
TESTS=$((TESTS + 1))

printf 'Resolve' > "$TESTROOT/usr/local/navi48/apps/allow.txt"
printf 'Nightly\n' > "$TESTROOT/usr/local/navi48/apps/exclude.txt"
printf '/Applications\n/Volumes/Games\n' > "$TESTROOT/usr/local/navi48/apps/roots.txt"
printf 'user disabled auto discovery\n' > "$TESTROOT/usr/local/navi48/apps/auto.off"
printf '4242\n' > "$TESTROOT/usr/local/navi48/nb/always-gfxmax"
printf '777\n' > "$TESTROOT/usr/local/navi48/nb/always-newtest"
awk -F= '$1!="navi48-user-setting"' "$FAKE_NVRAM" > "$FAKE_NVRAM.tmp"
printf 'navi48-user-setting=user-choice\n' >> "$FAKE_NVRAM.tmp"
printf 'navi48-new-setting=user-choice\n' >> "$FAKE_NVRAM.tmp"
mv "$FAKE_NVRAM.tmp" "$FAKE_NVRAM"
ln -s missing-user-target "$TESTROOT/Library/LaunchDaemons/com.navi48.new-test.plist"

run_install "$AUDIT/release-b" "$AUDIT/install-b.log" "$EFI"
assert_config_unique
grep -q "RDNA4_EXTENSION_APPROVAL_REQUIRED" "$AUDIT/install-b.log" ||
  fail "a changed kernel extension did not request macOS approval"
grep -qx Resolve "$TESTROOT/usr/local/navi48/apps/allow.txt" || fail "allow-list user entry was not preserved"
grep -qx java "$TESTROOT/usr/local/navi48/apps/allow.txt" || fail "new mandatory java allow entry was not merged"
expect_eq "$(cat "$TESTROOT/usr/local/navi48/apps/exclude.txt")" 'Nightly' "exclude list was not preserved"
expect_eq "$(cat "$TESTROOT/usr/local/navi48/apps/roots.txt")" '/Applications
/Volumes/Games' "scan roots were not preserved"
expect_file "$TESTROOT/usr/local/navi48/apps/auto.off"
expect_eq "$(cat "$TESTROOT/usr/local/navi48/nb/always-gfxmax")" 4242 "guard flag was overwritten"
expect_eq "$(cat "$TESTROOT/usr/local/navi48/nb/always-newtest")" 777 "pre-existing guard flag was overwritten"
expect_eq "$(awk -F= '$1=="navi48-user-setting" {print $2}' "$FAKE_NVRAM")" user-choice "NVRAM user value was overwritten"
expect_eq "$(awk -F= '$1=="navi48-new-setting" {print $2}' "$FAKE_NVRAM")" user-choice "a pre-existing NVRAM value was changed"
expect_eq "$(cat "$TESTROOT/Library/GPUBundles/Navi48Metal.bundle/Contents/MacOS/Navi48Metal")" 'metal-B' "Metal bundle was not updated"
expect_eq "$(sha "$baseline_copy")" "$original_hash" "update changed the original config baseline"
expect_eq "$(sha "$EFI/EFI/OC/config.plist.rdna4-pre")" "$pre_sha" "update changed the immutable recovery config"
expect_eq "$(sha "$TESTROOT/Library/Application Support/RDNA4/Signing/root.cert.pem")" "$root_sha" "signing chain changed"
expect_eq "$(awk -F'\t' '$1=="config-backup" {print $2}' "$RECEIPT")" "$baseline" "receipt lost the original config path"
expect_eq "$(awk -F'\t' '$1=="config-backup-sha256" {print $2}' "$RECEIPT")" "$baseline_sha" "receipt lost the original config hash"
expect_eq "$(awk -F'\t' '$1=="efi-moved-aside" && $2 ~ /Navi48Bringup\.kext\.rdna4-old-/ {n++} END {print n+0}' "$RECEIPT")" "$efi_backup_count" "an update after remount added the installed driver to the permanent uninstall baseline"
bootargs=$("$PB" -c "Print :NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args" "$CFG")
case " $bootargs " in *" keepsyms=1 "*) : ;; *) fail "user boot-arg was not preserved: $bootargs" ;; esac
case " $bootargs " in *" navi48-test=2 "*) : ;; *) fail "new driver boot-arg is missing: $bootargs" ;; esac
case " $bootargs " in *" navi48-test=1 "*) fail "old driver boot-arg survived: $bootargs" ;; *) : ;; esac
TESTS=$((TESTS + 1))

config_before_noop=$(sha "$CFG")
receipt_before_noop=$(sha "$RECEIPT")
run_install "$AUDIT/release-b" "$AUDIT/install-b-noop.log" "$EFI"
grep -q "already up to date" "$AUDIT/install-b-noop.log" || fail "same release was not reported as up to date"
expect_eq "$(sha "$CFG")" "$config_before_noop" "same-release install changed config.plist"
expect_eq "$(sha "$RECEIPT")" "$receipt_before_noop" "same-release install changed receipt"
TESTS=$((TESTS + 1))

printf 'service-only-change\n' > "$AUDIT/release-b/payload/navi48/apps/apps2.py"
run_install "$AUDIT/release-b" "$AUDIT/install-b-service.log" "$EFI"
grep -q "update complete" "$AUDIT/install-b-service.log" || fail "a release with changed content was treated as up to date"
if grep -q "RDNA4_EXTENSION_APPROVAL_REQUIRED" "$AUDIT/install-b-service.log"; then
  fail "a service-only update incorrectly requested kernel-extension approval"
fi
expect_eq "$(cat "$TESTROOT/usr/local/navi48/apps/apps2.py")" service-only-change "a service-only release change was not installed"
expect_eq "$("$PB" -c "Print :NVRAM:Delete:7C436110-AB2A-4BBB-A880-FE41995C9F82:0" "$CFG")" debug=0x100 "an existing NVRAM -> Delete entry was overwritten"
expect_eq "$("$PB" -c "Print :NVRAM:Delete:7C436110-AB2A-4BBB-A880-FE41995C9F82:1" "$CFG")" boot-args "boot-args was not appended to NVRAM -> Delete"
TESTS=$((TESTS + 1))

lilu_i=$(test_kext_index Lilu.kext)
"$PB" -c "Delete :Kernel:Add:$lilu_i" "$CFG" >/dev/null
count=$("$PB" -c "Print :Kernel:Add" "$CFG" | grep -c "BundlePath = " || true)
"$PB" -c "Add :Kernel:Add:$count dict" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:Arch string Any" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:BundlePath string Lilu.kext" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:Comment string user-broken-order" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:Enabled string false" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:ExecutablePath string Contents/MacOS/Lilu" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:MaxKernel string \"\"" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:MinKernel string \"\"" "$CFG" >/dev/null
"$PB" -c "Add :Kernel:Add:$count:PlistPath string Contents/Info.plist" "$CFG" >/dev/null

run_install "$AUDIT/release-c" "$AUDIT/install-c.log" "$EFI"
assert_config_unique
expect_eq "$(cat "$TESTROOT/Library/GPUBundles/Navi48Metal.bundle/Contents/MacOS/Navi48Metal")" 'metal-C' "second update did not install C"
grep -qx Resolve "$TESTROOT/usr/local/navi48/apps/allow.txt" || fail "allow-list user entry was lost during the second update"
grep -qx java "$TESTROOT/usr/local/navi48/apps/allow.txt" || fail "java allow entry was lost during the second update"
expect_eq "$(cat "$TESTROOT/usr/local/navi48/nb/always-gfxmax")" 4242 "guard flag changed during the second update"
expect_eq "$(sha "$baseline_copy")" "$original_hash" "second update changed the original config baseline"
TESTS=$((TESTS + 1))

state_dir="$TESTROOT/Library/Application Support/RDNA4"
interrupted_target="$EFI/EFI/OC/interrupted-test.txt"
interrupted_backup="$interrupted_target.rdna4-update-prev-stale-test"
interrupted_journal="$state_dir/update-journal-stale-test"
printf 'original interrupted file\n' > "$interrupted_target"
cp -p "$interrupted_target" "$interrupted_backup"
printf 'partial interrupted update\n' > "$interrupted_target"
printf 'mount\t%s\t-\nreplace\t%s\t%s\n' "$EFI" "$interrupted_backup" "$interrupted_target" > "$interrupted_journal"
mv "$EFI" "$AUDIT/efi-after-interruption"
EFI="$AUDIT/efi-after-interruption"
CFG="$EFI/EFI/OC/config.plist"
interrupted_target_after="$EFI/EFI/OC/interrupted-test.txt"
interrupted_backup_after="$interrupted_target_after.rdna4-update-prev-stale-test"
run_plan "$AUDIT/release-c" "$AUDIT/plan-after-interruption.log" "$EFI"
grep -q "restoring files left by an interrupted install transaction" "$AUDIT/plan-after-interruption.log" ||
  fail "an interrupted transaction was not recovered before planning"
expect_eq "$(cat "$interrupted_target_after")" 'original interrupted file' "interrupted update recovery did not restore the remounted EFI file"
expect_absent "$interrupted_backup_after"
expect_absent "$interrupted_journal"
TESTS=$((TESTS + 1))

pre_fail_config=$(sha "$CFG")
pre_fail_bringup=$(sha "$EFI/EFI/OC/Kexts/Navi48Bringup.kext/Contents/MacOS/Navi48Bringup")
pre_fail_metal=$(sha "$TESTROOT/Library/GPUBundles/Navi48Metal.bundle/Contents/MacOS/Navi48Metal")
pre_fail_receipt=$(sha "$RECEIPT")
pre_fail_allow=$(sha "$TESTROOT/usr/local/navi48/apps/allow.txt")
pre_fail_nvram=$(sha "$FAKE_NVRAM")
make_release "$AUDIT/release-fail" 4 FAIL
printf 'navi48-failup-rollback=4\n' >> "$AUDIT/release-fail/payload/defaults/navi44.nvram"
mkdir -p "$AUDIT/release-fail/apps/Test.app/Contents"
printf '<plist><dict/></plist>\n' > "$AUDIT/release-fail/apps/Test.app/Contents/Info.plist"
mkdir -p "$TESTROOT/Applications/RDNA4"
chmod 555 "$TESTROOT/Applications/RDNA4"
if run_install "$AUDIT/release-fail" "$AUDIT/install-fail.log" "$EFI"; then
  chmod 755 "$TESTROOT/Applications/RDNA4"
  fail "an update with an unwritable app destination unexpectedly succeeded"
fi
chmod 755 "$TESTROOT/Applications/RDNA4"
grep -q "install transaction failed: restoring the previous files" "$AUDIT/install-fail.log" || fail "rollback was not logged"
expect_eq "$(sha "$CFG")" "$pre_fail_config" "failed update changed config.plist"
expect_eq "$(sha "$EFI/EFI/OC/Kexts/Navi48Bringup.kext/Contents/MacOS/Navi48Bringup")" "$pre_fail_bringup" "failed update changed the EFI driver"
expect_eq "$(sha "$TESTROOT/Library/GPUBundles/Navi48Metal.bundle/Contents/MacOS/Navi48Metal")" "$pre_fail_metal" "failed update changed the Metal bundle"
expect_eq "$(sha "$RECEIPT")" "$pre_fail_receipt" "failed update changed receipt"
expect_eq "$(sha "$TESTROOT/usr/local/navi48/apps/allow.txt")" "$pre_fail_allow" "failed update changed the allow-list"
expect_eq "$(sha "$FAKE_NVRAM")" "$pre_fail_nvram" "failed update left a new NVRAM key behind"
[ -z "$(find "$AUDIT" -name '*.rdna4-update-prev-*' -print -quit)" ] || fail "failed update left a previous-version copy"
[ -z "$(find "$TESTROOT/Library/Application Support/RDNA4" -name 'update-journal-*' -print -quit)" ] || fail "successful rollback left a transaction journal"
TESTS=$((TESTS + 1))

lock_token=$(printf '%s' "$TESTROOT" | openssl dgst -sha256 | awk '{print $NF}')
LOCK_TEST_DIR="/tmp/rdna4-installer-$(id -u)-$lock_token.lock"
mkdir "$LOCK_TEST_DIR"
/bin/sh -c 'while :; do sleep 1; done' "$INST/n48-install-root.sh" &
LOCK_TEST_PID=$!
printf '%s\n' "$LOCK_TEST_PID" > "$LOCK_TEST_DIR/pid"
if run_plan "$AUDIT/release-c" "$AUDIT/plan-locked.log" "$EFI"; then
  fail "an update plan ran while another installer held the lock"
fi
grep -q "another RDNA4 install, update, plan, or uninstall is running" "$AUDIT/plan-locked.log" ||
  fail "the concurrent installer was not rejected by the shared lock"
kill "$LOCK_TEST_PID" 2>/dev/null || true
wait "$LOCK_TEST_PID" 2>/dev/null || true
LOCK_TEST_PID=
rm -rf "$LOCK_TEST_DIR"
LOCK_TEST_DIR=
TESTS=$((TESTS + 1))

uninstall_recovery_target="$EFI/EFI/OC/uninstall-recovery.txt"
uninstall_recovery_backup="$uninstall_recovery_target.rdna4-update-prev-before-uninstall"
uninstall_recovery_journal="$state_dir/update-journal-before-uninstall"
printf 'original before uninstall\n' > "$uninstall_recovery_target"
cp -p "$uninstall_recovery_target" "$uninstall_recovery_backup"
printf 'partial before uninstall\n' > "$uninstall_recovery_target"
uninstall_config_backup="$CFG.rdna4-update-prev-before-uninstall"
cp -p "$CFG" "$uninstall_config_backup"
rm "$CFG"
{
  printf 'mount\t%s\t-\n' "$EFI"
  printf 'replace\t%s\t%s\n' "$uninstall_config_backup" "$CFG"
  printf 'replace\t%s\t%s\n' "$uninstall_recovery_backup" "$uninstall_recovery_target"
} > "$uninstall_recovery_journal"

run_uninstall
grep -q "restoring files left by an interrupted install transaction" "$AUDIT/uninstall.log" ||
  fail "uninstall did not recover an interrupted transaction before removing the driver"
expect_eq "$(cat "$uninstall_recovery_target")" 'original before uninstall' "uninstall did not restore an interrupted file first"
expect_absent "$uninstall_config_backup"
expect_absent "$uninstall_recovery_journal"
expect_eq "$(sha "$CFG")" "$original_hash" "uninstall did not restore the pre-install config"
expect_eq "$(cat "$EFI/EFI/OC/Kexts/Navi48Bringup.kext/original")" original-driver "uninstall did not restore the original EFI driver"
expect_eq "$(cat "$EFI/EFI/OC/Kexts/Lilu.kext/Contents/MacOS/Lilu")" old-lilu "uninstall did not restore the original Lilu"
expect_eq "$(cat "$EFI/EFI/OC/Kexts/AMFIAnchor.kext/Contents/MacOS/AMFIAnchor")" old-amfi "uninstall did not restore the original AMFIAnchor"
expect_absent "$EFI/EFI/OC/Kexts/Navi48LocalAnchor.kext"
expect_absent "$TESTROOT/usr/local/navi48"
expect_absent "$TESTROOT/Library/Application Support/RDNA4/Signing"
expect_eq "$(cat "$EFI/EFI/OC/Tools/RDNA4/RDNA4Remove.efi")" openshell-A "uninstall did not restore the pre-existing recovery tool"
expect_eq "$(cat "$EFI/EFI/OC/Tools/RDNA4/startup.nsh")" 'preexisting startup' "uninstall did not restore the pre-existing recovery folder"
expect_eq "$(cat "$EFI/EFI/OC/config.plist.rdna4-pre")" "$(cat "$original_config")" "uninstall removed or changed a pre-existing recovery config"
expect_eq "$(cat "$EFI/EFI/OC/rdna4-restore.txt")" 'preexisting recovery marker' "uninstall removed or changed a pre-existing recovery marker"
expect_eq "$(cat "$TESTROOT/Library/GPUBundles/AMDRadeonVADriver2.bundle/Contents/MacOS/compat")" user-compat-bundle "uninstall removed a pre-existing compatibility bundle"
expect_eq "$(cat "$TESTROOT/Library/GPUBundles/Navi48Metal.metal4-on")" user-metal4-marker "uninstall removed a pre-existing marker"
expect_eq "$(cat "$TESTROOT/Library/LaunchDaemons/com.navi48.update-test.plist")" 'preexisting daemon' "uninstall did not restore a pre-existing LaunchDaemon"
[ -L "$TESTROOT/Library/LaunchDaemons/com.navi48.new-test.plist" ] || fail "uninstall did not restore a pre-existing dangling LaunchDaemon symlink"
expect_eq "$(readlink "$TESTROOT/Library/LaunchDaemons/com.navi48.new-test.plist")" missing-user-target "uninstall restored the wrong LaunchDaemon symlink target"
expect_eq "$(awk -F= '$1=="navi48-new-setting" {print $2}' "$FAKE_NVRAM")" user-choice "uninstall removed a pre-existing NVRAM value"
expect_eq "$(awk -F= '$1=="navi48-gfxmax" {print $2}' "$FAKE_NVRAM")" user-hardcoded "uninstall removed a pre-existing hard-coded NVRAM setting"
expect_eq "$(awk -F= '$1=="navi48-s3" {print $2}' "$FAKE_NVRAM")" user-sleep "uninstall removed a pre-existing sleep NVRAM setting"
TESTS=$((TESTS + 1))

echo "update tests: $TESTS passed"
