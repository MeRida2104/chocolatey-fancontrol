<#
.SYNOPSIS
    Installs and uninstalls the fancontrol package and asserts the result.
.DESCRIPTION
    Meant to run inside a throwaway VM or Windows Sandbox.

    Phase 1 installs with --ignore-dependencies. That exercises our own
    packaging in isolation, without pulling in the .NET runtime bundle, which
    is a WiX Burn package: it takes the global _MSIExecute mutex and fails with
    exit code 1618 whenever another install is in flight, which a freshly
    booted machine frequently has. Phase 1 also asserts that the shipped build
    is still framework-dependent, so that if upstream ever switches to a
    self-contained build the test tells you to drop the runtime dependency
    from the nuspec instead of silently forcing a needless 57 MB download on
    every user.

    Phase 2 performs the full install including dependencies, which is what a
    real user gets. Since the runtime dependency is required, failures here
    count as failures.

    Phase 3 covers FanControl's in-app update, which runs the same installer
    behind Chocolatey's back. It builds a package of an older version from
    this checkout's scripts, installs it, runs the current upstream installer
    directly and then asserts that the package skips the installer when the
    same or a newer version is already there (and still restarts FanControl),
    that --force installs anyway, and that a normal upgrade still installs.
    Finally an upgrade to a package with a wrong checksum has to fail and
    still leave FanControl running.

    -Quick runs none of the phases above. It is the smoke test the update
    workflow runs on the GitHub runner before pushing a new upstream release:
    it installs the package currently published on the community repository
    (with its .NET runtime dependency), starts FanControl, upgrades to the
    package in -Source and asserts that the installer ran, that FanControl.exe
    carries the package's major version (the skip logic relies on that), that
    FanControl runs again and that the runtime dependency still matches. Then
    it uninstalls. Only the upstream release changes between automatic
    updates, not the scripts, so this checks what a new release can break.

    The script exits with 1 if any assertion failed.
.PARAMETER Source
    Folder containing the built .nupkg and the nuspec.
.PARAMETER Retries
    How often a failing choco call is retried.
.PARAMETER OldVersion
    Package version of the older release used in phase 3. Must be older than
    the version in the nuspec.
.PARAMETER OldUrl
    Installer URL of that older release.
.PARAMETER OldChecksum
    SHA-256 of that installer.
.PARAMETER Quick
    Run only the upgrade smoke test from the published package (see above).
#>
param(
    [string]$Source = 'C:\pkg',
    [switch]$Quick,
    [int]$Retries = 3,
    # Vorgaengerversion fuer Phase 3. Version, URL und SHA-256 muessen zusammengehoeren.
    [string]$OldVersion  = '288.0.0',
    [string]$OldUrl      = 'https://github.com/Rem0o/FanControl.Releases/releases/download/V288/FanControl_288_net_10_0_Installer.exe',
    [string]$OldChecksum = '47c56a82ae57fcfa99c3f6847755e69e00902912071a4996cd98b0731a34174c'
)

$ErrorActionPreference = 'Stop'
$script:failed = 0
$installDir = 'C:\Program Files (x86)\FanControl'
$exePath    = Join-Path $installDir 'FanControl.exe'
$rcPath     = Join-Path $installDir 'FanControl.runtimeconfig.json'
$chocoLog   = 'C:\ProgramData\chocolatey\logs\chocolatey.log'

# Protokoll des ganzen Laufs neben dem Skript, damit man es nicht aus der Konsole kopieren
# muss. Wird bei jedem Lauf ueberschrieben. Ist der Ordner read-only (Windows Sandbox
# mappt C:\pkg so), landet es in $env:TEMP.
$transcriptPath = $null
foreach ($dir in @($PSScriptRoot, $env:TEMP)) {
    try {
        $path = Join-Path $dir 'Test-Package.log'
        # Start-Transcript meldet in PS 5.1 auch bei nicht beschreibbarem Ziel Erfolg.
        [IO.File]::WriteAllText($path, '')
        Start-Transcript -Path $path -Force -ErrorAction Stop | Out-Null
        $transcriptPath = $path
        break
    } catch { }
}
if ($transcriptPath) { Write-Host "Protokoll: $transcriptPath" -ForegroundColor Yellow }
else { Write-Host 'Protokoll konnte nicht angelegt werden.' -ForegroundColor Yellow }

