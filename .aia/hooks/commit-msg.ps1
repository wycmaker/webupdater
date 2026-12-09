# commit-msg hook (PowerShell 5.1 / 7). Same rules + output as commit-msg.mjs; data in commit-msg.rules.json (next to this file).
# Usage: commit-msg.ps1 <message-file> | -Help. Exit 0 ok, 1 violation, 2 usage. ASCII-only output.
param([Parameter(Position = 0)][string]$MessageFile, [switch]$Help)
$ErrorActionPreference = 'Stop'
if ($Help -or $MessageFile -eq '--help') {
  Write-Output 'Usage: commit-msg.ps1 <message-file>'
  Write-Output 'Validates a commit message against commit-msg.rules.json. Exit 0 ok, 1 violation, 2 usage.'
  exit 0
}
if (-not $MessageFile) { [Console]::Error.WriteLine('commit-msg: message file required'); exit 2 }
try {
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  $rules = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'commit-msg.rules.json'), $utf8).TrimStart([char]0xFEFF) | ConvertFrom-Json
  $text = [System.IO.File]::ReadAllText($MessageFile, $utf8).TrimStart([char]0xFEFF)
} catch {
  [Console]::Error.WriteLine("commit-msg: cannot read input: $($_.Exception.Message)")
  exit 2
}
function Get-Cp([string]$s) { return $s.Length - [regex]::Matches($s, '[\uD800-\uDBFF][\uDC00-\uDFFF]').Count }

$lines = New-Object System.Collections.Generic.List[string]
foreach ($l in ($text -split "`r?`n")) { if (-not $l.StartsWith('#')) { $lines.Add($l) } }
while ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Trim() -eq '') { $lines.RemoveAt($lines.Count - 1) }
$header = ''
if ($lines.Count -gt 0) { $header = $lines[0] }
$out = New-Object System.Collections.Generic.List[string]
function Add-Fail([string]$id, [string]$detail) { $script:out.Add("commit-msg: ${id}: $detail") }

$skip = $false
foreach ($p in $rules.skipPatterns) { if ($header -cmatch $p) { $skip = $true } }
if (-not $skip) {
  $types = @($rules.types)
  $re = '^(' + ($types -join '|') + ')(\([A-Za-z0-9_\-./ ]+\))?: (\S.*)$'
  $m = [regex]::Match($header, $re)
  if (-not $m.Success) { Add-Fail 'title-format' ("title must be <type>(<scope>)?: <summary>, type one of " + ($types -join '|')) }
  else {
    $summary = $m.Groups[3].Value
    $len = Get-Cp $header
    if ($len -gt [int]$rules.maxHeader) { Add-Fail 'title-length' "title is $len chars; max $($rules.maxHeader)" }
    if ($rules.titleNoTrailingPeriod -and ($summary -match "[.\u3002]$")) { Add-Fail 'title-period' 'summary must not end with a period' }
    if ($rules.titleRequiresCjk) {
      $ok = $false
      foreach ($ch in $summary.ToCharArray()) {
        $c = [int]$ch
        foreach ($r in $rules.cjkRanges) {
          $ab = $r.Split('-')
          if ($c -ge [Convert]::ToInt32($ab[0], 16) -and $c -le [Convert]::ToInt32($ab[1], 16)) { $ok = $true }
        }
      }
      if (-not $ok) { Add-Fail 'title-cjk' 'summary must contain Traditional Chinese characters' }
    }
  }
  if ($rules.blankLineAfterTitle -and $lines.Count -gt 1 -and $lines[1].Trim() -ne '') { Add-Fail 'blank-line' 'title and body must be separated by a blank line' }
  for ($i = 2; $i -lt $lines.Count; $i++) {
    $n = Get-Cp $lines[$i]
    if ($n -gt [int]$rules.maxBodyLine) { Add-Fail 'body-length' "body line is $n chars; max $($rules.maxBodyLine)"; break }
  }
  $tre = '^' + $rules.trailer.name + ':\s*(.+?)\s*(?:<[^>]*>)?\s*$'
  foreach ($l in $lines) {
    $t = [regex]::Match($l, $tre, 'IgnoreCase')
    if ($t.Success -and ($t.Groups[1].Value.Trim() -cnotmatch $rules.trailer.allowedNamePattern)) {
      Add-Fail 'trailer-name' "$($rules.trailer.name) name must match $($rules.trailer.allowedNamePattern)"
    }
  }
  if ($rules.sessionTrailer) {
    $sre = '^' + $rules.sessionTrailer.name + ':\s*(.*?)\s*$'
    foreach ($l in $lines) {
      $x = [regex]::Match($l, $sre, 'IgnoreCase')
      if ($x.Success -and ($x.Groups[1].Value -cnotmatch $rules.sessionTrailer.pattern)) { Add-Fail 'trailer-session' "$($rules.sessionTrailer.name) must match $($rules.sessionTrailer.pattern)" }
    }
  }
}
if ($out.Count -gt 0) {
  [Console]::Error.WriteLine(($out -join "`n"))
  exit 1
}
exit 0
