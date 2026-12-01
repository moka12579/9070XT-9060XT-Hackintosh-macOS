# Installing the RDNA4 driver (RX 9070 / RX 9070 XT, RX 9060 XT in progress)

> DRAFT for the first public release. Values marked *(draft)* are still under review.

## Before you start

| You need | |
|---|---|
| A PC that boots macOS with **OpenCore** 1.0.x | OpenCore `Misc -> Security -> Vault` must be `Optional` |
| **macOS 26 Tahoe** | built and tested on 26.7.2; other 26.x builds untested |
| An **AMD Radeon RX 9070 / 9070 XT** (Navi 48, PCI `1002:7550`) | RX 9060 XT (`1002:7590`): the driver only identifies it for now |
| ~2 GB free disk space | |
| A **copy of your working EFI folder on a USB stick** | always, before any driver change |

Not needed: turning SIP off, `amfi=0x80`, Terminal. AMFI stays **on**.

Do not run two RDNA4 drivers at once (e.g. RX4Darwin's `AMDRadeonRDNA4.kext`, WhateverGreen GPU patches): disable them first.

## Easy way (recommended)

1. Download `RDNA4-Driver-<version>.zip` from Releases and check its SHA-256 against the value on the release page.
2. Open **RDNA4 Install**. The first time, right-click it and choose **Open** (the app is not signed with an Apple Developer ID).
3. Read the list of changes it shows, click **Install**, and type your password into macOS's own dialog.
4. In **System Settings -> Privacy & Security**, click **Allow** once for the driver's framebuffer extension (macOS insists on this one step).
5. Restart.

The installer:
- checks your Mac first and stops with a plain sentence if something is missing;
- finds the EFI partition with OpenCore by itself, and **backs up `config.plist`** next to it (`config.plist.rdna4-backup-<date>`);
- adds the kexts in the right OpenCore order and the driver's boot-args, keeping all your other settings;
- creates **this Mac's own signing key** (it never leaves the Mac) and signs the driver's Metal and video bundles with it, so AMFI can stay on;
- adds an OpenCore boot-menu entry **"RDNA4: Remove the driver (restore the pre-install config)"** that puts your OpenCore settings back if the Mac does not start;
- puts three small apps into **Applications -> RDNA4**:
  - **RDNA4 Settings**: fan settings (Automatic / Quiet / Cool / fans always on);
  - **RDNA4 Report**: a report file for bug reports (no serial numbers, user names or other logs);
  - **RDNA4 Uninstall**: uninstall, puts everything back as it was.

It refuses to run (and changes nothing) on a Mac where the driver was installed by hand, or where OpenCore Vault is on.

### Updating an installed release

Run the newer **RDNA4 Install** app directly. It detects the existing receipt and changes the button to **Update**:

- the files are staged and replaced in place, with rollback if any later verification fails;
- the transaction is journaled, so the next install, update, plan, or uninstall repairs an interrupted install first;
- update and uninstall share a lock, and EFI paths are mapped safely if macOS mounts the EFI at a different path;
- the original pre-install `config.plist`, EFI kexts, and OpenCore recovery entry remain the uninstall baseline;
- `Kernel -> Add` and the **RDNA4: Remove the driver** boot-menu item are updated in place, so they do not duplicate;
- pre-existing files and NVRAM values that the first install did not create stay user-owned and are not removed;
- application allow/exclude/scan settings, boot-guard flags, and existing driver NVRAM values are kept;
- restart once after the update. If an updated `/Library/Extensions` kext needs macOS approval, the installer opens
  Privacy & Security so you can click **Allow** before restarting.

The release identity covers the shipped content recorded by the signed checksum list, including service-only changes.
Running exactly the same release again reports **already up to date** and changes no files. Do not uninstall first when
moving to a newer release.

## If the Mac does not start

1. In the OpenCore boot menu choose **RDNA4: Remove the driver (restore the pre-install config)**. It restores your previous OpenCore settings and restarts.
   Once macOS is up, run **RDNA4 Uninstall** to remove the rest.
2. Or boot from the EFI copy on your USB stick.
3. Kill switches in `boot-args`: `navi48bringup=0` (driver off), `-liluoff` (all Lilu plugins off, including AMFIAnchor).

## Manual install (for experts)

Everything the installer does, by hand, with nothing hidden. A Mac set up this way is yours to maintain: **RDNA4 Uninstall** cannot
undo it (there is no receipt), and **RDNA4 Install** refuses to run over it. Use either the installer or these steps, not both.

### 0. Before you start

- A working OpenCore EFI (e.g. built with the [Dortania guide](https://dortania.github.io/OpenCore-Install-Guide/)) and macOS 26
  from Apple. **Back up your EFI folder to a USB stick.**
- `Misc -> Security -> Vault` = `Optional` (Vault refuses any new file in the EFI).
- `/Library/GPUBundles` is guarded by SIP. In `config.plist` set `NVRAM -> Add -> 7C436110-AB2A-4BBB-A880-FE41995C9F82 ->
  csr-active-config` to `03000000` (data), list `csr-active-config` under `NVRAM -> Delete -> 7C436110-...`, restart.
  AMFI stays **on**; no `amfi=` boot-arg is needed.
- No other RDNA4 driver at the same time (e.g. RX4Darwin's `AMDRadeonRDNA4.kext`, WhateverGreen GPU patches for this card).
- Get the files: open the release DMG, right-click **RDNA4 Install** -> Show Package Contents, and copy
  `Contents/Resources/Installer` to a folder of your own. Every command below runs in that folder:

```
cp -R "/Volumes/RDNA4 <version>/RDNA4 Install.app/Contents/Resources/Installer" ~/rdna4-manual
xattr -dr com.apple.quarantine ~/rdna4-manual
cd ~/rdna4-manual
P=payload
CARD=navi48        # RX 9070 / 9070 XT; RX 9060 XT: navi44
```

- Mount the EFI partition (`diskutil list`, then `sudo diskutil mount diskXsY`); below it is `/Volumes/EFI`.

### 1. This Mac's own signing key (AMFI stays on)

The GPU bundles must be signed under a root that AMFIAnchor trusts. You make that root yourself, on this Mac; it never leaves it.

```
sudo ./n48-sign.sh init
sudo ./n48-sign.sh anchor /Volumes/EFI/EFI/OC/Kexts/Navi48LocalAnchor.kext
mkdir -p /tmp/rdna4-signed
sudo ./n48-sign.sh sign $P/GPUBundles/Navi48Metal.bundle    /tmp/rdna4-signed/Navi48Metal.bundle
sudo ./n48-sign.sh sign $P/GPUBundles/Navi48VADriver.bundle /tmp/rdna4-signed/Navi48VADriver.bundle
```

The key folder (`/Library/Application Support/RDNA4/Signing`, root only) holds this Mac's private key: keep it private. Anything
signed under it gets platform trust **on this Mac** only. Deleting the folder and the anchor kext withdraws it. This follows
AMFIAnchor's own "sign your own modules" guide (AMFIAnchor by b00t0x, BSD-3-Clause).

### 2. EFI: kexts and `Kernel -> Add`

```
cp -R $P/EFI-Kexts/Navi48Bringup.kext /Volumes/EFI/EFI/OC/Kexts/
cp -R $P/EFI-Kexts/Lilu.kext $P/EFI-Kexts/AMFIAnchor.kext /Volumes/EFI/EFI/OC/Kexts/   # only if yours are missing or older
```

Lilu must be 1.7.2 or newer (older versions turn themselves off on macOS 26; AMFIAnchor needs 1.7.2). Then add to
`Kernel -> Add`, in this order:

| Order | BundlePath | ExecutablePath | MinKernel | MaxKernel |
|---|---|---|---|---|
| 1 (first) | `Lilu.kext` | `Contents/MacOS/Lilu` | | |
| 2 | `AMFIAnchor.kext` | `Contents/MacOS/AMFIAnchor` | `20.0.0` | `25.99.99` |
| 3 | `Navi48LocalAnchor.kext` (step 1) | *(empty: it has no code)* | `20.0.0` | `25.99.99` |
| ... | your other kexts | | | |
| last | `Navi48Bringup.kext` | `Contents/MacOS/Navi48Bringup` | | |

`PlistPath` = `Contents/Info.plist`, `Arch` = `Any`, `Enabled` = `true` for each.

### 3. EFI: boot-args

Print the driver's boot-args:

```
grep -v '^#' $P/defaults/$CARD.bootargs | tr '\n' ' '; echo
```

Add them to `NVRAM -> Add -> 7C436110-AB2A-4BBB-A880-FE41995C9F82 -> boot-args`, after your own (remove older `navi48*` /
`rdna4-*` entries first), and make sure `boot-args` is listed in `NVRAM -> Delete -> 7C436110-AB2A-4BBB-A880-FE41995C9F82`
(OpenCore only overwrites a variable listed there). Check the file with `plutil -lint /Volumes/EFI/EFI/OC/config.plist`.

### 4. macOS: kexts and GPU bundles

```
sudo cp -R $P/Extensions/RDNA4FB.kext $P/Extensions/Navi48Accel.kext /Library/Extensions/
sudo cp -R /tmp/rdna4-signed/Navi48Metal.bundle /tmp/rdna4-signed/Navi48VADriver.bundle /Library/GPUBundles/
# Metal 4: the bundle offers Metal 4 only when these two marker files exist
sudo touch /Library/GPUBundles/Navi48Metal.metal4-on /Library/GPUBundles/Navi48Metal.metal4-family
# HEVC hardware encode: VideoToolbox looks for AMDRadeonVADriver2. Only if NO AMDRadeonVADriver2.bundle exists yet:
sudo mkdir -p /Library/GPUBundles/AMDRadeonVADriver2.bundle/Contents/MacOS
sudo ln -s /Library/GPUBundles/Navi48VADriver.bundle/Contents/MacOS/Navi48VADriver \
  /Library/GPUBundles/AMDRadeonVADriver2.bundle/Contents/MacOS/AMDRadeonVADriver2
```

### 5. macOS: services

```
sudo mkdir -p /usr/local
sudo cp -R $P/navi48 /usr/local/navi48
sudo cp -R $P/python /usr/local/navi48/python      # the services' own Python 3.12 (python-build-standalone)
sudo cp $P/LaunchDaemons/*.plist /Library/LaunchDaemons/
sudo chmod 644 /Library/LaunchDaemons/com.navi48.*.plist
sudo mkdir -p /Library/Logs/RDNA4 "/Library/Application Support/Navi48/apps-state"
echo '{"boot_id": "manual-install", "time": "'"$(date '+%Y-%m-%d %H:%M:%S')"'"}' | \
  sudo tee "/Library/Application Support/Navi48/apps-state/installed.json" >/dev/null
```

The package has no symbolic links (some unpackers break them); create the Python ones:

```
cd /usr/local/navi48/python
while read -r l t; do sudo rm -f "$l"; sudo ln -s "$t" "$l"; done <<'LINKS'
bin/2to3 2to3-3.12
bin/idle3 idle3.12
bin/pydoc3 pydoc3.12
bin/python python3.12
bin/python3 python3.12
bin/python3-config python3.12-config
lib/pkgconfig/python3-embed.pc python-3.12-embed.pc
lib/pkgconfig/python3.pc python-3.12.pc
share/man/man1/python.1 python3.12.1
share/man/man1/python3.1 python3.12.1
LINKS
cd ~/rdna4-manual
/usr/local/navi48/python/bin/python3 -I -c 'import sqlite3, ctypes, plistlib, hashlib, json' && echo python ok
```

Boot-guard flags (which one-boot switches the guard re-arms after a verified boot):

```
sudo mkdir -p /usr/local/navi48/nb
grep -v '^#' $P/defaults/$CARD.always | while IFS='=' read -r f v; do
  [ -n "$f" ] && printf '%s' "$v" | sudo tee "/usr/local/navi48/nb/$f" >/dev/null
done
```

Owner, permissions, quarantine (launchd refuses programs that are not root-owned or that carry the download flag):

```
for d in /Library/Extensions/RDNA4FB.kext /Library/Extensions/Navi48Accel.kext /Library/GPUBundles/Navi48Metal.bundle \
         /Library/GPUBundles/Navi48VADriver.bundle /Library/GPUBundles/AMDRadeonVADriver2.bundle /usr/local/navi48; do
  [ -e "$d" ] || continue
  sudo chown -R root:wheel "$d"; sudo chmod -R go-w "$d"; sudo chmod -R a+rX "$d"; sudo xattr -dr com.apple.quarantine "$d"
done
sudo chown root:wheel /Library/GPUBundles/Navi48Metal.metal4-*; sudo chmod 644 /Library/GPUBundles/Navi48Metal.metal4-*
```

The desktop service only starts programs whose checksums are in its manifest
(`/usr/local/navi48/desktop/manifest.json`: driver versions, macOS build, file hashes). Write it with the `manifest` command of
this repository's [`n48-install-root.sh`](n48-install-root.sh) (it reads files, writes only the manifest; release DMGs up to rc5c
do not have this command yet). Run it again after you replace a driver file or update macOS:

```
sudo sh /path/to/repo/installer/n48-install-root.sh manifest /Volumes/EFI
```

### 6. NVRAM switches

```
grep -v '^#' $P/defaults/$CARD.nvram | while IFS='=' read -r k v; do
  case "$k" in navi48-*) sudo nvram "$k=$v" ;; esac
done
```

### 7. Optional: the apps

```
sudo mkdir -p /Applications/RDNA4
sudo cp -R "apps/RDNA4 Settings.app" "apps/RDNA4 Report.app" /Applications/RDNA4/
sudo xattr -dr com.apple.quarantine /Applications/RDNA4
```

(Leave out RDNA4 Uninstall: it only undoes what the installer did.)

### 8. Allow and restart

```
sudo kmutil load -p /Library/Extensions/RDNA4FB.kext
sudo kmutil load -p /Library/Extensions/Navi48Accel.kext
```

Click **Allow** in System Settings -> Privacy & Security (macOS may ask for one more restart for it), then restart. The first boot
takes 1-2 minutes before the desktop comes; wait.

### Manual uninstall

1. Put back your `config.plist` backup (or remove the four `Kernel -> Add` entries you added and the driver's boot-args), and
   delete `Navi48Bringup.kext` and `Navi48LocalAnchor.kext` from `EFI/OC/Kexts` (Lilu / AMFIAnchor only if nothing else uses them).
2. Delete the files of steps 4, 5 and 7:

```
sudo launchctl bootout system /Library/LaunchDaemons/com.navi48.*.plist 2>/dev/null
sudo rm -rf /Library/Extensions/RDNA4FB.kext /Library/Extensions/Navi48Accel.kext \
  /Library/GPUBundles/Navi48Metal.bundle /Library/GPUBundles/Navi48VADriver.bundle /Library/GPUBundles/Navi48Metal.metal4-* \
  /usr/local/navi48 /Library/LaunchDaemons/com.navi48.*.plist /Library/Logs/RDNA4 "/Library/Application Support/Navi48" \
  /Applications/RDNA4
```

   Delete `/Library/GPUBundles/AMDRadeonVADriver2.bundle` only if you made it in step 4 (it holds just the link).
3. NVRAM: `sudo nvram -d <key>` for every key in `defaults/<card>.nvram`, plus the ones RDNA4 Settings may have written:
   `navi48-s3one navi48-fan-curve navi48-fan-zero navi48-n44 navi48-gfxmax navi48-gfxcg navi48-idlex navi48-gva navi48-vcnrt`.
4. To withdraw the signing trust: `sudo rm -rf "/Library/Application Support/RDNA4/Signing"` (after the anchor kext is gone).
5. Restart.

## Firefox

Firefox on the card needs the boot-arg `ipc_control_port_options=0`. It lowers a macOS protection of process control ports, so the
installer does **not** set it: add it yourself to `boot-args` in OpenCore if you use Firefox and accept that trade-off.
Edge, Brave and other Chromium browsers do not need it.

## Fan settings without the app

The app writes these NVRAM keys; they apply at the next restart:

```
sudo nvram navi48-fan-zero=0                                  # fans always turn
sudo nvram navi48-fan-zero=1                                  # fans stop while cool (the card's default)
sudo nvram navi48-fan-curve=40:30,55:40,65:55,75:75,85:100    # 5 points, hotspot C : fan %
sudo nvram -d navi48-fan-curve                                # back to the card's automatic curve
```

The driver checks every curve against the card's own limits (rising temperatures, speeds never falling, last point at least 50 %
and at most 95 C) and refuses anything else; `ioreg -r -c Navi48Bringup -l | grep FanSettings` shows what is in force.