function Assert($label, [bool]$ok) {
    if ($ok) { Write-Host "  [ OK ] $label" -ForegroundColor Green }
    else     { Write-Host "  [FAIL] $label" -ForegroundColor Red; $script:failed++ }
}
function Note($t) { Write-Host "  $t" -ForegroundColor Yellow }
function Step($t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }

# $true while any MSI or WiX Burn bundle holds the global installer mutex.
function Test-InstallerBusy {
    try { $m = [Threading.Mutex]::OpenExisting('Global\_MSIExecute'); $m.Dispose(); return $true }
    catch [Threading.WaitHandleCannotBeOpenedException] { return $false }
    catch [UnauthorizedAccessException]                 { return $true }
    catch                                               { return $false }
}

# The mutex is released between transactions, so a single free reading proves
# nothing. Require it to stay free for a stretch before calling it idle.
function Wait-InstallerIdle([int]$StableSec = 20, [int]$TimeoutSec = 600) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $freeSince = $null
    while ($true) {
        if (Test-InstallerBusy) {
            if ($freeSince) { Note 'Windows Installer wieder belegt, Zaehler zurueckgesetzt.' }
            $freeSince = $null
        }
        elseif (-not $freeSince) { $freeSince = Get-Date }
        elseif (((Get-Date) - $freeSince).TotalSeconds -ge $StableSec) { return $true }

        if ((Get-Date) -ge $deadline) { Note "Nach $TimeoutSec s nicht ruhig geworden - fahre trotzdem fort."; return $false }
        Start-Sleep -Seconds 3
    }
}

# choco output goes to the host, so only the exit code lands on the pipeline. The
# console output of the last call, including Write-Host from the package scripts, is
# kept in $script:lastChocoOutput. Not chocolatey.log: its debug lines contain the
# package scripts' source, so every message text in them would always match.
# No 2>&1: with ErrorActionPreference Stop, Windows PowerShell 5.1 turns every
# stderr line into a terminating error.
# -Once: kein neuer Versuch, fuer Aufrufe, die fehlschlagen sollen.
function Invoke-Choco([string[]]$ChocoArgs, [switch]$WaitFirst, [switch]$Once) {
    $attempts = if ($Once) { 1 } else { $Retries }
    for ($i = 1; $i -le $attempts; $i++) {
        if ($WaitFirst) { Wait-InstallerIdle | Out-Null }
        & choco @ChocoArgs | Tee-Object -Variable chocoOut | Out-Host
        $code = $LASTEXITCODE
        $script:lastChocoOutput = $chocoOut | Out-String
        if ($code -eq 0) { return 0 }
        if ($i -lt $attempts) { Note "Versuch $i fehlgeschlagen (Exitcode $code), neuer Versuch in 45 s..."; Start-Sleep 45 }
    }
    return $code
}

function Get-UninstallEntry {
    Get-ItemProperty @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    ) -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'FanControl*' }
}

function Show-ChocoLogTail {
    if (Test-Path $chocoLog) { Note 'Letzte Zeilen aus chocolatey.log:'; Get-Content $chocoLog -Tail 25 | ForEach-Object { "    $_" } }
}

function Get-InstalledMajor {
    if (Test-Path $exePath) { (Get-Item $exePath).VersionInfo.FileMajorPart } else { $null }
}

function Get-ChocoRecordedVersion {
    $line = choco list --limit-output | Where-Object { $_ -like 'fancontrol|*' } | Select-Object -First 1
    if ($line) { ($line -split '\|')[1] } else { $null }
}

function Wait-FanControl {
    for ($i = 0; $i -lt 15 -and -not (Get-Process FanControl -ErrorAction SilentlyContinue); $i++) { Start-Sleep 1 }
    Get-Process FanControl -ErrorAction SilentlyContinue | Select-Object -First 1
}

