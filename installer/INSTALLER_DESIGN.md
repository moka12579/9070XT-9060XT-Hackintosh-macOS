# Generic installer: design (18 Nov 2026)

Goal: one package that installs on any OpenCore PC with an RX 9070 / 9070 XT / 9060 XT, like NullMoth's single
installer. Today's installers (`n1/install*.scpt`, `package-NNN/install/*.py`) are pinned to the owner's machine and
cannot be given to anyone.

## Principle (owner, 18 Nov: "kullanıcı çok fazla uğraşmasın")

The user never opens Terminal, never edits config.plist, never types an NVRAM key, a boot-arg or a fan curve, never signs anything.

What the user does:
1. Downloads the release and double-clicks **RDNA4 Install**.
2. Reads one screen (what will be installed, how to undo it) and clicks Devam.
3. Types their password into macOS's own dialog (the installer never sees it).
4. Clicks **Allow** once in System Settings -> Privacy & Security for the framebuffer kext (macOS requires this for kexts in
   /Library/Extensions; the installer opens that pane and waits). This is the only step that cannot be automated.
5. Restarts.

What the installer does by itself:
- preflight (n48-preflight.sh): macOS version, card, OpenCore, disk space; stops with a plain sentence if something is missing;
- finds the EFI partition that holds OC/config.plist (asks only if there are several), backs up config.plist and the kexts next to it;
- adds the kexts in the right OpenCore order (Lilu if missing, AMFIAnchor, the machine's own anchor, Navi48Bringup) and the boot-args;
- sets the per-card defaults (the proven set for Navi 48; read-only for a card still being ported);
- creates this Mac's own signing CA, signs the GPU bundles, makes the anchor kext (n48_local_signing.py), installs the bundles and services;
- writes a receipt; puts three small apps next to it.

The three apps:
- **RDNA4 Settings** (n48-settings.sh): fans Automatic / Quiet / Cool / "fans always on", chosen from a list; more settings later
  the same way (never raw numbers).
- **RDNA4 Report**: one click collects what a bug report needs (driver log lines, card, versions), without serial numbers, user names
  or other logs, and shows the file to attach.
- **RDNA4 Uninstall**: puts the backed-up config.plist back and removes every installed file listed in the receipt.

Safety net without user effort: if a boot does not reach the desktop the user picks the backup entry in the OpenCore menu (the
installer adds it) or simply restarts: the boot guard clears one-boot switches by itself.

## What is pinned today, and what the generic installer does instead

| Pinned today | Generic |
|---|---|
| EFI volume / partition UUID (`plan.json`) | the user picks the EFI (mounted by `diskutil`); the installer checks it holds `OC/config.plist` |
| `config_sha256_any` (a list of the owner's config.plist hashes) | read the user's config.plist, add / update our `Kernel -> Add` entries and boot-args with a dated backup next to it |
| `old_driver` UUID that must be loaded | any or none; the receipt records what was there for rollback |
| desktop / HDMI manifests with the owner's monitor EDIDs and boot-specific hashes | built on the user's machine at first boot from what the kext reports (EDID, ports) |
| Metal / VA bundles signed by the owner's CA | see "Signing" (decision pending) |
| apps allow-list (owner's apps) | starts empty, the apps service fills it from the user's own Applications |
| `/usr/local/navi48` tools, LaunchDaemons with the owner's switch set | the minimal set: gva, apps, desktop-startup / watch, nbguard; experiment services off |
| 40-odd experiment boot-args (`navi48-dp160-trial`, `navi48-smu-board-capture`, ...) | the minimal set the release needs, documented one by one |

## Pieces

1. `n48-preflight.sh` (done, read-only): macOS version, card (proven / being ported / unknown), OpenCore, Lilu,
   our kexts, other RDNA4 drivers, boot-args, AMFI route, disk space.
2. `n48-install` (to write): preflight -> EFI choice -> backup -> kexts into `EFI/OC/Kexts` + config entries -> GPU
   bundles into `/Library/GPUBundles` -> services -> receipt. Only with the administrator password the user types into
   macOS's own dialog. No restart by itself. A valid existing receipt switches to an in-place update; the original
   pre-install backup stays immutable and a failed update rolls back to the previous release.
3. `n48-uninstall`: undoes the receipt (config.plist backup back, files removed).
4. Per-card defaults: Navi 48 = the proven boot-arg set; Navi 44 = read-only until each step is released.

## Signing: DECIDED 18 Nov = each user's own CA

The owner's machine: AMFIAnchor (b00t0x, BSD-3, published Lilu plugin) + a codeless anchor kext with the owner's CA public
key; the GPU bundles are signed by that CA. Other users get **the same setup with their own CA**, made on their machine by
`n48_local_signing.py`, following AMFIAnchor's own "sign your own modules" guide (`third_party/amfianchor`, unmodified
`signing-ca.cnf` + `make_injector.py`, BSD-3 licence kept):

```
python3 n48_local_signing.py init                                  # private chain in ~/Library/Application Support/Navi48/LocalSigning (0700)
python3 n48_local_signing.py anchor --out Navi48LocalAnchor.kext   # codeless anchor kext from the PUBLIC root only
python3 n48_local_signing.py --rcodesign ./rcodesign sign Navi48Metal.bundle    signed/Navi48Metal.bundle
python3 n48_local_signing.py --rcodesign ./rcodesign sign Navi48VADriver.bundle signed/Navi48VADriver.bundle
```

- Certificate names: `Navi48 Local Root CA <8 random hex>` etc. No user, host or e-mail in them.
- `init` builds the chain aside and renames it into place only when complete; it never overwrites an existing chain.
- `sign` never changes its input; it repairs rcodesign 0.29's legacy SHA-1 seal entries (the bug the owner's trial found),
  signs the main executable again over the repaired seal, and verifies every Mach-O.
- OpenCore order: Lilu -> AMFIAnchor -> Navi48LocalAnchor (ExecutablePath empty, MinKernel 20.0.0, MaxKernel 25.99.99).
- rcodesign 0.29.0 (apple-codesign, MPL-2.0): fetched by the installer from its GitHub release
  `apple-codesign-0.29.0-x86_64-apple-darwin.tar.gz`, sha256 `14ef11bedd51a8d95eafd767939ae96d5900e5a61511bef75bb21db6e7c74140`.
- What the anchor means (README must say it): platform trust for ANY code signed under that machine's root. Only that
  machine holds the key. Deleting the key folder and the anchor kext withdraws it.
- `amfi=0x80` stays documented as the no-signing alternative (lowers system security).

Tested here, 18 Nov 02:5x, in the scratch folder only (nothing installed, the owner's keys not touched): `init` (and its
refusal to overwrite), `status`, `anchor` (Info.plist = AMFIAnchor schema 1, 20-byte SKID, no private key), `sign` on copies
of the INSTALLED Navi48Metal 137 and Navi48VADriver bundles: `rcodesign verify` ok on all 4 Mach-O, `codesign -dvv` shows the
same structure as the owner's working signatures (identifier, 3 authorities, sealed files 2 / 0, no entitlements). NOT yet
proven: CoreTrust acceptance on a boot with a NEW anchor (needs a test machine; the owner's EFI stays as it is).
Note: copy bundles out of `/Library/GPUBundles` with `cp -R`, not `ditto` (`ditto` keeps the `restricted` flag and fails).

## Built 18 Nov 03:4x (tested in a scratch folder only: a fake OpenCore EFI + a fake system root, N48_FAKE=1; nothing installed here)

| File | What |
|---|---|
| `apps/install.applescript` -> **RDNA4 Install.app** | preflight -> one explanation screen -> ONE password dialog -> EFI found by itself (asks only if several) -> first install or in-place update -> opens Privacy & Security when a kext needs Allow; both finish with a restart button |
| `apps/uninstall.applescript` -> **RDNA4 Uninstall.app** | one confirmation -> uninstall from the receipt -> restart button |
| `apps/settings.applescript` -> **RDNA4 Settings.app** | runs `n48-settings.sh` (fan presets) |
| `apps/report.applescript` -> **RDNA4 Report.app** | runs `n48-report.sh`, shows the zip in Finder |
| `n48-install-root.sh` | the privileged part: find-efi / install / uninstall, receipt-driven |
| `n48-sign.sh` | the shell port of `n48_local_signing.py` (no Python on a clean macOS) |
| `n48-report.sh` | privacy-safe report (allow-listed registry keys, scrubbed log lines) |
| `build-release.sh` | assembles `RDNA4-Driver-<ver>/` (the app with everything inside, README.txt, LICENSES) |

Tests (all passed): anchor kext from the shell tool == AMFIAnchor's own make_injector.py output; both GPU bundles signed by the shell
tool, every nested file matches its seal, `codesign --verify --deep --strict` clean; install on a fake EFI: kext order Lilu ->
AMFIAnchor -> own anchor -> (user's kexts) -> Navi48Bringup, user's boot-args kept, the driver's old switches replaced by the card's
set, boot-args added to NVRAM -> Delete, other config sections unchanged; the second run updates in place instead; uninstall restores config.plist
byte for byte and leaves the user's own kexts; refused without touching anything: a hand-made installation (/usr/local/navi48),
a config that already lists Navi48Bringup, no supported card; EFI without Lilu: Lilu added FIRST; RX 9060 XT: only
navi48bringup=1; the built release installs and the copy in Applications/RDNA4 uninstalls; the report has no user / host name,
UUID or serial number. Fixed on the way: PlistBuddy aborts with many -c per call (now one per call); Lilu was appended last;
stale navi48 / rdna4- switches survived.

Direct-update tests use an A -> B -> C release chain against a fake EFI and fake system root. Twelve update tests and ten
uninstall tests verify that the first install's config backup and EFI moved-aside kext remain the uninstall target, even
when the EFI is remounted at a different path; Kernel / recovery-tool entries do not duplicate; pre-existing files,
NVRAM values and guard settings stay user-owned; service-only release changes are detected; the same release is a
no-op; a simulated crash is recovered before the next plan or uninstall; concurrent operations are rejected by the
shared lock; an injected late failure rolls back to the complete previous release; and EFI replacements use a rollback
copy on the system disk so a nearly full OpenCore partition can still be updated.

Still needed before a real release (inputs of build-release.sh):
- the generic services (`navi48/`, `LaunchDaemons/`) without the owner's manifests, monitor EDIDs or config hashes;
- GPU bundles built from source and NOT signed (each Mac signs its own), Navi48Accel, Lilu (acidanthera release), rcodesign 0.29.0;
- the owner's review of `defaults/navi48.bootargs` / `navi48.nvram` (DRAFT);
- Gatekeeper: an unsigned app downloaded from the internet opens with right-click -> Open the first time; only a paid Apple
  Developer ID + notarization removes that step (owner's decision);
- a first real install on a test machine (not the owner's: the installer refuses a hand-made installation on purpose).

## Added 18 Nov 04:0x after reading how NullMoth (1401.app) installs (tested on a fake EFI, nothing installed)

1. **Change preview** (`n48-install-root.sh plan`): the installer shows, in plain words, every kext entry, the boot-args before /
   after, the boot-picker entry, the files and NVRAM keys, before the "Kur" button; it works on a COPY of config.plist.
2. **Boot-picker way back** "RDNA4: Remove the driver (restore the pre-install config)": OpenCore's own UEFI shell (OpenShell.efi, BSD-3,
   from the OpenCore release) copied to EFI/OC/Tools/RDNA4/RDNA4Remove.efi with `RealPath=true`, so it runs ITS folder's
   startup.nsh (`rdna4-startup.nsh`); the user's normal UEFI Shell entry is untouched. The script restores
   EFI/OC/config.plist.rdna4-pre on the one volume that carries EFI/OC/rdna4-restore.txt, then resets. NOT yet run in real
   firmware (cannot be tested here): first real test on a test machine.
3. **Signed releases**: `make-release-key.sh` (EC P-256, key kept OFFLINE by the maintainer, never committed), `build-release.sh`
   with N48_RELEASE_KEY writes SHA256SUMS of every installer file + SHA256SUMS.sig + release-key.pub; the installer refuses a
   changed file, a changed list or a wrong signature (development builds without a key: list only).
4. **OpenCore Vault**: if `Misc -> Security -> Vault` is not Optional the installer stops before touching anything (new files
   would make OpenCore refuse to boot).

Bugs found and fixed while testing: the Tools counter also matched `RealPath = ` (an empty entry was padded in); uninstall left
the recovery tool and its files on the EFI.
Comparison with RX4Darwin v0.3.0 (read 18 Nov): their kext is a Lilu plugin injected by OpenCore and uses Apple's own signed
paravirtual Metal, so a user only copies one kext and adds one Kernel -> Add entry: no signing, no Allow. Our native Metal 3/4 and
hardware video need our own bundle in every app (hence the per-Mac CA, done by the installer) and RDNA4FB / Navi48Accel link
IOGraphicsFamily, which OpenCore cannot inject (hence the one Allow). Adopted from them: published SHA-256 per release asset,
documented kill switch (navi48bringup=0 / -liluoff), "keep a copy of your EFI on a USB stick", a manual-install section for experts.
