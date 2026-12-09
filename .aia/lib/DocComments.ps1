# Doc-comment gate (port of build/check-doc-comments.ps1 as function Invoke-DocCommentsStep). PS 5.1 + 7, no node.
# This file keeps its UTF-8 BOM: placeholder words are Chinese. Project dirs come from config docComments.projectDirs;
# exceptions[step=doc-comments] (file + reason) drop findings of that file.
# 占位字：英文記號包含即失敗（大小寫不分）；中文占位字只在整段（去掉結尾標點後）相等時失敗，避免誤傷「待補件」之類正文
$PlaceholderRx = New-Object Text.RegularExpressions.Regex('(?i)(?<![\w\-./])(TODO|FIXME|XXX|N/A)(?![\w\-./])')
$ExactPlaceholders = @('說明', '回傳值', '結果', '參數', '待補', '待填', '暫無', '無說明', '同上', '...', '…')

$BoilerRx = New-Object Text.RegularExpressions.Regex('(?i)^(gets?|sets?|returns?|represents?|initiali[sz]es?|the)\b|gets or sets|gets the|initiali[sz]es a new instance')
$EmptyRxs = @(
    (New-Object Text.RegularExpressions.Regex('<(summary|returns|remarks|typeparam)>\s*</\1>')),
    (New-Object Text.RegularExpressions.Regex('<(summary|returns|remarks)\s*/>')),
    (New-Object Text.RegularExpressions.Regex('<(param|typeparam)\s+name="[^"]*"\s*/>')),
    (New-Object Text.RegularExpressions.Regex('<(param|typeparam)\s+name="[^"]*">\s*</\1>'))
)
$SummaryRx = New-Object Text.RegularExpressions.Regex('<summary>([\s\S]*?)</summary>')
$ReturnsRx = New-Object Text.RegularExpressions.Regex('<returns>([\s\S]*?)</returns>')
$ParamRx = New-Object Text.RegularExpressions.Regex('<param\s+name="([^"]*)">([\s\S]*?)</param>')
$TypeParamRx = New-Object Text.RegularExpressions.Regex('<typeparam\s+name="([^"]*)">([\s\S]*?)</typeparam>')
$DeclIdentRx = New-Object Text.RegularExpressions.Regex('([\p{L}_][\p{L}\p{Nd}_]*)(?:<[^>]*>)?\s*(?:\(|\{|;|=|:|,|$)')
$HunkRx = New-Object Text.RegularExpressions.Regex('^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@')

function Add-Finding([string]$where, [string]$rule, [string]$text) {
    $script:DocFindings.Add("${where}: ${rule}: $text")
}

function Invoke-DocGit([string[]]$GitArgs) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $quoted = foreach ($a in $GitArgs) { if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a } }
    $psi.Arguments = ($quoted -join ' ')
    $psi.WorkingDirectory = $script:DocRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $null = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ Code = $p.ExitCode; Out = $out }
}

function Get-Lines([string]$text) {
    $lines = [string[]]@($text -split "\r?\n")
    if ($lines.Count -gt 0) { $lines[0] = $lines[0].TrimStart([char]0xFEFF) }
    return , $lines
}