# URL und SHA-256 des Installers, den das aktuelle Paket laedt.
function Get-CurrentInstaller {
    $install = Get-Content (Join-Path $Source 'tools\chocolateyinstall.ps1') -Raw -Encoding UTF8
    @{
        Url  = [regex]::Match($install, "url64bit\s*=\s*'([^']+)'").Groups[1].Value
        Hash = [regex]::Match($install, "checksum64\s*=\s*'([^']+)'").Groups[1].Value
    }
}

# Gleiche Skripte, andere Version, URL und Pruefsumme. Der Quellordner ist in der Sandbox
# read-only gemappt, daher wird in $env:TEMP\$Name gebaut.
function New-TestPackage([string]$Name, [string]$Version, [string]$Url, [string]$Checksum) {
    $dir = Join-Path $env:TEMP $Name
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $dir | Out-Null
    Copy-Item (Join-Path $Source 'fancontrol.nuspec') $dir
    Copy-Item (Join-Path $Source 'tools') $dir -Recurse

    # -Encoding UTF8 beim Lesen: die nuspec hat kein BOM, PS 5.1 laese sonst ANSI (Mojibake im Autorennamen).
    $nuspecPath = Join-Path $dir 'fancontrol.nuspec'
    $nuspec = Get-Content $nuspecPath -Raw -Encoding UTF8
    $nuspec = $nuspec -replace '(?<=<version>)[^<]+', $Version
    Set-Content $nuspecPath $nuspec -Encoding UTF8

    $installPath = Join-Path $dir 'tools\chocolateyinstall.ps1'
    $install = Get-Content $installPath -Raw -Encoding UTF8
    $install = $install -replace "(?m)(?<=^\s*url64bit\s*=\s*')[^']+", $Url
    $install = $install -replace "(?m)(?<=^\s*checksum64\s*=\s*')[^']+", $Checksum
    Set-Content $installPath $install -Encoding UTF8

    & choco pack $nuspecPath --output-directory $dir | Out-Host
    if (-not (Test-Path (Join-Path $dir "fancontrol.$Version.nupkg"))) { throw "Testpaket $Version konnte nicht gebaut werden." }
    return $dir
}

# Simuliert das In-App-Update: derselbe Installer, an Chocolatey vorbei. Der echte Updater nutzt
# /SILENT /MERGETASKS="!desktopicon"; /VERYSILENT haelt den Test ohne Fenster.
# FanControl beendet sich vor dem Update selbst. Laeuft es noch, sind seine Dateien gesperrt,
# und mit /SUPPRESSMSGBOXES bricht Inno Setup mit Exitcode 5 ab.
function Invoke-UpstreamInstaller {
    Get-Process FanControl -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2
    $installer = Get-CurrentInstaller
    $url  = $installer.Url
    $hash = $installer.Hash
    $file = Join-Path $env:TEMP 'fancontrol-upstream-installer.exe'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $pp = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # IWR-Fortschritt ist in PS 5.1 extrem langsam
    try { Invoke-WebRequest -Uri $url -OutFile $file -UseBasicParsing } finally { $ProgressPreference = $pp }
    if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $hash) { throw "Checksumme des Upstream-Installers stimmt nicht: $url" }
    $log  = Join-Path $env:TEMP 'fancontrol-upstream-installer.log'
    $code = (Start-Process -FilePath $file -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=`"$log`"" -Wait -PassThru).ExitCode
    if ($code -ne 0 -and (Test-Path $log)) {
        Note "Letzte Zeilen aus $($log):"
        # Out-Host, sonst landen die Zeilen im Rueckgabewert neben dem Exitcode.
        Get-Content $log -Tail 15 | ForEach-Object { "    $_" } | Out-Host
    }
    $code
}

