<#
  restart-dsh.ps1 - stop and start DSH so a changed PATH takes effect.
  The executable is discovered at run time; no user name or drive is hard-coded. ASCII only.

  -DshExe PATH   override the discovery
  -ResolveOnly   print the discovered path and exit (no process is touched)
  -NoDetach      always run in this process, even when the caller lives inside DSH
  -Detach        run from a one-shot scheduled task, outside the DSH process tree

  Stop-Process takes down every process named "DeepSeek Harness". A caller that lives in
  that tree (the DSH tool runner) dies together with DSH, so the Start-Process further down
  is never reached and the caller looks like it restarted something it did not. When that
  case is detected the script re-launches itself from a one-shot scheduled task, which is
  not a child of DSH, and that copy performs stop, PATH rebuild and start in that order.
#>
[CmdletBinding()]
param(
  [string]$DshExe,
  [switch]$ResolveOnly,
  [switch]$Detach,
  [switch]$NoDetach
)
$ErrorActionPreference = 'Stop'
$TaskName = 'DshShellToolchainRestart'

function Resolve-DshExe {
  param([string]$Override)
  if ($Override) {
    if (Test-Path -LiteralPath $Override) { return $Override }
    throw ('DSH exe not found at -DshExe ' + $Override)
  }
  $p = Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue |
    Where-Object { try { $null -ne $_.Path } catch { $false } } | Select-Object -First 1
  if ($p) { return $p.Path }

  foreach ($k in @(
      'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
      'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
      'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    $e = Get-ItemProperty $k -ErrorAction SilentlyContinue |
      Where-Object { $_.DisplayName -like '*DeepSeek*' } | Select-Object -First 1
    if ($e) {
      $cand = $null
      if ($e.InstallLocation) { $cand = Join-Path $e.InstallLocation 'DeepSeek Harness.exe' }
      if ((-not $cand -or -not (Test-Path -LiteralPath $cand)) -and $e.DisplayIcon) {
        $cand = ($e.DisplayIcon -split ',')[0].Trim('"')
      }
      if ($cand -and (Test-Path -LiteralPath $cand)) { return $cand }
    }
  }

  foreach ($root in @($env:APPDATA, $env:ProgramData)) {
    $lnk = Join-Path $root 'Microsoft\Windows\Start Menu\Programs\DeepSeek Harness.lnk'
    if (Test-Path -LiteralPath $lnk) {
      $t = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk).TargetPath
      if ($t -and (Test-Path -LiteralPath $t)) { return $t }
    }
  }

  $def = Join-Path $env:LOCALAPPDATA 'Programs\DeepSeek Harness\DeepSeek Harness.exe'
  if (Test-Path -LiteralPath $def) { return $def }
  throw 'DSH exe not found (process, registry, shortcut, default path). Pass -DshExe <path>.'
}

# Walk the parent chain: an ancestor named like DSH means Stop-Process kills this caller too.
function Test-InsideDsh {
  $cur = $PID
  for ($i = 0; $i -lt 10; $i++) {
    $pr = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $cur) -ErrorAction SilentlyContinue
    if (-not $pr) { return $false }
    if ($pr.Name -like '*DeepSeek*') { return $true }
    $cur = $pr.ParentProcessId
    if (-not $cur -or [int]$cur -le 0) { return $false }
  }
  return $false
}

function Invoke-Detached([string]$Exe) {
  $self = $PSCommandPath
  if (-not $self) { $self = $MyInvocation.MyCommand.Path }
  if (-not $self) { throw 'cannot determine this script path for the detached copy' }
  $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $self + '" -Detach'
  if ($Exe) { $arg += ' -DshExe "' + $Exe + '"' }
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
  $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1)
  $principal = New-ScheduledTaskPrincipal -UserId ($env:USERDOMAIN + '\' + $env:USERNAME) -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null
  Start-ScheduledTask -TaskName $TaskName
}

$exe = Resolve-DshExe -Override $DshExe
Write-Host ('DSH exe: ' + $exe)
if ($ResolveOnly) { Write-Host 'resolve-only: nothing stopped, nothing started.'; exit 0 }

if (-not $Detach -and -not $NoDetach -and (Test-InsideDsh)) {
  Write-Host 'caller lives inside the DSH process tree: detaching first'
  try {
    Invoke-Detached -Exe $exe
    Write-Host 'restart delegated to a one-shot scheduled task'
    Write-Host 'the new DSH starts in a few seconds; after reconnecting verify with: bash -c "echo $BASH_VERSION"'
    exit 0
  } catch {
    Write-Host ('detach failed: ' + $_.Exception.Message)
    Write-Host 'falling back to an in-process restart; this caller dies with DSH and will not see it finish'
  }
}

$p = Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue
if ($p) {
  Write-Host ('stopping ' + $p.Count + ' process(es)')
  $p | Stop-Process -Force
  Start-Sleep -Seconds 4
}
# The child inherits this process block, not the registry. Rebuild machine+user PATH here so
# the started DSH sees what was written after this shell started. -UseNewEnvironment is not
# used: it wipes the rest of the block (PSModulePath, TEMP) and the child fails to start.
$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$freshPath = (@($machinePath, $userPath) | Where-Object { $_ }) -join ';'
if ($freshPath) {
  $env:Path = $freshPath
  Write-Host ('PATH refreshed for the child: ' + ($freshPath.Length) + ' chars')
  # Which bash the child will resolve, using the same provider-agnostic rule the installer
  # uses: the first PATH directory that actually holds bash.exe. Git's bin, niubash's
  # winuxcmd\usr\bin and a user install all qualify.
  $bashDir = $null
  foreach ($d in @($freshPath -split ';' | Where-Object { $_ -ne '' })) {
    if (Test-Path -LiteralPath (Join-Path $d 'bash.exe')) { $bashDir = $d; break }
  }
  if ($bashDir) { Write-Host ('first bash on the refreshed PATH: ' + $bashDir) }
  else { Write-Host 'warning: no bash.exe on the refreshed PATH' }
  $pwshDir = $null
  foreach ($d in @($freshPath -split ';' | Where-Object { $_ -ne '' })) {
    if (Test-Path -LiteralPath (Join-Path $d 'pwsh.exe')) { $pwshDir = $d; break }
  }
  if ($pwshDir) { Write-Host ('first pwsh on the refreshed PATH: ' + $pwshDir) }
  else { Write-Host 'warning: no pwsh.exe on the refreshed PATH' }
}
Start-Process -FilePath $exe

$deadline = (Get-Date).AddSeconds(30)
$np = $null
do {
  Start-Sleep -Seconds 2
  $np = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue) | Select-Object -First 1
} while (-not $np -and (Get-Date) -lt $deadline)
if ($np) { Write-Host ('started pid=' + $np.Id + ' at ' + $np.StartTime.ToString('HH:mm:ss')) }
else { Write-Host 'warning: no DSH process appeared within 30 seconds' }

if ($Detach) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }
