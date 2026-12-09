# Shared helpers for verify-dotnet.ps1 (self-contained: .aia cannot depend on root tools/lib). PS 5.1 + 7, ASCII only.

function Write-Say([string]$Message) { [Console]::Error.WriteLine($Message) }
function Write-Step([string]$Message) { [Console]::Error.WriteLine("=== $Message ===") }
function Stop-Tool([string]$Message, [int]$Code = 2) { [Console]::Error.WriteLine("verify-dotnet: $Message"); exit $Code }

# Runs git in $Root; returns @{ Code; Out } (stdout as one string, stderr dropped).
function Invoke-AiaGit([string]$Root, [string[]]$GitArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $Root @GitArgs 2>$null
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Out = ($out -join "`n") }
}

# Same result as git but NUL separated output kept intact.
function Invoke-AiaGitZ([string]$Root, [string[]]$GitArgs) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $quoted = foreach ($a in (@('-C', $Root) + $GitArgs)) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }
    $psi.Arguments = ($quoted -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $out }
}

# git diff --name-status -M -z  ->  list of @{ Status; Path; OldPath }
function ConvertFrom-NameStatusZ([string]$Text) {
    $t = $Text -split "`0"
    $res = New-Object System.Collections.Generic.List[object]
    $i = 0
    while ($i -lt $t.Count) {
        $st = $t[$i]
        if (-not $st) { $i++; continue }
        if ($st -match '^[RC]') { $res.Add([pscustomobject]@{ Status = $st.Substring(0, 1); OldPath = $t[$i + 1]; Path = $t[$i + 2] }); $i += 3 }
        else { $res.Add([pscustomobject]@{ Status = $st.Substring(0, 1); OldPath = $null; Path = $t[$i + 1] }); $i += 2 }
    }
    return , @($res.ToArray())
}

# $null = could not be determined (no base or git error). Mode: staged | fix | other (base...HEAD).
function Get-ChangedEntries([string]$Root, [string]$Mode, [string]$BaseRef) {
    if ($Mode -eq 'staged') { $a = @('diff', '--cached', '--name-status', '-M', '-z') }
    elseif ($Mode -eq 'fix') { $a = @('diff', '--name-status', '-M', '-z', $BaseRef) }
    else { $a = @('diff', '--name-status', '-M', '-z', "$BaseRef...HEAD") }
    $r = Invoke-AiaGitZ $Root $a
    if ($r.Code -ne 0) { return $null }
    return , (ConvertFrom-NameStatusZ $r.Out)
}

function Resolve-AiaBase([string]$Root, [string]$Explicit) {
    if ($Explicit) { return $Explicit }
    if ($env:AIA_BASE) { return $env:AIA_BASE }
    $r = Invoke-AiaGit $Root @('merge-base', 'origin/main', 'HEAD')
    if ($r.Code -eq 0 -and $r.Out.Trim()) { return $r.Out.Trim() }
    return $null
}

function Get-AiaHeavyRoot {
    $cands = @()
    if ($env:AIA_ROOT) { $cands += $env:AIA_ROOT }
    else {
        $home1 = $env:AIA_HOME
        if (-not $home1) { $home1 = $HOME }
        $f = Join-Path $home1 '.config/aia/root'
        if (Test-Path -LiteralPath $f -PathType Leaf) { $cands += ([IO.File]::ReadAllLines($f) | Select-Object -First 1) }
    }
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath (Join-Path $c 'tools/heavy-lock.cjs') -PathType Leaf)) { return $c }
    }
    return $null
}

# Command object: @{ Cmd; Args; Heavy }. Returns the display line (heavy wrapping applied by Invoke-AiaCommand).
function New-AiaCommand([string]$Cmd, [string[]]$CmdArgs, [bool]$Heavy = $false, [string]$WorkDir = '') {
    return [pscustomobject]@{ Cmd = $Cmd; Args = @($CmdArgs); Heavy = $Heavy; WorkDir = $WorkDir }
}

function Get-AiaCommandLine($c, $HeavyRoot, [int]$Wait, [string]$Name) {
    $cmd = $c.Cmd
    $a = @($c.Args)
    if ($c.Heavy -and $HeavyRoot -and (Get-Command node -ErrorAction SilentlyContinue)) {
        $a = @((Join-Path $HeavyRoot 'tools/heavy-lock.cjs'), 'run', '--name', $Name, '--kind', 'heavy', '--wait-sec', "$Wait", '--', $c.Cmd) + $a
        $cmd = 'node'
    }
    return [pscustomobject]@{ Cmd = $cmd; Args = $a }
}

function Invoke-AiaCommand($c, $HeavyRoot, [int]$Wait, [string]$Name, [string]$Root) {
    $w = Get-AiaCommandLine $c $HeavyRoot $Wait $Name
    Write-Say ("> " + $w.Cmd + ' ' + ($w.Args -join ' '))
    $dir = $Root
    if ($c.WorkDir) { $dir = $c.WorkDir }
    Push-Location -LiteralPath $dir
    try {
        $global:LASTEXITCODE = 0
        # output goes to the host: the function must return only the exit code (stdout lines would make "$code -ne 0" true)
        & $w.Cmd @($w.Args) | Out-Host
        return [int]$LASTEXITCODE
    } finally { Pop-Location }
}

# True when changed-only steps must run in full: unknown diff, delete/rename, a config-ish file, or too many files.
function Test-NeedsFullRun($Entries, $Patterns, [int]$Threshold) {
    if ($null -eq $Entries) { return $true }
    foreach ($e in $Entries) {
        if ($e.Status -eq 'D' -or $e.Status -eq 'R') { return $true }
        foreach ($p in $Patterns) { if ($e.Path -cmatch $p) { return $true } }
    }
    return ($Entries.Count -gt $Threshold)
}