# Regressionswaechter: verlangt der installierte Build noch die Runtime, die die nuspec deklariert?
function Test-RuntimeDependency {
    Step 'Regressionswaechter: Runtime-Abhaengigkeit noch korrekt?'
    Assert 'FanControl.runtimeconfig.json vorhanden' (Test-Path $rcPath)
    if (-not (Test-Path $rcPath)) { return }

    $opts = (Get-Content $rcPath -Raw | ConvertFrom-Json).runtimeOptions
    Note "tfm: $($opts.tfm)"

    # Self-contained Builds fuehren "includedFrameworks", framework-abhaengige "framework(s)".
    Assert 'Build ist framework-abhaengig (nicht self-contained)' ($null -eq $opts.includedFrameworks)
    if ($opts.includedFrameworks) {
        Note 'ACHTUNG: Upstream liefert die Runtime jetzt mit.'
        Note '=> <dependency> aus fancontrol.nuspec ENTFERNEN, sonst zwingst du Nutzern 57 MB .NET auf.'
    }

    $fwList = if ($opts.framework) { @($opts.framework) } else { $opts.frameworks }
    if (-not $fwList) { return }
    foreach ($fwItem in $fwList) {
        Note "benoetigt Framework: $($fwItem.name) $($fwItem.version)"
    }

    # Reine Informationsausgabe ohne Assert-Fehler
    $isDesktop = $fwList.name -contains 'Microsoft.WindowsDesktop.App'
    Note "WindowsDesktop Runtime angefordert: $isDesktop"

    $fw = $fwList | Select-Object -First 1

    # Gegenprobe: deckt die im nuspec deklarierte Abhaengigkeit diese Runtime ab?
    $nuspec = Join-Path $Source 'fancontrol.nuspec'
    if (-not (Test-Path $nuspec)) { Note "nuspec unter $nuspec nicht gefunden - Gegenprobe uebersprungen."; return }
    $dep = ([xml](Get-Content $nuspec -Raw -Encoding UTF8)).package.metadata.dependencies.dependency |
           Where-Object { $_.id -match 'desktopruntime' }
    if ($dep) {
        Note "nuspec deklariert: $($dep.id) $($dep.version)"
        $needMajor = ([version]$fw.version).Major
        $depMajor  = if ($dep.id -match 'dotnet-(\d+)\.') { [int]$Matches[1] } else { -1 }
        Assert "nuspec-Abhaengigkeit passt zur benoetigten Runtime (major $needMajor)" ($depMajor -eq $needMajor)
    } else {
        Assert 'nuspec deklariert eine desktopruntime-Abhaengigkeit' $false
    }
}

# Ergebnis ausgeben, Protokoll schliessen, mit 1 beenden, wenn etwas fehlschlug (fuer CI).
function Complete-Test {
    Step 'Ergebnis'
    if ($script:failed -eq 0) { Write-Host 'ALLE PRUEFUNGEN BESTANDEN' -ForegroundColor Green }
    else { Write-Host "$($script:failed) PRUEFUNG(EN) FEHLGESCHLAGEN" -ForegroundColor Red }
    if ($transcriptPath) {
        Write-Host "Protokoll: $transcriptPath" -ForegroundColor Yellow
        Stop-Transcript | Out-Null
    }
    if (-not $Quick) { Write-Host "`nFenster bleibt offen. Sandbox schliessen verwirft alles." }
    exit ([int]($script:failed -gt 0))
}

