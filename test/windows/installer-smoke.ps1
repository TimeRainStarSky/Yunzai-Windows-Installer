param(
  [Parameter(Mandatory)][ValidateSet('sfx','win-appimg')][string]$Kind,
  [Parameter(Mandatory)][string]$Package
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class SmokeDialog {
  [DllImport("user32.dll")]
  public static extern IntPtr GetDlgItem(IntPtr dialog, int id);
  [DllImport("user32.dll", SetLastError = true)]
  public static extern bool PostMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
}
'@


$root = [Windows.Automation.AutomationElement]::RootElement
$children = [Windows.Automation.TreeScope]::Children
$descendants = [Windows.Automation.TreeScope]::Descendants
$all = [Windows.Automation.Condition]::TrueCondition
$invoke = [Windows.Automation.InvokePattern]::Pattern

function Get-Window([string]$Title, [string]$ProcessName) {
  foreach ($window in $root.FindAll($children, $all)) {
    if ($window.Current.Name -notmatch $Title) { continue }
    $owner = Get-Process -Id $window.Current.ProcessId -ErrorAction SilentlyContinue
    if ($owner -and $owner.ProcessName -match $ProcessName) { $window }
  }
}
function Wait-For([string]$Stage, [int]$Seconds, [scriptblock]$Probe) {
  Write-Host "Waiting for $Stage (up to $Seconds s)"
  $timer = [Diagnostics.Stopwatch]::StartNew()
  while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
    try { $result = & $Probe } catch [Windows.Automation.ElementNotAvailableException] { $result = $null }
    if ($result) {
      Write-Host "Ready: $Stage ($([math]::Round($timer.Elapsed.TotalSeconds, 1)) s)"
      return $result
    }
    Start-Sleep -Milliseconds 300
  }
  throw "Timed out waiting for $Stage"
}
function Press-Button([string]$Stage, [int]$Seconds, [string]$Title, [string]$ProcessName, [string]$Name) {
  $control = Wait-For $Stage $Seconds {
    $window = Get-Window $Title $ProcessName | Select-Object -First 1
    Get-Control $window $button $Name
  }
  $control.GetCurrentPattern($invoke).Invoke()
}
function Press-DialogControl([string]$Stage, [int]$Seconds, [string]$Title, [string]$ProcessName, [string]$Name, [int]$Id) {
  $hit = Wait-For $Stage $Seconds {
    $window = Get-Window $Title $ProcessName | Select-Object -First 1
    if (!$window) { return }
    foreach ($control in $window.FindAll($descendants, $all)) {
      if ($control.Current.Name -match $Name -and $control.Current.IsEnabled) {
        return @{ Window = $window; Control = $control }
      }
    }
  }
  $pattern = $null
  if ($hit.Control.TryGetCurrentPattern($invoke, [ref]$pattern)) {
    $pattern.Invoke()
    return
  }
  $handle = [IntPtr]$hit.Control.Current.NativeWindowHandle
  if ($handle -eq [IntPtr]::Zero -and $Id -gt 0) {
    $handle = [SmokeDialog]::GetDlgItem([IntPtr]$hit.Window.Current.NativeWindowHandle, $Id)
  }
  if ($handle -eq [IntPtr]::Zero -or ![SmokeDialog]::PostMessage($handle, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)) {
    throw "Unable to click TaskDialog button: $Stage"
  }
}
function Start-Package {
  $process = Start-Process -FilePath $script:packagePath -WorkingDirectory $script:work -PassThru
  $null = $script:launched.Add($process)
  Write-Host "Started package PID $($process.Id)"
}
function Test-RunningNode([string]$Directory, [int]$Seconds) {
  Wait-For 'Yunzai HTTP /status (Node started with the installed app)' $Seconds {
    try {
      $response = Invoke-RestMethod 'http://127.0.0.1:2536/status' -TimeoutSec 2
    } catch { return }
    if (!$response.header) { return }
    if (![string]::Equals($response.header.cwd, $Directory, [StringComparison]::OrdinalIgnoreCase)) {
      throw "Unexpected Yunzai working directory: $($response.header.cwd), expected: $Directory"
    }
    if (!$response.header.nodejsVersion) { throw 'The status endpoint did not return a Node.js version' }
    $response.header
  }
}
function Assert-Install([string]$Directory) {
  foreach ($entry in @('package.json','app.js','node_modules\.pnpm')) {
    if (!(Test-Path -LiteralPath (Join-Path $Directory $entry))) { throw "Missing installed entry: $entry" }
  }
  $manifest = Get-Content -Raw -LiteralPath (Join-Path $Directory 'package.json') | ConvertFrom-Json
  if ($manifest.name -ne 'trss-yunzai') { throw 'The installed package is not TRSS Yunzai' }
  Write-Host "Verified installed files and pnpm dependencies for $($manifest.name) $($manifest.version)"
}

