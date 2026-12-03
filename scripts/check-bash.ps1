#Requires -Version 5.1
<#
.SYNOPSIS
  Verify that DSH will actually run the bash it is supposed to run.

.DESCRIPTION
  Resolves bash exactly as DSH does (cwd first, then PATH order, taking the first
  existing bash.com/bash.exe), then checks identity, provenance and shadows.
  Exit code 0 = all checks passed, 1 = at least one failed.

.PARAMETER Cwd
  Working directory of the bash command to simulate. Defaults to the current directory.

.PARAMETER Root
  Install root that owns the trusted bash trees. Defaults to %LOCALAPPDATA%\dsh-tools.

.PARAMETER StateDir
  Where the sha256 baseline is kept. Defaults to %LOCALAPPDATA%\dsh-windows-shell.

.PARAMETER Accept
  Write or refresh the sha256 baseline instead of comparing against it.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\check-bash.ps1
#>
[CmdletBinding()]
param(
  [string]$Cwd,
  [string]$Root,
  [string]$StateDir,
  [switch]$Accept,
  [switch]$Json
)

$ErrorActionPreference = 'Continue'
if (-not $Cwd) { $Cwd = (Get-Location).Path }
if (-not $Root) { $Root = Join-Path $env:LOCALAPPDATA 'dsh-tools' }
if (-not $StateDir) { $StateDir = Join-Path $env:LOCALAPPDATA 'dsh-windows-shell' }

$results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$name, [bool]$ok, [string]$detail) {
  $results.Add([pscustomobject]@{ Check = $name; Ok = $ok; Detail = $detail })
}

function Test-PE([string]$path) {
  try {
    $fs = [System.IO.File]::OpenRead($path)
    try {
      $b = New-Object byte[] 2
      $fs.Read($b, 0, 2) | Out-Null
      return ($b[0] -eq 0x4D -and $b[1] -eq 0x5A)
    } finally { $fs.Close() }
  } catch { return $false }
}

function Get-GitRoots {
  $roots = New-Object System.Collections.Generic.List[string]
  foreach ($k in @('HKLM:\SOFTWARE\GitForWindows', 'HKLM:\SOFTWARE\WOW6432Node\GitForWindows')) {
    if (Test-Path -LiteralPath $k) {
      $ip = (Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue).InstallPath
      if ($ip) { $roots.Add($ip) }
    }
  }
  $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
  foreach ($c in @("$env:ProgramFiles\Git", "$env:LOCALAPPDATA\Programs\Git")) { if ($c) { $roots.Add($c) } }
  if ($pf86) { $roots.Add((Join-Path $pf86 'Git')) }
  return $roots
}

# --- 1. resolve exactly like DSH: cwd first, then PATH order -----------------
$pathValue = ($env:PATH | Out-String).Trim()
$dirs = @($Cwd) + @(($pathValue -split ';') | Where-Object { $_ -ne '' })
$hit = $null
$hitDir = $null
$scanned = New-Object System.Collections.Generic.List[string]
foreach ($d in $dirs) {
  foreach ($n in @('bash.com', 'bash.exe')) {
    $p = Join-Path $d $n
    if (Test-Path -LiteralPath $p) { $hit = $p; $hitDir = $d; break }
  }
  if ($hit) { break }
  $scanned.Add($d)
}

if (-not $hit) {
  Add-Result 'resolve' $false 'no bash.com/bash.exe found in cwd or PATH'
} else {
  Add-Result 'resolve' $true $hit
}

