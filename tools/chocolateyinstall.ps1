$ErrorActionPreference = 'Stop'

if (-not (Get-OSArchitectureWidth 64) -or $env:chocolateyForceX86 -eq 'true') {
  throw 'FanControl requires a 64-bit installation of Windows.'
}

$packageArgs = @{
  packageName    = $env:ChocolateyPackageName
  fileType       = 'exe'
  url64bit       = 'https://github.com/Rem0o/FanControl.Releases/releases/download/V289/FanControl_289_net_10_0_Installer.exe'
  checksum64     = '0ce682631de20d5f8c467d68b3d30bd1a1ecf7800fec8d4832b301f42cd00cc8'
  checksumType64 = 'sha256'

  softwareName   = 'FanControl*'

  # Inno Setup
  silentArgs     = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /FORCECLOSEAPPLICATIONS /LOG=`"$($env:TEMP)\$($env:ChocolateyPackageName).$($env:ChocolateyPackageVersion).InnoInstall.log`""
  validExitCodes = @(0)
}

# Restart FanControl if chocolateybeforemodify.ps1 stopped it. Called from the finally
# block below, so it also runs when the install is skipped (on an upgrade, beforemodify
# has already stopped it by then) and when it fails: Inno Setup rolls back an aborted
# install, and fans on BIOS defaults until the next logon are worse than a restart
# attempt. The age check keeps a marker left behind by an uninstall from starting it
# on some unrelated later install.
function Restart-StoppedFanControl {
  $marker = Join-Path $env:TEMP 'fancontrol.wasrunning'
  if ((Test-Path $marker) -and (Get-Item $marker).LastWriteTime -gt (Get-Date).AddMinutes(-30)) {
    # Get-/Start-ScheduledTask report a "1/1 completed" progress record. Chocolatey's host
    # prints progress as "`rProgress: ..." padded to the window width and without a line
    # break, so the next message would start in the last column of that line. The
    # cmdlets are module functions and read $ProgressPreference from the global scope,
    # not from this script's.
    $progressPreferenceBefore = $global:ProgressPreference
    $global:ProgressPreference = 'SilentlyContinue'
    try {
      # Prefer FanControl's own "start with Windows" task: it runs in the user's session
      # with the user's token, which a direct start from an elevated or SYSTEM choco would not.
      # It starts FanControl the way a logon does, so its "Start minimized" setting applies.
      if (Get-ScheduledTask -TaskName 'FanControl' -TaskPath '\' -ErrorAction SilentlyContinue) {
        Write-Host 'Restarting FanControl via its scheduled task.'
        Start-ScheduledTask -TaskName 'FanControl' -TaskPath '\'
        for ($i = 0; $i -lt 10 -and -not (Get-Process -Name 'FanControl' -ErrorAction SilentlyContinue); $i++) {
          Start-Sleep -Seconds 1
        }
      }

      if (-not (Get-Process -Name 'FanControl' -ErrorAction SilentlyContinue)) {
        $exe = Join-Path ${env:ProgramFiles(x86)} 'FanControl\FanControl.exe'
        if ([Security.Principal.WindowsIdentity]::GetCurrent().IsSystem) {
          # Would land in session 0, invisible to the user.
          Write-Warning 'FanControl was running before the upgrade but cannot be restarted from the SYSTEM account. It will start at the next logon.'
        } else {
          # -m (--minimized) starts it in the tray, as it was before the upgrade. Without it
          # the window opens unless "Start minimized" is set in FanControl's settings.
          Write-Host 'Restarting FanControl.'
          Start-Process -FilePath $exe -ArgumentList '-m' -WorkingDirectory (Split-Path $exe)
        }
      }
    } catch {
      Write-Warning "FanControl could not be restarted: $($_.Exception.Message)"
    } finally {
      $global:ProgressPreference = $progressPreferenceBefore
    }
  }
  Remove-Item $marker -Force -ErrorAction SilentlyContinue
}

try {
  # FanControl's in-app update runs the same Inno Setup installer as this package, so the
  # installed version can be ahead of the one Chocolatey has recorded. Inno Setup does not
  # refuse a downgrade by default, so skip if the same or a newer version is installed.
  # Upstream versions are plain numbers (V289 = package 289.0.0 = FanControl.exe 289.0.0.0),
  # so only the major part is compared: [version] ranks 289.0.0.0 above 289.0.0, and a
  # package fix version such as 289.0.0.20261215 still has to count as 289.
  $packageMajor = ([version]$env:ChocolateyPackageVersion).Major

  $installDirs = @(
    Get-UninstallRegistryKey -SoftwareName 'FanControl*' -WarningAction SilentlyContinue |
      Where-Object { $_.InstallLocation } |
      ForEach-Object { $_.InstallLocation.TrimEnd('\') }
  ) + @(Join-Path ${env:ProgramFiles(x86)} 'FanControl')

  # Read the version from the file, not from the uninstall entry, so it is right however
  # the files were last replaced (this package, the in-app update or a copied portable ZIP).
  $installedMajor = $installDirs |
    ForEach-Object { Join-Path $_ 'FanControl.exe' } |
    Where-Object { Test-Path -LiteralPath $_ } |
    ForEach-Object { (Get-Item -LiteralPath $_).VersionInfo.FileMajorPart } |
    Where-Object { $_ -gt 0 } |
    Sort-Object -Descending |
    Select-Object -First 1

  $skipInstall = $false
  if ($installedMajor -and $installedMajor -ge $packageMajor) {
    if ($env:ChocolateyForce -eq 'true') {
      Write-Warning "FanControl $installedMajor is installed; installing $packageMajor anyway because --force was given."
    } else {
      Write-Host "FanControl $installedMajor is already installed (this package: $packageMajor). Nothing to install."
      if ($installedMajor -gt $packageMajor) {
        Write-Host 'It was probably updated from inside FanControl. The package does not downgrade it; use --force to install it anyway.'
      }
      $skipInstall = $true
    }
  }

  if (-not $skipInstall) {
    Install-ChocolateyPackage @packageArgs
  }
} finally {
  Restart-StoppedFanControl
}