function Get-WorkingLines([string]$repoPath) {
    $full = Join-Path $script:DocRoot ($repoPath -replace '/', '\')
    return , (Get-Lines ([IO.File]::ReadAllText($full, (New-Object Text.UTF8Encoding($false)))))
}

function Get-BaseLines([string]$repoPath) {
    $r = Invoke-DocGit @('show', "${script:BaseCommit}:$repoPath")
    if ($r.Code -ne 0) { return , ([string[]]@()) }
    return , (Get-Lines $r.Out)
}

function Read-Diff([string]$text) {
    $entries = New-Object System.Collections.Generic.List[object]
    $cur = $null
    $oldNo = 0; $newNo = 0; $oldRem = 0; $newRem = 0
    foreach ($raw in ($text -split "`n")) {
        $line = $raw.TrimEnd("`r")
        if ($oldRem -gt 0 -or $newRem -gt 0) {
            if ($line.StartsWith('+')) { $cur.Added.Add($newNo); $newNo++; $newRem-- }
            elseif ($line.StartsWith('-')) { $cur.Removed.Add(@($oldNo, $line.Substring(1))); $oldNo++; $oldRem-- }
            elseif ($line.StartsWith('\')) { }
            else { $oldRem = 0; $newRem = 0 }
            continue
        }
        if ($line.StartsWith('diff --git ')) {
            $cur = [pscustomobject]@{
                Path = $null; OldPath = $null
                Added = (New-Object System.Collections.Generic.List[int])
                Removed = (New-Object System.Collections.Generic.List[object])
            }
            $entries.Add($cur)
            continue
        }
        if ($null -eq $cur) { continue }
        # 純改名（無 ---／+++ 與區段）只有 rename from／rename to
        if ($line.StartsWith('rename from ')) { $cur.OldPath = $line.Substring(12); continue }
        if ($line.StartsWith('rename to ')) { $cur.Path = $line.Substring(10); continue }
        if ($line.StartsWith('--- ')) {
            $p = $line.Substring(4).TrimEnd("`t")
            if ($p -eq '/dev/null') { $cur.OldPath = $null } else { $cur.OldPath = $p.Substring(2) }
            continue
        }
        if ($line.StartsWith('+++ ')) {
            $p = $line.Substring(4).TrimEnd("`t")
            if ($p -eq '/dev/null') { $cur.Path = $null } else { $cur.Path = $p.Substring(2) }
            continue
        }
        if ($HunkRx.IsMatch($line)) {
            $m = $HunkRx.Match($line)
            $oldNo = [int]$m.Groups[1].Value
            $oldRem = 1; if ($m.Groups[2].Value -ne '') { $oldRem = [int]$m.Groups[2].Value }
            $newNo = [int]$m.Groups[3].Value
            $newRem = 1; if ($m.Groups[4].Value -ne '') { $newRem = [int]$m.Groups[4].Value }
        }
    }
    foreach ($e in $entries) { if ($null -eq $e.Path) { $e.Path = $e.OldPath } }
    return , $entries
}

function Get-DocBlocks([string[]]$lines) {
    $blocks = New-Object System.Collections.Generic.List[object]
    $i = 0
    while ($i -lt $lines.Count) {
        if (-not $lines[$i].Trim().StartsWith('///')) { $i++; continue }
        $start = $i
        $content = New-Object System.Collections.Generic.List[string]
        $nums = New-Object System.Collections.Generic.List[int]
        while ($i -lt $lines.Count -and $lines[$i].Trim().StartsWith('///')) {
            $content.Add($lines[$i].Trim().Substring(3).Trim())
            $nums.Add($i + 1)
            $i++
        }
        $k = $i
        while ($k -lt $lines.Count -and ($lines[$k].Trim() -eq '' -or $lines[$k].Trim().StartsWith('['))) { $k++ }
        $decl = ''
        if ($k -lt $lines.Count) { $decl = $lines[$k].Trim() }
        $blocks.Add([pscustomobject]@{
            Start = $start + 1
            Lines = $nums
            Text = ($content -join "`n")
            Decl = $decl
        })
    }
    return , $blocks
}

function Get-DeclIdent([string]$decl) {
    $m = $DeclIdentRx.Match($decl)
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-Key([string]$s) {
    return ([regex]::Replace($s, '[^\p{L}\p{Nd}]', '')).ToLowerInvariant()
}

function Test-DocText($where, [string]$kind, [string]$raw, [string]$ident, [string]$paramName) {
    $n = ([regex]::Replace($raw, '\s+', ' ')).Trim()
    if ($n -eq '') { return }
    if (($kind -eq 'returns' -or $kind -eq 'param') -and ([regex]::Matches($n, '[㐀-鿿]')).Count -lt 2) {
        Add-Finding $where 'short-text' "<$kind> text has fewer than 2 Chinese characters: $n"
    }
    $bare = $n.TrimEnd([char[]]@('。', '.', '，', ',', '；', ';', '：', ':', ' '))
    if (($ExactPlaceholders -contains $bare) -or ($ExactPlaceholders -contains $n)) { Add-Finding $where 'placeholder' "<$kind> text is a placeholder: $n" }
    $mk = $PlaceholderRx.Match($n)
    if ($mk.Success) { Add-Finding $where 'placeholder' "<$kind> contains placeholder '$($mk.Value)': $n" }
    if ($BoilerRx.IsMatch($n)) { Add-Finding $where 'boilerplate' "<$kind> English boilerplate: $n" }
    $key = Get-Key $n
    if ($kind -eq 'summary' -and $key -ne '' -and $n -notmatch '[㐀-鿿]') {
        Add-Finding $where 'no-cjk-summary' "<summary> has no Chinese text: $n"
    }
    $nameKey = ''
    if ($kind -eq 'summary') { $nameKey = Get-Key $ident }
    if ($kind -eq 'param') { $nameKey = Get-Key $paramName }
    if ($nameKey -ne '' -and $key -ne '') {
        $rx = '^(取得或設定|取得|設定|獲取|gets?orsets?|gets?|sets?)?' + [regex]::Escape($nameKey) + '$'
        if ($key -match $rx) { Add-Finding $where 'name-copy' "<$kind> only repeats the name: $n" }
    }
}

function Test-DocBlocks([string]$path, [string[]]$lines, $addedSet) {
    foreach ($b in (Get-DocBlocks $lines)) {
        if ($null -ne $addedSet) {
            $touched = $false
            foreach ($ln in $b.Lines) { if ($addedSet.Contains($ln)) { $touched = $true; break } }
            if (-not $touched) { continue }
        }
        $where = "${path}($($b.Start))"
        $t = $b.Text
        if (-not ($t.Contains('<summary') -or $t.Contains('<inheritdoc'))) {
            Add-Finding $where 'no-summary' 'doc comment block has no <summary> and no <inheritdoc/>'
        }
        foreach ($rx in $EmptyRxs) {
            if ($rx.IsMatch($t)) { Add-Finding $where 'empty-tag' 'empty or self-closing documentation tag' }
        }
        $ident = Get-DeclIdent $b.Decl
        $hasInherit = $t.Contains('<inheritdoc')
        foreach ($m in $SummaryRx.Matches($t)) {
            if ($hasInherit) { continue }
            Test-DocText $where 'summary' $m.Groups[1].Value $ident ''
        }
        foreach ($m in $ReturnsRx.Matches($t)) { Test-DocText $where 'returns' $m.Groups[1].Value '' '' }
        foreach ($m in $ParamRx.Matches($t)) { Test-DocText $where 'param' $m.Groups[2].Value '' $m.Groups[1].Value }
        foreach ($m in $TypeParamRx.Matches($t)) { Test-DocText $where 'typeparam' $m.Groups[2].Value '' '' }
    }
}

# 改名鍵（F1）：只有「原文不同、且只差 backend 根名段大小寫」的行才算改名對應行。
# 字串常值內的文字不轉換（大小寫改變即不配對）；程式碼只轉換限定名稱（後接 .段）與 using／namespace 行的根名；
# 註解與非 C# 文字（csproj、slnx、ps1 等）轉換所有根名；相對參照只接受小寫 core／data／integration 後接大寫段（不分大小寫不成立）。
$RootNameRx = New-Object Text.RegularExpressions.Regex('(?i)(?<![\w.])backend(?:\.(?:core|data|integration|testkit|tests))*(?!\w)')
$RelativeRootRx = New-Object Text.RegularExpressions.Regex('(?<![\w.])(?:[Cc]ore|[Dd]ata|[Ii]ntegration)(?=\.[A-Z])')
# C# 字串常值（一般、逐字、內插）、字元常值與 // 註解（含 ///）；其餘為程式碼
$LiteralOrCommentRx = New-Object Text.RegularExpressions.Regex('@"(?:[^"]|"")*"|"(?:\\.|[^"\\])*"|''(?:\\.|[^''\\])*''|//.*$')

# 把文字中的根名段轉小寫；onlyQualifiedOrUsing=true 時只轉「後接 .」或 using／namespace 行上的根名。
function Convert-RootName([string]$text, [bool]$onlyQualifiedOrUsing, [bool]$usingLine) {
    $sb = New-Object Text.StringBuilder
    $pos = 0
    foreach ($m in $RootNameRx.Matches($text)) {
        $after = $m.Index + $m.Length
        $keep = (-not $onlyQualifiedOrUsing) -or $usingLine -or ($after -lt $text.Length -and $text[$after] -eq '.')
        [void]$sb.Append($text.Substring($pos, $m.Index - $pos))
        if ($keep) { [void]$sb.Append($m.Value.ToLowerInvariant()) } else { [void]$sb.Append($m.Value) }
        $pos = $after
    }
    [void]$sb.Append($text.Substring($pos))
    $out = $sb.ToString()
    if (-not $onlyQualifiedOrUsing) { return $out }
    $sb2 = New-Object Text.StringBuilder
    $pos = 0
    foreach ($m in $RelativeRootRx.Matches($out)) {
        [void]$sb2.Append($out.Substring($pos, $m.Index - $pos))
        [void]$sb2.Append($m.Value.ToLowerInvariant())
        $pos = $m.Index + $m.Length
    }
    [void]$sb2.Append($out.Substring($pos))
    return $sb2.ToString()
}

function Test-UsingLine([string]$text) {
    return ($text -match '^\s*(global\s+)?(using|namespace)\s')
}

# 改名鍵：C# 程式碼與註解中的根名段轉小寫，字串常值原文保留；非 C# 檔整行視為名稱文字。
function ConvertTo-RenameKey([string]$line, [string]$path) {
    if (-not $path.EndsWith('.cs')) { return (Convert-RootName $line $false $false) }
    $usingLine = Test-UsingLine $line
    $sb = New-Object Text.StringBuilder
    $pos = 0
    foreach ($m in $LiteralOrCommentRx.Matches($line)) {
        [void]$sb.Append((Convert-RootName $line.Substring($pos, $m.Index - $pos) $true $usingLine))
        if ($m.Value.StartsWith('//')) { [void]$sb.Append((Convert-RootName $m.Value $false $false)) }
        else { [void]$sb.Append($m.Value) }
        $pos = $m.Index + $m.Length
    }
    [void]$sb.Append((Convert-RootName $line.Substring($pos) $true $usingLine))
    return $sb.ToString()
}

# 已移除行（非空白；doc=true 取 /// 行，doc=false 取其他行）依鍵分組；每筆記錄原文與是否已配對。
function New-RenamePool($entry, [bool]$doc) {
    $pool = New-Object 'System.Collections.Generic.Dictionary[string,System.Collections.Generic.List[object]]' ([StringComparer]::Ordinal)
    foreach ($r in $entry.Removed) {
        $t = ([string]$r[1]).Trim()
        if ($t -eq '' -or ($t.StartsWith('///') -ne $doc)) { continue }
        $k = ConvertTo-RenameKey $t $entry.Path
        if (-not $pool.ContainsKey($k)) { $pool[$k] = New-Object System.Collections.Generic.List[object] }
        $pool[$k].Add([pscustomobject]@{ No = [int]$r[0]; Raw = $t; Used = $false })
    }
    return , $pool
}

# 配對一個新增行：同鍵且原文不同才配對；相同原文只有 using 行允許（SA1210 重排）。
function Use-RenamePool($pool, [string]$key, [string]$raw, [bool]$allowIdentical) {
    if (-not $pool.ContainsKey($key)) { return $false }
    foreach ($o in $pool[$key]) {
        if ($o.Used) { continue }
        if ($o.Raw -cne $raw -or $allowIdentical) { $o.Used = $true; return $true }
    }
    return $false
}

# "." as project dir = the repo root (csproj at the root): every path is in scope except bin/obj/.git segments and excludeDirs.
function Test-RootExcluded([string]$path) {
    $segs = $path -split '/'
    foreach ($s in $segs) { if ($s -ieq 'bin' -or $s -ieq 'obj' -or $s -ieq '.git') { return $true } }
    foreach ($x in $script:DocExcludeDirs) {
        $n = ([string]$x).Trim('/', '\') -replace '\\', '/'
        if ($n -and ($path.StartsWith("$n/", [StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    return $false
}
function Test-InScope([string]$path) {
    foreach ($d in $script:DocProjectDirs) {
        if ($d -eq '.') { if (-not (Test-RootExcluded $path)) { return $true } }
        elseif ($path.StartsWith("$d/", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-DocsOnly($entry, [string[]]$newLines) {
    # 新增行先配對已移除行；沒有配對的新增行與沒有被配對的已移除行都是發現
    $pool = New-RenamePool $entry $false
    # 明確核准的字串改名（-StringRenames 檔，逐行精確比對，見檔頭）：舊行與新行各配對一次
    $consumedAdded = New-Object System.Collections.Generic.HashSet[int]
    foreach ($ap in $script:StringRenamePairs) {
        if ($ap.File -cne $entry.Path) { continue }
        $rem = $null
        foreach ($k in $pool.Keys) {
            foreach ($o in $pool[$k]) { if (-not $o.Used -and $o.Raw -ceq $ap.Old) { $rem = $o; break } }
            if ($null -ne $rem) { break }
        }
        if ($null -eq $rem) { continue }
        $addNo = 0
        foreach ($n in $entry.Added) {
            if (-not $consumedAdded.Contains($n) -and $newLines[$n - 1].Trim() -ceq $ap.New) { $addNo = $n; break }
        }
        if ($addNo -eq 0) { continue }
        $rem.Used = $true
        [void]$consumedAdded.Add($addNo)
        $script:ApprovedStringLines += 1
    }
    foreach ($n in $entry.Added) {
        $text = $newLines[$n - 1].Trim()
        if ($consumedAdded.Contains($n)) { continue }
        if ($text.StartsWith('///')) { continue }
        if ($text -eq '') { continue }
        if (Use-RenamePool $pool (ConvertTo-RenameKey $text $entry.Path) $text (Test-UsingLine $text)) { continue }
        Add-Finding "$($entry.Path)($n)" 'docs-only' "non-doc line added: $text"
    }
    foreach ($k in $pool.Keys) {
        foreach ($o in $pool[$k]) {
            if (-not $o.Used) { Add-Finding "$($entry.Path)($($o.No))" 'docs-only' "non-doc line removed: $($o.Raw)" }
        }
    }
}

function Get-ProjectFiles([string[]]$patterns) {
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($d in $script:DocProjectDirs) {
        $dir = Join-Path $script:DocRoot $d
        foreach ($pat in $patterns) {
            foreach ($f in (Get-ChildItem -LiteralPath $dir -Recurse -File -Filter $pat -Force)) {
                $rel = $f.FullName.Substring($script:DocRoot.Length + 1) -replace '\\', '/'
                if ($rel -cmatch '(^|/)(bin|obj)/') { continue }
                if ($d -eq '.' -and (Test-RootExcluded $rel)) { continue }
                $files.Add($rel)
            }
        }
    }
    return , $files
}

function Invoke-AllMode {
    $csFiles = Get-ProjectFiles @('*.cs')
    foreach ($p in $csFiles) {
        Test-DocBlocks $p (Get-WorkingLines $p) $null
    }
    return $csFiles.Count
}

# 專案目錄以工作目錄實際名稱解析（大小寫不分，只取存在者），使同一支腳本可用於基準（舊名）與分支（新名）。
function Resolve-ProjectDirs {
    $found = New-Object System.Collections.Generic.List[string]
    $dirs = @(Get-ChildItem -LiteralPath $script:DocRoot -Directory)
    foreach ($want in $script:DocWantDirs) {
        if ($want -eq '.') { $found.Add('.'); continue }
        foreach ($d in $dirs) {
            if ($d.Name -ieq $want) { $found.Add($d.Name); break }
        }
    }
    return , ([string[]]$found.ToArray())
}

function Invoke-DiffMode {
    $rc = Invoke-DocGit @('rev-parse', '--verify', '--quiet', "$script:DocBase^{commit}")
    if ($rc.Code -ne 0) { throw "base ref not found: $script:DocBase" }
    $script:BaseCommit = $rc.Out.Trim()

    # -M50%：改名加修改（例如 csproj 的 RootNamespace、ProjectReference 路徑）配對為 R；配對只決定比對哪一側的行，
    # 非文件行的增刪仍逐行判定（鍵相同才算改名），所以放寬相似度不會放過非改名的變更
    $diff = Invoke-DocGit @('-c', 'core.quotepath=off', 'diff', '-U0', '-M50%', '--no-color', $script:DocBase, '--')
    if ($diff.Code -ne 0) { throw "git diff failed against $script:DocBase" }
    $entries = Read-Diff $diff.Out

    $untrackedOut = ''
    if ($script:DocProjectDirs.Count -gt 0) {
        $untrackedOut = (Invoke-DocGit (@('-c', 'core.quotepath=off', 'ls-files', '--others', '--exclude-standard', '--') + $script:DocProjectDirs)).Out
    }
    foreach ($p in @($untrackedOut -split "`n" | Where-Object { $_.Trim() -ne '' })) {
        $path = $p.Trim()
        $lines = Get-WorkingLines $path
        $added = New-Object System.Collections.Generic.List[int]
        for ($i = 1; $i -le $lines.Count; $i++) { $added.Add($i) }
        $entries.Add([pscustomobject]@{
            Path = $path; OldPath = $null; Added = $added
            Removed = (New-Object System.Collections.Generic.List[object])
        })
    }

    $scanned = 0
    foreach ($e in $entries) {
        if ($null -eq $e.Path) { continue }
        # 只有 .cs 檔在範圍內；非 .cs 檔（package.json、csproj 等）的改名、刪除、修改一律忽略
        if (-not $e.Path.EndsWith('.cs', [StringComparison]::OrdinalIgnoreCase)) { continue }
        # 範圍以新路徑或舊路徑判定：移出專案範圍的檔案，其所有已移除行都是發現（不能靠改名配對）
        $pathIn = Test-InScope $e.Path
        $oldIn = ($null -ne $e.OldPath) -and (Test-InScope $e.OldPath)
        if (-not $pathIn -and -not $oldIn) { continue }
        if (-not $pathIn) {
            # 移出範圍的「僅文件」不變式只在 docComments.docsOnly 時強制
            if (-not $script:DocDocsOnly) { continue }
            # 純改名（無區段）不會列出已移除行，所以取舊檔全部非空白行
            $oldAll = Get-BaseLines $e.OldPath
            for ($i = 0; $i -lt $oldAll.Count; $i++) {
                $t = $oldAll[$i].Trim()
                if ($t -ne '') { Add-Finding "$($e.OldPath)($($i + 1))" 'docs-only' "line moved out of project scope: $t" }
            }
            continue
        }
        $newLines = @()
        if (Test-Path -LiteralPath (Join-Path $script:DocRoot ($e.Path -replace '/', '\'))) { $newLines = Get-WorkingLines $e.Path }
        # 「僅文件」不變式（非文件行的增刪都是發現）只屬於被分類為僅文件的提交／分支（docComments.docsOnly=true）；
        # 一般 push／ci 差異只檢查被碰到的文件區塊品質
        if ($script:DocDocsOnly) { Test-DocsOnly $e $newLines }
        if ($e.Path.EndsWith('.cs') -and $newLines.Count -gt 0) {
            $scanned++
            $addedSet = New-Object System.Collections.Generic.HashSet[int]
            foreach ($n in $e.Added) { [void]$addedSet.Add($n) }
            # 改名對應的 /// 行（同鍵且原文不同）不算「新增文件」，不讓舊文件區塊被重新檢查
            $docPool = New-RenamePool $e $true
            foreach ($n in $e.Added) {
                $t = $newLines[$n - 1].Trim()
                if ($t.StartsWith('///') -and (Use-RenamePool $docPool (ConvertTo-RenameKey $t $e.Path) $t $false)) { [void]$addedSet.Remove($n) }
            }
            Test-DocBlocks $e.Path $newLines $addedSet
        }
    }
    return $scanned
}


# Returns { Code 0|1|2; Lines (stdout); Err (stderr) }. Cfg = parsed .aia/config.json (docComments.projectDirs/mode/base, exceptions).
function Invoke-DocCommentsStep {
    param([string]$Root, $Cfg, [string]$Base, [switch]$All, [string]$Mode)
    $ErrorActionPreference = 'Stop'
    Set-StrictMode -Version 2.0
    $dc = Get-AiaProp $Cfg 'docComments'
    $dirs = @('backend', 'backend.core', 'backend.integration')
    if ($dc -and (Get-AiaProp $dc 'projectDirs')) { $dirs = @($dc.projectDirs) }
    $allMode = [bool]$All
    if ($dc -and (Get-AiaProp $dc 'mode') -ceq 'all') { $allMode = $true }
    $baseRef = $Base
    if ($dc -and (Get-AiaProp $dc 'base')) { $baseRef = [string]$dc.base }
    if (-not $baseRef) { $baseRef = 'origin/main' }
    $script:DocRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    $script:DocBase = $baseRef
    $script:DocWantDirs = $dirs
    $script:DocExcludeDirs = @()
    if ($dc -and (Get-AiaProp $dc 'excludeDirs')) { $script:DocExcludeDirs = @($dc.excludeDirs) }
    $script:DocDocsOnly = [bool]($dc -and (Get-AiaProp $dc 'docsOnly') -eq $true)
    $script:StringRenamePairs = @()
    $script:ApprovedStringLines = 0
    $script:DocProjectDirs = @()
    $script:DocFindings = New-Object System.Collections.Generic.List[string]
    $lines = New-Object System.Collections.Generic.List[string]
    $skipFiles = @()
    $exc = Get-AiaProp $Cfg 'exceptions'
    if ($exc) { foreach ($e in $exc) { if ((Get-AiaProp $e 'step') -ceq 'doc-comments' -and (Get-AiaProp $e 'file')) { $skipFiles += ([string]$e.file -replace '\\', '/') } } }
    try {
        $top = Invoke-DocGit @('rev-parse', '--show-toplevel')
        if ($top.Code -ne 0) { throw 'not inside a git repository' }
        $script:DocProjectDirs = Resolve-ProjectDirs
        if ($script:DocProjectDirs.Count -eq 0) { throw "config error: none of docComments.projectDirs ($($dirs -join ', ')) exists; nothing would be checked" }
        if ($allMode) {
            $scanned = Invoke-AllMode
            if ($scanned -eq 0) { throw 'config error: docComments scope resolved to zero .cs files; nothing would be checked (check projectDirs/excludeDirs)' }
            $modeText = 'all'
        } else {
            $scanned = Invoke-DiffMode
            $modeText = "diff against $($script:DocBase)"
        }
        $kept = @($script:DocFindings | Where-Object {
            $f = $_
            $hit = $false
            foreach ($s in $skipFiles) { if ($f.StartsWith("$s(", [StringComparison]::Ordinal)) { $hit = $true } }
            -not $hit
        })
        foreach ($f in $kept) { $lines.Add($f) }
        if ($kept.Count -gt 0) {
            $lines.Add("FAIL: $($kept.Count) finding(s) ($modeText)")
            return [pscustomobject]@{ Code = 1; Lines = @($lines.ToArray()); Err = '' }
        }
        $lines.Add("OK: no findings ($modeText; $scanned .cs file(s) with docs checked)")
        return [pscustomobject]@{ Code = 0; Lines = @($lines.ToArray()); Err = '' }
    } catch {
        return [pscustomobject]@{ Code = 2; Lines = @($lines.ToArray()); Err = "check-doc-comments: tool error: $($_.Exception.Message)" }
    }
}