Step 'Chocolatey bereitstellen'
if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    Set-ExecutionPolicy Bypass -Scope Process -Force
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-Expression ((New-Object Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
    $env:PATH += ";$env:ALLUSERSPROFILE\chocolatey\bin"
}
choco --version

# Version des zu testenden Pakets. Die Asserts zum Ueberspringen haengen an den
# Meldungstexten von chocolateyinstall.ps1.
# -Encoding UTF8: die nuspec hat kein BOM, PS 5.1 laese sie sonst als ANSI.
$current      = ([xml](Get-Content (Join-Path $Source 'fancontrol.nuspec') -Raw -Encoding UTF8)).package.metadata.version
$currentMajor = ([version]$current).Major
$skipPattern  = 'FanControl \d+ is already installed \(this package'

# ------------------------------------------------------------------ Quick ---
# Weg eines echten Nutzers bei einem automatischen Update: veroeffentlichtes Paket
# installieren, FanControl laeuft, Upgrade auf das neue Paket aus $Source.
if ($Quick) {
    $community = 'https://community.chocolatey.org/api/v2/'

    Step 'QUICK - Veroeffentlichtes Paket installieren (inkl. .NET-Runtime)'
    $code = Invoke-Choco @('install', 'fancontrol', "--source=$community", '-y', '--no-progress') -WaitFirst
    Assert 'choco install (veroeffentlicht) Exitcode 0' ($code -eq 0)
    if ($code -ne 0) { Show-ChocoLogTail }
    $published = Get-ChocoRecordedVersion
    Note "Veroeffentlicht: $published, zu testen: $current"

    Step "QUICK - Upgrade auf $current bei laufendem FanControl"
    if (Test-Path $exePath) { Start-Process -FilePath $exePath -ArgumentList '-m' -WorkingDirectory $installDir }
    $before = Wait-FanControl
    Assert 'FanControl laeuft vor dem Upgrade' ($null -ne $before)

    if ($published -and [version]$published -ge [version]$current) {
        # Probelauf ohne neues Release, oder ein frueherer Lauf hat schon gepusht, aber nicht
        # committet. Dann gibt es nichts zu aktualisieren: neu installieren, nur aus $Source,
        # damit nicht das gleichnamige Paket der Community genommen wird.
        Note "$current ist schon veroeffentlicht - install --force statt upgrade."
        $code = Invoke-Choco @('install', 'fancontrol', "--version=$current", "--source=$Source", '--force', '-y', '--no-progress') -WaitFirst
    } else {
        # Community als zweite Quelle: aendert das neue Release die Runtime-Abhaengigkeit,
        # muss sie von dort kommen, wie beim Nutzer.
        $code = Invoke-Choco @('upgrade', 'fancontrol', "--version=$current", "--source=$Source;$community", '-y', '--no-progress') -WaitFirst
    }
    Assert 'choco Exitcode 0' ($code -eq 0)
    if ($code -ne 0) { Show-ChocoLogTail }
    Assert 'Installer lief (nicht uebersprungen)' ($script:lastChocoOutput -notmatch $skipPattern)
    # Die Ueberspringen-Logik vergleicht diese Nummer mit der Paketversion. Aendert upstream
    # das Versionsschema der EXE, schlaegt das hier fehl statt still bei den Nutzern.
    Assert "FanControl.exe hat Version $currentMajor (gefunden: $(Get-InstalledMajor))" ((Get-InstalledMajor) -eq $currentMajor)
    Assert "Chocolatey kennt jetzt $current" ((Get-ChocoRecordedVersion) -eq $current)
    $after = Wait-FanControl
    Assert 'FanControl laeuft danach wieder' ($null -ne $after)
    if ($before -and $after) { Assert 'FanControl wurde neu gestartet (neue PID)' ($after.Id -ne $before.Id) }

    Test-RuntimeDependency

    Step 'QUICK - Deinstallation'
    $code = Invoke-Choco @('uninstall', 'fancontrol', '-y', '--no-progress')
    Assert 'choco uninstall Exitcode 0' ($code -eq 0)
    Assert 'Uninstall-Eintrag entfernt' ($null -eq (Get-UninstallEntry))
    Assert 'Programmordner entfernt' (-not (Test-Path $exePath))

    Complete-Test
}

# ---------------------------------------------------------------- Phase 1 ---
Step 'PHASE 1 - Paket isoliert, ohne Abhaengigkeit'
$code = Invoke-Choco @('install', 'fancontrol', "--source=$Source", '--ignore-dependencies', '-y', '--no-progress') -WaitFirst
Assert 'choco install Exitcode 0' ($code -eq 0)
if ($code -ne 0) { Show-ChocoLogTail }

$entry = Get-UninstallEntry
Assert 'Uninstall-Eintrag in der Registry vorhanden' ($null -ne $entry)
if ($entry) { Note "-> $($entry.DisplayName)  |  $($entry.UninstallString)" }
Assert 'FanControl.exe liegt in C:\Program Files (x86)\FanControl' (Test-Path $exePath)

Test-RuntimeDependency

Step 'PHASE 1 - Deinstallation'
$code = Invoke-Choco @('uninstall', 'fancontrol', '-y', '--no-progress')
Assert 'choco uninstall Exitcode 0' ($code -eq 0)
Assert 'Uninstall-Eintrag entfernt' ($null -eq (Get-UninstallEntry))
Assert 'Programmordner entfernt' (-not (Test-Path $exePath))

# ---------------------------------------------------------------- Phase 2 ---
Step 'PHASE 2 - Vollinstallation inkl. .NET-Runtime (wie beim echten Nutzer)'
$code = Invoke-Choco @('install', 'fancontrol', "--source=$Source;https://community.chocolatey.org/api/v2/", '-y', '--no-progress') -WaitFirst
Assert 'choco install (mit Abhaengigkeit) Exitcode 0' ($code -eq 0)
if ($code -ne 0) {
    Show-ChocoLogTail
    if ($code -eq 1618) { Note 'Exitcode 1618 = ein anderer Installer war aktiv. Sandbox neu starten und erneut testen.' }
}

$installed = choco list --limit-output
Assert '.NET Desktop Runtime mitinstalliert' (@($installed | Where-Object { $_ -match 'desktopruntime' }).Count -gt 0)
Assert 'FanControl.exe nach Vollinstallation vorhanden' (Test-Path $exePath)

Step 'PHASE 2 - Upgrade bei laufendem FanControl'
# Ein erzwungenes Reinstall durchlaeuft wie ein Upgrade chocolateybeforemodify.ps1,
# das FanControl beendet. Danach muss es wieder laufen, sonst bleiben die Luefter
# bis zur naechsten Anmeldung ungesteuert.
if (Test-Path $exePath) {
    Start-Process -FilePath $exePath -ArgumentList '-m' -WorkingDirectory $installDir
    for ($i = 0; $i -lt 15 -and -not (Get-Process FanControl -ErrorAction SilentlyContinue); $i++) { Start-Sleep 1 }
    $before = Get-Process FanControl -ErrorAction SilentlyContinue
    Assert 'FanControl laeuft vor dem Upgrade' ($null -ne $before)

    $code = Invoke-Choco @('install', 'fancontrol', "--source=$Source", '--force', '--ignore-dependencies', '-y', '--no-progress') -WaitFirst
    Assert 'choco install --force Exitcode 0' ($code -eq 0)

    for ($i = 0; $i -lt 15 -and -not (Get-Process FanControl -ErrorAction SilentlyContinue); $i++) { Start-Sleep 1 }
    $after = Get-Process FanControl -ErrorAction SilentlyContinue
    Assert 'FanControl laeuft nach dem Upgrade wieder' ($null -ne $after)
    if ($before -and $after) { Assert 'FanControl wurde tatsaechlich neu gestartet (neue PID)' (@($after.Id) -notcontains $before[0].Id) }
}

Step 'PHASE 2 - Deinstallation'
# FanControl legt seine Autostart-Aufgabe erst an, wenn man "Start with Windows"
# einschaltet. Hier nachgebaut, damit geprueft werden kann, dass sie mit verschwindet.
$action  = New-ScheduledTaskAction -Execute 'FanControl' -WorkingDirectory "$installDir\"
$trigger = New-ScheduledTaskTrigger -AtLogOn
Register-ScheduledTask -TaskName 'FanControl' -TaskPath '\' -Action $action -Trigger $trigger -Force | Out-Null
Assert 'Autostart-Aufgabe vor der Deinstallation angelegt' ($null -ne (Get-ScheduledTask -TaskName 'FanControl' -ErrorAction SilentlyContinue))

$code = Invoke-Choco @('uninstall', 'fancontrol', '-y', '--no-progress')
Assert 'choco uninstall Exitcode 0' ($code -eq 0)
Assert 'Uninstall-Eintrag entfernt' ($null -eq (Get-UninstallEntry))
Assert 'Programmordner entfernt' (-not (Test-Path $exePath))
Assert 'Autostart-Aufgabe entfernt' ($null -eq (Get-ScheduledTask -TaskName 'FanControl' -ErrorAction SilentlyContinue))

# ---------------------------------------------------------------- Phase 3 ---
# Die .NET-Runtime ist aus Phase 2 noch installiert, daher reicht --ignore-dependencies.
# Bei upgrade und install --force laeuft vorher chocolateybeforemodify.ps1 (beendet
# FanControl, schreibt den Marker), bei install ohne vorhandenes Paket (3.1) nicht.
$oldMajor = ([version]$OldVersion).Major

Step "PHASE 3 - In-App-Update gegen Chocolatey (alt $OldVersion, aktuell $current)"
$oldSource = New-TestPackage 'fancontrol-old' $OldVersion $OldUrl $OldChecksum

Step "PHASE 3.1 - Aelteres Paket $OldVersion installieren"
$code = Invoke-Choco @('install', 'fancontrol', "--version=$OldVersion", "--source=$oldSource", '--ignore-dependencies', '-y', '--no-progress') -WaitFirst
Assert "choco install $OldVersion Exitcode 0" ($code -eq 0)
Assert "FanControl.exe hat Version $oldMajor" ((Get-InstalledMajor) -eq $oldMajor)
# Die Deinstallation in Phase 2 lief bei laufendem FanControl. Ihr Neustart-Marker darf
# diese Neuinstallation nicht dazu bringen, FanControl zu starten.
Assert 'Kein Neustart durch alten Marker der Deinstallation' ($script:lastChocoOutput -notmatch 'Restarting FanControl')

Step 'PHASE 3.2 - In-App-Update simulieren (Upstream-Installer direkt)'
$code = Invoke-UpstreamInstaller
Assert "Upstream-Installer Exitcode 0 (war $code)" ($code -eq 0)
Assert "FanControl.exe hat Version $currentMajor" ((Get-InstalledMajor) -eq $currentMajor)
Assert "Chocolatey kennt weiter $OldVersion" ((Get-ChocoRecordedVersion) -eq $OldVersion)

Step "PHASE 3.3 - Upgrade auf $current, gleiche Version schon installiert (muss ueberspringen)"
Start-Process -FilePath $exePath -ArgumentList '-m' -WorkingDirectory $installDir
$before = Wait-FanControl
Assert 'FanControl laeuft vor dem Upgrade' ($null -ne $before)
$code = Invoke-Choco @('upgrade', 'fancontrol', "--version=$current", "--source=$Source", '--ignore-dependencies', '-y', '--no-progress')
Assert 'choco upgrade Exitcode 0' ($code -eq 0)
Assert 'Installer uebersprungen' ($script:lastChocoOutput -match $skipPattern)
Assert "FanControl.exe hat weiter Version $currentMajor" ((Get-InstalledMajor) -eq $currentMajor)
Assert "Chocolatey kennt jetzt $current" ((Get-ChocoRecordedVersion) -eq $current)
$after = Wait-FanControl
Assert 'FanControl laeuft danach wieder' ($null -ne $after)
if ($before -and $after) { Assert 'FanControl wurde neu gestartet (neue PID)' ($after.Id -ne $before.Id) }
if ($after) {
    # Das Fenster erscheint erst, wenn FanControl fertig geladen hat. MainWindowHandle
    # ist 0, solange kein sichtbares Hauptfenster existiert (nur Tray-Symbol).
    Start-Sleep -Seconds 10
    $after.Refresh()
    Assert 'FanControl ohne Fenster neu gestartet (nur Tray)' ($after.MainWindowHandle -eq [IntPtr]::Zero)
}

Step "PHASE 3.4 - Aelteres Paket $OldVersion ueber installiertes $currentMajor (darf nicht downgraden)"
$code = Invoke-Choco @('upgrade', 'fancontrol', "--version=$OldVersion", '--allow-downgrade', "--source=$oldSource", '--ignore-dependencies', '-y', '--no-progress')
Assert 'choco upgrade --allow-downgrade Exitcode 0' ($code -eq 0)
Assert 'Installer uebersprungen (kein Downgrade)' ($script:lastChocoOutput -match 'does not downgrade')
Assert "FanControl.exe hat weiter Version $currentMajor" ((Get-InstalledMajor) -eq $currentMajor)
Assert 'FanControl laeuft danach wieder' ($null -ne (Wait-FanControl))

Step "PHASE 3.5 - --force installiert $OldVersion trotzdem"
$code = Invoke-Choco @('install', 'fancontrol', "--version=$OldVersion", '--force', "--source=$oldSource", '--ignore-dependencies', '-y', '--no-progress')
Assert 'choco install --force Exitcode 0' ($code -eq 0)
# Belegt nebenbei, dass der Installer selbst kein Downgrade verhindert.
Assert "FanControl.exe hat jetzt Version $oldMajor" ((Get-InstalledMajor) -eq $oldMajor)

Step "PHASE 3.6 - Normales Upgrade $OldVersion -> $current (Installer muss laufen)"
$code = Invoke-Choco @('upgrade', 'fancontrol', "--version=$current", "--source=$Source", '--ignore-dependencies', '-y', '--no-progress')
Assert 'choco upgrade Exitcode 0' ($code -eq 0)
Assert 'Installer lief (nicht uebersprungen)' ($script:lastChocoOutput -notmatch $skipPattern)
Assert "FanControl.exe hat Version $currentMajor" ((Get-InstalledMajor) -eq $currentMajor)

# Ein Paket mit hoeherer Hauptnummer (sonst wuerde es uebersprungen) und falscher Pruefsumme.
# beforemodify beendet FanControl, Install-ChocolateyPackage scheitert an der Pruefsumme.
# FanControl muss trotzdem wieder laufen, sonst bleiben die Luefter auf BIOS-Standard.
$brokenVersion = "$($currentMajor + 1).0.0"
Step "PHASE 3.7 - Fehlschlagendes Upgrade auf $brokenVersion (falsche Pruefsumme)"
$brokenSource = New-TestPackage 'fancontrol-broken' $brokenVersion (Get-CurrentInstaller).Url ('0' * 64)
if (-not (Get-Process FanControl -ErrorAction SilentlyContinue)) { Start-Process -FilePath $exePath -ArgumentList '-m' -WorkingDirectory $installDir }
$before = Wait-FanControl
Assert 'FanControl laeuft vor dem Upgrade' ($null -ne $before)
$code = Invoke-Choco @('upgrade', 'fancontrol', "--version=$brokenVersion", "--source=$brokenSource", '--ignore-dependencies', '-y', '--no-progress') -Once
Assert "choco upgrade schlaegt fehl (Exitcode $code)" ($code -ne 0)
Assert 'Neustart trotz Fehler ausgegeben' ($script:lastChocoOutput -match 'Restarting FanControl')
$after = Wait-FanControl
Assert 'FanControl laeuft danach wieder' ($null -ne $after)
if ($before -and $after) { Assert 'FanControl wurde neu gestartet (neue PID)' ($after.Id -ne $before.Id) }
Assert "FanControl.exe hat weiter Version $currentMajor" ((Get-InstalledMajor) -eq $currentMajor)
Assert "Chocolatey kennt weiter $current" ((Get-ChocoRecordedVersion) -eq $current)

Step 'PHASE 3 - Deinstallation'
$code = Invoke-Choco @('uninstall', 'fancontrol', '-y', '--no-progress')
Assert 'choco uninstall Exitcode 0' ($code -eq 0)
Assert 'Uninstall-Eintrag entfernt' ($null -eq (Get-UninstallEntry))
Assert 'Programmordner entfernt' (-not (Test-Path $exePath))

Complete-Test