if ($hit) {
  # --- 2. whitelist -------------------------------------------------------
  $lp = $hit.ToLower()
  $kind = ''
  $rootLp = $Root.ToLower().TrimEnd('\')
  if ($rootLp -and $lp.StartsWith($rootLp + '\niubash-')) { $kind = 'niubash' }
  if (-not $kind) {
    foreach ($g in (Get-GitRoots)) {
      if ($g -and $lp.StartsWith($g.ToLower())) { $kind = 'git'; break }
    }
  }
  $isSystem = ($lp -like '*\windows\system32\*') -or ($lp -like '*\windowsapps\*')
  if ($kind) {
    Add-Result 'whitelist' $true ("in trusted tree: " + $kind)
  } elseif ($isSystem) {
    Add-Result 'whitelist' $false 'resolved to System32/WindowsApps - shadowed by the WSL shim'
  } else {
    Add-Result 'whitelist' $false ('not in a trusted tree: ' + $hit)
  }

  # --- 3. PE header -------------------------------------------------------
  $isPe = Test-PE $hit
  Add-Result 'pe' $isPe $(if ($isPe) { 'MZ ok' } else { 'not a Windows executable' })

  # --- 4. sha256 against the baseline -------------------------------------
  $sha = (Get-FileHash -LiteralPath $hit -Algorithm SHA256).Hash
  if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Force -Path $StateDir | Out-Null }
  $baselinePath = Join-Path $StateDir 'bash-baseline.json'
  $baseline = $null
  if (Test-Path -LiteralPath $baselinePath) {
    try { $baseline = Get-Content -LiteralPath $baselinePath -Raw | ConvertFrom-Json } catch { $baseline = $null }
  }
  if ($Accept -or -not $baseline -or -not $baseline.sha256) {
    [pscustomobject]@{ path = $hit; sha256 = $sha; accepted = (Get-Date).ToString('s') } |
      ConvertTo-Json | Set-Content -LiteralPath $baselinePath -Encoding ASCII
    Add-Result 'sha256' $true ('baseline recorded: ' + $sha.Substring(0, 12))
  } elseif ($baseline.sha256 -eq $sha) {
    Add-Result 'sha256' $true ('matches baseline: ' + $sha.Substring(0, 12))
  } else {
    Add-Result 'sha256' $false ('baseline ' + ([string]$baseline.sha256).Substring(0, 12) + ' != current ' + $sha.Substring(0, 12))
  }

  # --- 5. runs in place ---------------------------------------------------
  $out = @(& $hit -c 'echo $BASH_VERSION; uname -s' 2>&1)
  $code = $LASTEXITCODE
  $text = (@($out) | ForEach-Object { [string]$_ }) -join ' | '
  $runsOk = ($code -eq 0 -and $text.Trim().Length -gt 0)
  Add-Result 'runs-in-place' $runsOk ("exit=" + $code + " out=" + $text)

  # --- 6. behavior fingerprint -------------------------------------------
  $fp = ''
  if ($runsOk) {
    $ver = [string]($out[0])
    $ker = if ($out.Count -ge 2) { [string]($out[1]) } else { '' }
    if ($ker -match '^MSYS' -and $kind -eq 'niubash') { $fp = 'MSYS ok' }
    elseif ($ker -match '^MINGW' -and $kind -eq 'git') { $fp = 'MINGW ok' }
    else { $fp = 'unexpected: ' + $ker }
  }
  Add-Result 'fingerprint' ($fp -like '*ok') $fp

  # --- 7. process provenance ---------------------------------------------
  $provOk = $false
  $provDetail = ''
  $job = $null
  try {
    $job = Start-Job -ScriptBlock { param($b) & $b -c 'sleep 4' } -ArgumentList $hit
    Start-Sleep -Milliseconds 1500
    $same = @(Get-CimInstance Win32_Process -Filter "Name='bash.exe'" -ErrorAction SilentlyContinue |
      Where-Object { $_.ExecutablePath -and ($_.ExecutablePath.ToLower() -eq $hit.ToLower()) })
    if ($same.Count -ge 1) {
      $provOk = $true
      $provDetail = 'running exe: ' + $same[0].ExecutablePath + ' (pid ' + $same[0].ProcessId + ')'
    } else {
      $all = @(Get-CimInstance Win32_Process -Filter "Name='bash.exe'" -ErrorAction SilentlyContinue)
      $provDetail = 'no bash.exe with the resolved image is running (' + $all.Count + ' bash.exe seen)'
    }
  } catch {
    $provDetail = 'provenance probe failed: ' + $_.Exception.Message
  } finally {
    if ($job) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue }
  }
  Add-Result 'provenance' $provOk $provDetail

  # --- 8. shadows before the winner ---------------------------------------
  $shadows = New-Object System.Collections.Generic.List[string]
  foreach ($d in $scanned) {
    foreach ($n in @('bash.com', 'bash.exe')) {
      $p = Join-Path $d $n
      if (Test-Path -LiteralPath $p) { $shadows.Add($p) }
    }
  }
  if ($shadows.Count -eq 0) {
    Add-Result 'shadow' $true 'no shadow before the winner'
  } else {
    Add-Result 'shadow' $false (($shadows -join '; '))
  }
}

$failed = @($results | Where-Object { -not $_.Ok })
if ($Json) {
  [pscustomobject]@{ cwd = $Cwd; resolved = $hit; checks = $results; ok = ($failed.Count -eq 0) } |
    ConvertTo-Json -Depth 6
} else {
  Write-Output ('cwd      : ' + $Cwd)
  Write-Output ('root     : ' + $Root)
  Write-Output ('resolved : ' + $(if ($hit) { $hit } else { '(none)' }))
  Write-Output ''
  $results | ForEach-Object { Write-Output (('{0,-14} {1,-5} {2}' -f $_.Check, $(if ($_.Ok) { 'PASS' } else { 'FAIL' }), $_.Detail)) }
  Write-Output ''
  if ($failed.Count -eq 0) { Write-Output 'RESULT: PASS' } else { Write-Output ('RESULT: FAIL (' + $failed.Count + ' check(s))') }
}
if ($failed.Count -eq 0) { exit 0 } else { exit 1 }
