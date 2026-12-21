# chocolatey-fancontrol

Chocolatey packaging for [Fan Control](https://getfancontrol.com/) by Rémi Mercier (Rem0o).

Package on the community repository: <https://community.chocolatey.org/packages/fancontrol>

```powershell
choco install fancontrol
```

## What this repository is

This repository contains **only the packaging scripts**. It contains no Fan Control
binaries — Fan Control is proprietary freeware and may not be redistributed. The
package downloads the official installer from the vendor's GitHub release at install
time and verifies its SHA256 checksum.

## Layout

| Path | Purpose |
| --- | --- |
| `fancontrol.nuspec` | Package metadata |
| `update.ps1` | AU (Chocolatey-AU) script that checks for a new upstream release and updates the checksum/URL/version automatically |
| `tools/chocolateyinstall.ps1` | Skips if the same or a newer Fan Control is already installed (e.g. by its in-app update), otherwise downloads and silently runs the official installer; restarts Fan Control if the upgrade stopped it, also when the upgrade fails |
| `tools/chocolateybeforemodify.ps1` | Stops a running Fan Control before upgrade/uninstall |
| `tools/chocolateyuninstall.ps1` | Runs Fan Control's own uninstaller silently and removes a leftover autostart task and the restart marker |
| `icons/fancontrol.png` | Icon referenced by `iconUrl` via jsDelivr |
| `test/New-SandboxConfig.ps1` | Generates a Windows Sandbox config for this checkout |
| `test/Test-Package.ps1` | The actual install/uninstall test |
| `test/Run-Test.cmd` | Wrapper so the ExecutionPolicy never gets in the way |

## Building

The whole cycle at a glance:

```powershell
choco pack                                                              # -> fancontrol.<version>.nupkg
choco install fancontrol -s . -y                                        # VM only, never your workstation
choco uninstall fancontrol -y
choco push fancontrol.<version>.nupkg -s https://push.chocolatey.org/
```

`choco pack` reads `fancontrol.nuspec` and packs `tools\**` into the nupkg. It stays
tiny (a few kB) because no binaries are embedded — if it ever comes out at tens of
megabytes, something is being bundled that must not be.

The install and uninstall lines above are the crude version. Use the sandbox described
below instead: it asserts the outcome rather than leaving you to eyeball it, and it
cannot wreck the machine you are working on.

## Behaviour with the in-app updater

Fan Control can update itself. Its updater runs the **same Inno Setup installer** this
package uses (it detects the `unins*.exe` of an installed copy and runs the installer
asset silently), so Chocolatey never learns about it and keeps the old version on
record. Without a guard, the next `choco upgrade` would reinstall a version that is
already there, or, if the package lags behind upstream while a version sits in
moderation, install an older one over a newer one: Inno Setup does not refuse a
downgrade by default.

`chocolateyinstall.ps1` therefore reads the version of the installed `FanControl.exe`
(from the uninstall entry's `InstallLocation` and the default
`C:\Program Files (x86)\FanControl`) and compares only the major part with the
package version: upstream versions are plain numbers (`V289` = package `289.0.0` =
`FanControl.exe` `289.0.0.0`), and a package fix version such as `289.0.0.20261215`
still counts as 289.

- Same or newer major already installed: the installer is skipped, Chocolatey still
  records the new package version.
- `--force`: installs anyway, with a warning, e.g. to repair an installation.
- Either way, a Fan Control that `chocolateybeforemodify.ps1` stopped for the upgrade is
  started again, so the fans do not stay on BIOS defaults until the next logon. This
  runs from a `finally` block, so it also happens when the upgrade fails (download error,
  wrong checksum, installer error): Inno Setup rolls back an aborted install, and the
  error itself still reaches Chocolatey.

The target version comes from `$env:ChocolateyPackageVersion`, so `update.ps1` has
nothing extra to maintain.

## Testing

Never test this on your working machine: the package installs a driver-touching
hardware utility and the point of the exercise is to watch it install and uninstall
cleanly. **Windows Sandbox** is the cheapest way to get a throwaway machine — it needs
no product key or ISO, since Windows Pro, Enterprise and Education include the
entitlement, and it resets completely every time you close it.

Enable it once, from an elevated PowerShell, then reboot:

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All
```

Then build the package, generate a sandbox config for your checkout and launch it:

```powershell
choco pack
.\test\New-SandboxConfig.ps1 -Start
```

The sandbox mounts the repository read-only at `C:\pkg` and runs the test on logon.
`New-SandboxConfig.ps1` exists because Windows Sandbox does not support relative paths
in `<MappedFolders>`, so the config has to be written for wherever the repository sits.
The generated `.wsb` is git-ignored.

Each run writes its whole console output to `test\Test-Package.log` (overwritten on
every run, git-ignored), so a result can be passed on without copying it from the
window. If the test folder is read-only, as `C:\pkg` in the sandbox is, the log goes to
`%TEMP%\Test-Package.log` instead; the test prints the path at the start and the end.

### What the test asserts

**Phase 1** installs with `--ignore-dependencies`, exercising this package alone:

- `choco install` succeeds and Fan Control lands in `C:\Program Files (x86)\FanControl`
- An uninstall entry is registered, so Chocolatey's auto-uninstaller has something to work with
- The shipped build is still framework-dependent and still asks for
  `Microsoft.WindowsDesktop.App` — if upstream ever switches to a self-contained build,
  this fails and tells you to drop the runtime dependency from the nuspec
- The major version that `FanControl.runtimeconfig.json` demands matches the
  `dotnet-<major>.0-desktopruntime` dependency declared in the nuspec
- Uninstalling leaves neither the registry entry nor the program folder behind

**Phase 2** repeats the install with dependencies, which is what a real user gets.

**Phase 3** simulates Fan Control's in-app update. It builds a package of an older
release (`-OldVersion`, default `288.0.0`, with `-OldUrl`/`-OldChecksum`) from this
checkout's scripts, then:

- installs that older package
- runs the current upstream installer directly, like the in-app updater does;
  `FanControl.exe` is now on the new version, Chocolatey still records the old one
- `choco upgrade` to the current version skips the installer, records the new version
  and restarts the Fan Control it stopped (new PID)
- `choco upgrade --allow-downgrade` to the older package does not downgrade, and Fan
  Control runs again afterwards
- `choco install --force` of the older package does install it, which also shows that
  the installer itself does not block downgrades
- a normal upgrade from the older to the current version runs the installer again
- an upgrade to a package with a higher version and a wrong checksum fails, yet Fan
  Control runs again afterwards (new PID) and both the installed and the recorded
  version stay as they were
- uninstalling leaves neither the registry entry nor the program folder behind

The skip checks match the messages written by `chocolateyinstall.ps1`; change both
together.

### Known snag: exit code 1618

The .NET Desktop Runtime ships as a WiX Burn bundle and takes the global
`_MSIExecute` mutex. A freshly booted machine is often still finishing its own
installer transactions, and the runtime then fails with `1618`
(`ERROR_INSTALL_ALREADY_RUNNING`). The test waits for that mutex to stay free for a
stretch and retries, but if it persists, restart the sandbox and run it again.

Two things inside the sandbox are expected and not worth chasing: Windows reports
itself as **not activated** (the sandbox image is a volume-license SKU with no
activation path), and Fan Control itself will not find any fans, because there is no
real sensor hardware. Neither affects what is being tested here.

## Publishing

```powershell
choco push fancontrol.<version>.nupkg -s https://push.chocolatey.org/
```

While a version is still in moderation it can be fixed and pushed again under the
same version number — it moves to "Updated" at the top of the queue rather than
losing its place.

## Automatic updates (GitHub Actions)

`.github/workflows/update.yml` checks hourly (and on demand via
*Actions → Update package → Run workflow*). A short Linux job compares the latest
upstream tag with the nuspec version; only when they differ does the Windows job start.
It then:

1. runs `update.ps1` (new URL, checksum, version, release notes, `choco pack`),
2. checks checksum, Authenticode signature (`CN=Rémi Mercier`) and that the installer is still Inno Setup,
3. runs `test\Test-Package.ps1 -Quick` on the runner (see below),
4. pushes the nupkg to the community repository,
5. commits the changed files back to `main`.

Any failing check stops the run before anything is published; since nothing was
committed, the next hourly run finds the release again and retries. The nupkg and the
test log are attached to the run as an artifact, also when the test failed. The manual
"Run workflow" has a *publish* checkbox; unchecked it is a dry run that only builds,
verifies and tests. Manual runs also run the smoke test when there is no new release.

The smoke test follows a real user's upgrade: it installs the package currently
published on the community repository (with the .NET runtime), starts Fan Control,
upgrades to the new package and asserts that the installer ran, that `FanControl.exe`
carries the new major version (the skip logic depends on it), that Fan Control runs
again with a new PID and that the runtime dependency still matches. Then it uninstalls.
The phases of the full test cover this package's own scripts, which an automatic
update does not change; run them in the VM after changing `tools\` or the nuspec. If
the new version is already published (a dry run without a new release, or an earlier
run that pushed but failed to commit), it reinstalls with `--force` instead of
upgrading.

It needs the API key from <https://community.chocolatey.org/account> as the repository
secret `CHOCO_API_KEY` (*Settings → Secrets and variables → Actions*).

## Updating to a new upstream release

Upstream tags releases as `V271`, `V272` and so on. Chocolatey needs three-part
versions, so `V271` becomes `271.0.0`.

### Automated (recommended)

Requires the [Chocolatey-AU](https://community.chocolatey.org/packages/chocolatey-au)
module:

```powershell
choco install chocolatey-au
```

Then, from the repo root:

```powershell
.\update.ps1
```

This checks the latest GitHub release via the API, and — if it's newer than the
version currently in `fancontrol.nuspec` — downloads the `net_10_0` installer asset,
computes its SHA256, and updates `url64bit`/`checksum64` in
`tools/chocolateyinstall.ps1` as well as `<version>`/`<releaseNotes>` in the nuspec.
It also packs the `.nupkg`. It does **not** check the Authenticode signature, verify
the silent-install switches, run the sandbox test, or push — continue at step 4 below
for those. If nothing changed, it just reports `No new version found` and exits.

This covers steps 1–3 below automatically. The manual steps stay documented here as a
fallback (e.g. if the upstream asset naming ever changes and the script's regex needs
adjusting) and to explain what the script is actually doing under the hood.

### Manual walkthrough

**1. Find the release and its assets.**

```powershell
$r = Invoke-RestMethod https://api.github.com/repos/Rem0o/FanControl.Releases/releases/latest
$r.tag_name
$r.assets | Select-Object name, size, browser_download_url
```

This package tracks the `net_10_0` **installer** asset, not the portable zip.

**2. Work out the new checksum.** Chocolatey requires one for every download, and it
has to be computed from the file itself:

```powershell
$v   = '272'                                          # new upstream version
$url = "https://github.com/Rem0o/FanControl.Releases/releases/download/V$v/FanControl_${v}_net_10_0_Installer.exe"
$tmp = "$env:TEMP\fancontrol-installer.exe"
Invoke-WebRequest $url -OutFile $tmp -UseBasicParsing
(Get-FileHash $tmp -Algorithm SHA256).Hash.ToLower()
Get-AuthenticodeSignature $tmp | Select-Object Status, @{n='Signer';e={$_.SignerCertificate.Subject}}
```

The signature check is worth the extra line — releases are signed by
`CN=Rémi Mercier`, and a broken or missing signature means the download is not what it
should be.

**3. Edit the two files.**

| File | Change |
| --- | --- |
| `fancontrol.nuspec` | `<version>`, `<releaseNotes>` |
| `tools/chocolateyinstall.ps1` | `url64bit`, `checksum64` |

**4. Check the silent arguments still apply.** They are Inno Setup switches. If a
release ever ships a different installer technology, `/VERYSILENT` stops working and
the install will hang instead of failing loudly:

```powershell
$bytes = [IO.File]::ReadAllBytes($tmp)
if ([Text.Encoding]::ASCII.GetString($bytes) -match 'Inno Setup Setup Data \(([\d\.a-z]+)\)') { $Matches[0] }
```

**5. Pack and test.**

```powershell
choco pack
```

1. **Boot the Virtual Machine**
Start the **Windows 11** VirtualBox VM.
2. **Run the Script**
Open PowerShell inside the virtual machine and execute the following command:
```powershell
powershell -ExecutionPolicy Bypass -File \\VBOXSVR\fancontrol\test\Test-Package.ps1 -Source \\VBOXSVR\fancontrol

```

Wait for both phases to come back green in the sandbox. The test verifies on its own
that the declared .NET runtime dependency still matches what the new build actually
requires, so that is not something you have to remember to check by hand.

**6. Push.**

```powershell
choco push fancontrol.<version>.nupkg -s https://push.chocolatey.org/
```

Do not reuse a version number that has already been approved; bump it. Versions still
sitting in moderation are the exception and may be replaced in place.

## Vendor permission

Fan Control's [license](https://github.com/Rem0o/FanControl.Releases/blob/master/LICENSE)
does not grant redistribution rights, so permission was requested before publishing.
Rémi Mercier (Rem0o), the author and rights holder, granted it in
[FanControl.Releases#4105](https://github.com/Rem0o/FanControl.Releases/issues/4105#issuecomment-5036906935)
on 2026-07-21: "Fine by me. […] Go ahead."

Note that this package redistributes nothing regardless — it downloads the official,
Authenticode-signed installer straight from the vendor's GitHub release and verifies
its SHA256 checksum before running it.

## License

The packaging scripts in this repository are provided as-is. Fan Control itself is
proprietary freeware licensed by its author for personal, non-commercial use; see the
[upstream license](https://github.com/Rem0o/FanControl.Releases/blob/master/LICENSE).
This repository is maintained independently and is not an official distribution channel.