$packagePath = (Resolve-Path -LiteralPath $Package).Path
$work = Join-Path $env:RUNNER_TEMP "YunzaiSmoke-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $work
$launched = New-Object 'System.Collections.Generic.List[System.Diagnostics.Process]'
$nodePid = $null
try {
  Write-Host "Windows session $((Get-Process -Id $PID).SessionId); testing $Kind in $work"
  if (Get-NetTCPConnection -LocalPort 2536 -State Listen -ErrorAction SilentlyContinue) {
    throw 'The Yunzai test port is already occupied'
  }
  Start-Package
  if ($Kind -eq 'sfx') {
    $installDir = Join-Path $env:LOCALAPPDATA 'Programs\Yunzai'
    $appDir = Join-Path $installDir 'app'
    if (Test-Path -LiteralPath $installDir) { throw 'The default SFX install directory is already occupied' }
    $installer = '^Yunzai 安装程序$'
    $psProcess = '^powershell$'
    Press-DialogControl 'SFX install button' 60 $installer $psProcess '开始安装' 0
    Press-DialogControl 'SFX GitHub source choice' 30 '请选择安装源' $psProcess '^GitHub' 0
    Press-DialogControl 'SFX confirm source' 20 '请选择安装源' $psProcess '^确认$' 0
    $finished = Wait-For 'SFX installer result' 600 {
      Get-Window '^安装(成功|失败)$' $psProcess | Select-Object -First 1
    }
    if ($finished.Current.Name -ne '安装成功') { throw 'SFX reported an installation failure' }
    Assert-Install $appDir
    Press-DialogControl 'SFX finish button' 20 '^安装成功
    $shortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Yunzai.lnk'
    if (!(Test-Path -LiteralPath $shortcut -PathType Leaf)) { throw 'SFX did not create a desktop shortcut' }
    if ((New-Object -ComObject WScript.Shell).CreateShortcut($shortcut).TargetPath -ne (Join-Path $installDir 'start.cmd')) {
      throw 'SFX shortcut has an unexpected target'
    }
    $start = Start-Process -FilePath (Join-Path $installDir 'start.cmd') -WorkingDirectory $installDir -PassThru
    $null = $launched.Add($start)
  } else {
    $appDir = Join-Path $work 'Yunzai'
    $stage = Wait-For 'WinAppImg dependency prompt or Yunzai installer' 120 {
      $native = Get-Window '^安装$' '^run(ner)?$' | Select-Object -First 1
      if ($native) { return 'Yunzai' }
      $dep = Get-Window '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' | Select-Object -First 1
      if ($dep) { return 'Dependency' }
    }
    if ($stage -eq 'Dependency') {
      Press-DialogControl 'WinAppImg dependency install' 20 '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' '^(OK|确定)$' 1
    }
    Press-DialogControl 'WinAppImg confirm Yunzai installation' 180 '^安装$' '^run(ner)?$' '^(OK|确定)$' 1
    Press-DialogControl 'WinAppImg GitHub source choice' 30 '^安装$' '^run(ner)?$' '^GitHub$' 10
    # Let the packaged runner's default countdown start the real application.
  }

  $seconds = if ($Kind -eq 'sfx') { 180 } else { 660 }
  $status = Test-RunningNode $appDir $seconds
  $nodePid = $status.processId
  Assert-Install $appDir
  if ($Kind -eq 'win-appimg') {
    $mount = Wait-For 'WinAppImg DwarFS mount process' 10 {
      Get-CimInstance Win32_Process -Filter "Name='dwarfs.exe'" |
        Where-Object { $_.CommandLine -like "*$packagePath*" } |
        Select-Object -First 1
    }
    Write-Host "DwarFS mount PID $($mount.ProcessId)"
  }
  Write-Host "PASS ${Kind}: Node $($status.nodejsVersion), PID $nodePid, $appDir"
  if ($env:GITHUB_STEP_SUMMARY) {
    "PASS: $Kind installed and Node $($status.nodejsVersion) responded on /status." >> $env:GITHUB_STEP_SUMMARY
  }
} catch {
  Write-Host "=== Visible windows and controls ==="
  foreach ($window in $root.FindAll($children, $all)) {
    try {
      if (!$window.Current.Name) { continue }
      Write-Host "PID $($window.Current.ProcessId): $($window.Current.Name)"
      $window.FindAll($descendants, $all) | Select-Object -First 40 | ForEach-Object {
        if ($_.Current.Name) { Write-Host "  $($_.Current.ControlType.ProgrammaticName): $($_.Current.Name)" }
      }
    } catch { Write-Host "Window disappeared while logging" }
  }
  Get-CimInstance Win32_Process | Where-Object {
    $_.Name -match 'Yunzai|runner|^run\.exe|bash|node|redis|dwarfs|pacman|7z|git'
  } | Format-Table ProcessId, ParentProcessId, Name, CommandLine -AutoSize | Out-String -Width 500 | Write-Host
  throw
} finally {
  if ($nodePid) {
    try { Invoke-WebRequest 'http://127.0.0.1:2536/exit' -UseBasicParsing -TimeoutSec 5 | Out-Null } catch {}
  }
  foreach ($process in $launched) {
    if (!$process.HasExited) {
      try { & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Host } catch { Write-Warning "Cleanup: $_" }
    }
  }
}
 $psProcess '^完成
    $shortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'installed.lnk'
    if (!(Test-Path -LiteralPath $shortcut -PathType Leaf)) { throw 'SFX did not create a desktop shortcut' }
    if ((New-Object -ComObject WScript.Shell).CreateShortcut($shortcut).TargetPath -ne (Join-Path $installDir 'start.cmd')) {
      throw 'SFX shortcut has an unexpected target'
    }
    $start = Start-Process -FilePath (Join-Path $installDir 'start.cmd') -WorkingDirectory $installDir -PassThru
    $null = $launched.Add($start)
  } else {
    $appDir = Join-Path $work 'Yunzai'
    $stage = Wait-For 'WinAppImg dependency prompt or Yunzai installer' 120 {
      $native = Get-Window '^安装$' '^run(ner)?$' | Select-Object -First 1
      if ($native) { return 'Yunzai' }
      $dep = Get-Window '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' | Select-Object -First 1
      if ($dep) { return 'Dependency' }
    }
    if ($stage -eq 'Dependency') {
      Press-DialogControl 'WinAppImg dependency install' 20 '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' '^(OK|确定)$' 1
    }
    Press-DialogControl 'WinAppImg confirm Yunzai installation' 180 '^安装$' '^run(ner)?$' '^(OK|确定)$' 1
    Press-DialogControl 'WinAppImg GitHub source choice' 30 '^安装$' '^run(ner)?$' '^GitHub$' 10
    # Let the packaged runner's default countdown start the real application.
  }

  $seconds = if ($Kind -eq 'sfx') { 180 } else { 660 }
  $status = Test-RunningNode $appDir $seconds
  $nodePid = $status.processId
  Assert-Install $appDir
  if ($Kind -eq 'win-appimg') {
    $mount = Wait-For 'WinAppImg DwarFS mount process' 10 {
      Get-CimInstance Win32_Process -Filter "Name='dwarfs.exe'" |
        Where-Object { $_.CommandLine -like "*$packagePath*" } |
        Select-Object -First 1
    }
    Write-Host "DwarFS mount PID $($mount.ProcessId)"
  }
  Write-Host "PASS ${Kind}: Node $($status.nodejsVersion), PID $nodePid, $appDir"
  if ($env:GITHUB_STEP_SUMMARY) {
    "PASS: $Kind installed and Node $($status.nodejsVersion) responded on /status." >> $env:GITHUB_STEP_SUMMARY
  }
} catch {
  Write-Host "=== Visible windows and controls ==="
  foreach ($window in $root.FindAll($children, $all)) {
    try {
      if (!$window.Current.Name) { continue }
      Write-Host "PID $($window.Current.ProcessId): $($window.Current.Name)"
      $window.FindAll($descendants, $all) | Select-Object -First 40 | ForEach-Object {
        if ($_.Current.Name) { Write-Host "  $($_.Current.ControlType.ProgrammaticName): $($_.Current.Name)" }
      }
    } catch { Write-Host "Window disappeared while logging" }
  }
  Get-CimInstance Win32_Process | Where-Object {
    $_.Name -match 'Yunzai|runner|^run\.exe|bash|node|redis|dwarfs|pacman|7z|git'
  } | Format-Table ProcessId, ParentProcessId, Name, CommandLine -AutoSize | Out-String -Width 500 | Write-Host
  throw
} finally {
  if ($nodePid) {
    try { Invoke-WebRequest 'http://127.0.0.1:2536/exit' -UseBasicParsing -TimeoutSec 5 | Out-Null } catch {}
  }
  foreach ($process in $launched) {
    if (!$process.HasExited) {
      try { & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Host } catch { Write-Warning "Cleanup: $_" }
    }
  }
}
 0
    $shortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'installed.lnk'
    if (!(Test-Path -LiteralPath $shortcut -PathType Leaf)) { throw 'SFX did not create a desktop shortcut' }
    if ((New-Object -ComObject WScript.Shell).CreateShortcut($shortcut).TargetPath -ne (Join-Path $installDir 'start.cmd')) {
      throw 'SFX shortcut has an unexpected target'
    }
    $start = Start-Process -FilePath (Join-Path $installDir 'start.cmd') -WorkingDirectory $installDir -PassThru
    $null = $launched.Add($start)
  } else {
    $appDir = Join-Path $work 'Yunzai'
    $stage = Wait-For 'WinAppImg dependency prompt or Yunzai installer' 120 {
      $native = Get-Window '^安装$' '^run(ner)?$' | Select-Object -First 1
      if ($native) { return 'Yunzai' }
      $dep = Get-Window '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' | Select-Object -First 1
      if ($dep) { return 'Dependency' }
    }
    if ($stage -eq 'Dependency') {
      Press-DialogControl 'WinAppImg dependency install' 20 '^(Install dependency|依赖安装提示)( - win-appimg .*)?$' '^Yunzai-.+\.win-appimg$' '^(OK|确定)$' 1
    }
    Press-DialogControl 'WinAppImg confirm Yunzai installation' 180 '^安装$' '^run(ner)?$' '^(OK|确定)$' 1
    Press-DialogControl 'WinAppImg GitHub source choice' 30 '^安装$' '^run(ner)?$' '^GitHub$' 10
    # Let the packaged runner's default countdown start the real application.
  }

  $seconds = if ($Kind -eq 'sfx') { 180 } else { 660 }
  $status = Test-RunningNode $appDir $seconds
  $nodePid = $status.processId
  Assert-Install $appDir
  if ($Kind -eq 'win-appimg') {
    $mount = Wait-For 'WinAppImg DwarFS mount process' 10 {
      Get-CimInstance Win32_Process -Filter "Name='dwarfs.exe'" |
        Where-Object { $_.CommandLine -like "*$packagePath*" } |
        Select-Object -First 1
    }
    Write-Host "DwarFS mount PID $($mount.ProcessId)"
  }
  Write-Host "PASS ${Kind}: Node $($status.nodejsVersion), PID $nodePid, $appDir"
  if ($env:GITHUB_STEP_SUMMARY) {
    "PASS: $Kind installed and Node $($status.nodejsVersion) responded on /status." >> $env:GITHUB_STEP_SUMMARY
  }
} catch {
  Write-Host "=== Visible windows and controls ==="
  foreach ($window in $root.FindAll($children, $all)) {
    try {
      if (!$window.Current.Name) { continue }
      Write-Host "PID $($window.Current.ProcessId): $($window.Current.Name)"
      $window.FindAll($descendants, $all) | Select-Object -First 40 | ForEach-Object {
        if ($_.Current.Name) { Write-Host "  $($_.Current.ControlType.ProgrammaticName): $($_.Current.Name)" }
      }
    } catch { Write-Host "Window disappeared while logging" }
  }
  Get-CimInstance Win32_Process | Where-Object {
    $_.Name -match 'Yunzai|runner|^run\.exe|bash|node|redis|dwarfs|pacman|7z|git'
  } | Format-Table ProcessId, ParentProcessId, Name, CommandLine -AutoSize | Out-String -Width 500 | Write-Host
  throw
} finally {
  if ($nodePid) {
    try { Invoke-WebRequest 'http://127.0.0.1:2536/exit' -UseBasicParsing -TimeoutSec 5 | Out-Null } catch {}
  }
  foreach ($process in $launched) {
    if (!$process.HasExited) {
      try { & taskkill.exe /PID $process.Id /T /F 2>&1 | Out-Host } catch { Write-Warning "Cleanup: $_" }
    }
  }
}
