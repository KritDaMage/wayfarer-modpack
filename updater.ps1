# Wayfarer updater. Started by Wayfarer.bat (Windows PowerShell 5.1); published next to release.json.
#
# Order: read release.json -> compare with the disk -> download everything to updater\staging and verify it
# -> NeoForge -> apply -> launcher profile -> state.json. Nothing in the game folder changes before every
# download is verified. Applying is repeatable: after an interruption the next start finishes the job.
#
# File modes (release.json):
#   sync    always equals the release (mods, KubeJS, datapacks, resource packs)
#   config  written only when the release's own version of the file changed
#   patched rebuilt here from the original shader pack + our published changes
#   first   written once, afterwards it belongs to the player
#   options.txt: first install; later the key bindings the player did not change, and resource packs that the
#                release switched on or off since the last update (what the player switched off stays off)
#   servers.dat: our server is added once and follows a changed address; everything else in the list is the player's
#
# Server mode (WayfarerServer.bat, WAYFARER_SIDE=server): the same with server.json and without launcher, options.txt and
# servers.dat; afterwards it starts the server in this window. When the server stops, exit code 3 tells the .bat to
# update and start again. If an update fails before anything was changed, the installed version starts.
# World, server.properties, ops, whitelist and mods added by hand are never touched.
#
# Test switches (environment): WAYFARER_URL, WAYFARER_DIR, WAYFARER_LAUNCHER_DIR, WAYFARER_NO_LAUNCH, WAYFARER_JAVA=download,
# WAYFARER_EULA=yes, WAYFARER_RESTART_SECONDS

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch {}
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

$Base = $env:WAYFARER_URL.TrimEnd('/')
$Game = [IO.Path]::GetFullPath($env:WAYFARER_DIR)
$DefaultLauncher = Join-Path $env:APPDATA '.minecraft'
$Launcher = if ($env:WAYFARER_LAUNCHER_DIR) { [IO.Path]::GetFullPath($env:WAYFARER_LAUNCHER_DIR) } else { $DefaultLauncher }
$Server = $env:WAYFARER_SIDE -eq 'server'
$Work = Join-Path $Game 'updater'
$Stage = Join-Path $Work 'staging'
$StateFile = Join-Path $Work 'state.json'
$OptionsBase = Join-Path $Work 'options.base.txt'
$LogFile = Join-Path $Work 'update.log'
$Installed = Join-Path $Work 'installed.json' # server: copy of server.json, exists only while the installation is complete
$Utf8 = New-Object Text.UTF8Encoding $false
$Interactive = -not [Console]::IsOutputRedirected
$script:Applying = $false
$script:OldVersion = $null
$script:Running = $false

function Write-Log($text) { [IO.File]::AppendAllText($LogFile, "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $text`r`n", $Utf8) }
function Say($text, $color = 'Gray') { Write-Host $text -ForegroundColor $color; Write-Log $text }
function Stop-WithMessage($text) { throw (New-Object InvalidOperationException $text) }

function Get-Hash($path, $algorithm = 'SHA1') {
    $h = [Security.Cryptography.HashAlgorithm]::Create($algorithm)
    $s = New-Object IO.FileStream($path, 'Open', 'Read', 'ReadWrite', 1048576)
    try { return ([BitConverter]::ToString($h.ComputeHash($s)) -replace '-', '').ToLowerInvariant() } finally { $s.Dispose(); $h.Dispose() }
}

function Get-Target($rel) {
    if ($rel -match '(^|/)\.\.(/|$)' -or $rel -match '^[/\\]' -or $rel.Contains(':')) { Stop-WithMessage "Hibás útvonal a kiadásban: $rel" }
    return Join-Path $Game ($rel -replace '/', '\')
}

function Write-Safe($path, [string]$text) {
    $tmp = "$path.wfnew"
    [IO.File]::WriteAllText($tmp, $text, $Utf8)
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    [IO.File]::Move($tmp, $path)
}

function Invoke-Process($exe, $arguments, $cwd) {
    $i = New-Object Diagnostics.ProcessStartInfo $exe, $arguments
    $i.WorkingDirectory = $cwd; $i.UseShellExecute = $false; $i.CreateNoWindow = $true
    $i.RedirectStandardOutput = $true; $i.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($i)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Text = $o.Result + $e.Result }
}

# --- downloads -----------------------------------------------------------------------------------------------

function Get-Url($u) { if ($u.StartsWith('@')) { return "$AssetBase/" + $u.Substring(1) } return $u }

# Items: objects with sha, size, urls, label. Verified files end up as staging\<sha>. curl works inside the
# staging folder with plain names, so accented user names never reach its command line.
function Receive-Files($items, $title) {
    [void][IO.Directory]::CreateDirectory($Stage)
    $unique = @{}; foreach ($i in $items) { $unique[$i.sha] = $i }
    $todo = @($unique.Values | Where-Object { -not (Test-Staged $_) })
    $total = $unique.Count; $totalBytes = ($unique.Values | ForEach-Object { $_.size } | Measure-Object -Sum).Sum
    for ($round = 0; $round -lt 4 -and $todo.Count; $round++) {
        if ($round) { Start-Sleep -Seconds 2 }
        $c = New-Object Text.StringBuilder
        [void]$c.Append("fail`nlocation`nsilent`nshow-error`ngloboff`nretry = 2`nconnect-timeout = 20`nspeed-limit = 1000`nspeed-time = 30`n")
        if ($CurlParallel) { [void]$c.Append("parallel`nparallel-max = 8`n") }
        foreach ($i in $todo) {
            $u = Get-Url $i.urls[$round % $i.urls.Count]
            [void]$c.Append("url = `"$u`"`noutput = `"$($i.sha).part`"`n")
        }
        [IO.File]::WriteAllText((Join-Path $Stage 'curl.cfg'), $c.ToString(), $Utf8)
        $info = New-Object Diagnostics.ProcessStartInfo 'curl.exe', '--config curl.cfg'
        $info.WorkingDirectory = $Stage; $info.UseShellExecute = $false; $info.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($info); $err = $p.StandardError.ReadToEndAsync()
        while (-not $p.WaitForExit(400)) { Show-Progress $title $total $totalBytes }
        if ($err.Result) { Write-Log ("curl: " + $err.Result.Trim()) }
        $todo = @($todo | Where-Object { -not (Test-Staged $_) })
    }
    if ($Interactive) { Write-Host "`r$(' ' * 70)`r" -NoNewline }
    if ($todo.Count) {
        $todo | ForEach-Object { Write-Log "failed: $($_.label) $($_.urls -join ' ')" }
        $names = ($todo | Select-Object -First 5 | ForEach-Object { " - " + $_.label }) -join "`n"
        Stop-WithMessage "$($todo.Count) fájlt nem sikerült letölteni:`n$names"
    }
}

function Test-Staged($i) {
    $done = Join-Path $Stage $i.sha; $part = "$done.part"
    if ([IO.File]::Exists($done)) { return $true }  # only verified files get this name
    if (-not [IO.File]::Exists($part)) { return $false }
    if ((New-Object IO.FileInfo $part).Length -ne $i.size) { return $false }
    $algorithm = if ($i.sha.Length -eq 64) { 'SHA256' } else { 'SHA1' }
    if ((Get-Hash $part $algorithm) -ne $i.sha) { Write-Log "bad checksum: $($i.label)"; [IO.File]::Delete($part); return $false }
    [IO.File]::Move($part, $done)
    return $true
}

function Show-Progress($title, $total, $totalBytes) {
    if (-not $Interactive) { return }
    $n = 0; $b = 0
    foreach ($f in (New-Object IO.DirectoryInfo $Stage).GetFiles()) {
        if ($f.Name -eq 'curl.cfg') { continue }
        $b += $f.Length; $n++
    }
    $n = [Math]::Min($n, $total); $b = [Math]::Min($b, $totalBytes)
    Write-Host ("`r{0} .. {1} / {2} fájl, {3:0} / {4:0} MB   " -f $title, $n, $total, ($b / 1MB), ($totalBytes / 1MB)) -NoNewline
}

# --- state ---------------------------------------------------------------------------------------------------

# state.files: path -> sha (last released version), size + time (the file as it was left on disk), mode, id, name
function Read-State {
    $s = @{ version = $null; server = $null; files = @{} }
    if (-not [IO.File]::Exists($StateFile)) { return $s }
    try { $j = [IO.File]::ReadAllText($StateFile, $Utf8) | ConvertFrom-Json }
    catch { Write-Log "unreadable state.json, comparing everything again"; return $s }
    $s.version = $j.version; $s.server = $j.server
    foreach ($line in $j.files) {
        $p = $line.Split([char[]]'|', 7)
        $s.files[$p[6]] = @{ sha = $p[0]; size = [long]$p[1]; time = [long]$p[2]; mode = $p[3]; id = $p[4]; name = $p[5] }
    }
    return $s
}

function Save-State($release, $wanted) {
    $lines = New-Object Collections.Generic.List[string]
    foreach ($path in ($wanted.Keys | Sort-Object)) {
        $f = $wanted[$path]; $i = New-Object IO.FileInfo (Get-Target $path)
        $size = 0; $time = 0; if ($i.Exists) { $size = $i.Length; $time = $i.LastWriteTimeUtc.Ticks }
        $lines.Add("$($f.sha)|$size|$time|$($f.mode)|$($f.id)|$($f.name)|$path")
    }
    Write-Safe $StateFile (@{ version = $release.version; neoforge = $release.neoforge; server = $release.server.address; files = $lines } | ConvertTo-Json -Depth 4)
}

# --- plan ----------------------------------------------------------------------------------------------------

function Read-Wanted($release) {
    $w = @{}
    foreach ($f in $release.files) {
        $w[$f.path] = @{ sha = $f.sha1; size = [long]$f.size; mode = $f.mode; id = $f.id; name = $f.name; urls = @($f.urls); pack = $null; patch = $f.patch; original = $f.original }
    }
    foreach ($pack in $release.packs) {
        foreach ($line in $pack.files) {
            $p = $line.Split([char[]]'|', 4)
            $w[$p[3]] = @{ sha = $p[1]; size = [long]$p[2]; mode = $p[0]; id = ''; name = ''; urls = $null; pack = $pack }
        }
    }
    return $w
}

function Get-Needed($wanted, $state) {
    $need = New-Object Collections.Generic.List[string]
    foreach ($path in $wanted.Keys) {
        $f = $wanted[$path]; $prev = $state.files[$path]; $i = New-Object IO.FileInfo (Get-Target $path)
        if ($f.mode -eq 'first') { if (-not $prev -and -not $i.Exists) { $need.Add($path) }; continue }
        if (-not $i.Exists) { $need.Add($path); continue }
        if ($prev -and $prev.sha -eq $f.sha) {
            if ($f.mode -eq 'config') { continue }
            if ($prev.size -eq $i.Length -and $prev.time -eq $i.LastWriteTimeUtc.Ticks) { continue }
        }
        if ($f.mode -eq 'patched') { $need.Add($path); continue }
        if ($i.Length -ne $f.size -or (Get-Hash $i.FullName) -ne $f.sha) { $need.Add($path) }
    }
    return , $need
}

function Get-Obsolete($wanted, $state) {
    $gone = New-Object Collections.Generic.List[string]
    foreach ($path in $state.files.Keys) {
        if ($wanted.ContainsKey($path)) { continue }
        $full = Get-Target $path
        if (-not [IO.File]::Exists($full)) { continue }
        # settings the player or the game changed stay; unused, they do nothing
        if ($state.files[$path].mode -in 'config', 'first' -and (Get-Hash $full) -ne $state.files[$path].sha) { continue }
        $gone.Add($path)
    }
    return , $gone
}

function Show-Changes($wanted, $state, $need, $gone) {
    $old = @{}; foreach ($p in $state.files.Keys) { $e = $state.files[$p]; if ($e.id) { $old[$e.id] = @{ name = $e.name; sha = $e.sha } } }
    $new = @{}; foreach ($p in $wanted.Keys) { $e = $wanted[$p]; if ($e.id) { $new[$e.id] = @{ name = $e.name; sha = $e.sha } } }
    $lines = New-Object Collections.Generic.List[string]
    foreach ($id in ($new.Keys | Sort-Object { $new[$_].name })) { if (-not $old.ContainsKey($id)) { $lines.Add(" + új: $($new[$id].name)") } }
    foreach ($id in ($old.Keys | Sort-Object { $old[$_].name })) { if (-not $new.ContainsKey($id)) { $lines.Add(" - kikerült: $($old[$id].name)") } }
    foreach ($id in ($new.Keys | Sort-Object { $new[$_].name })) { if ($old.ContainsKey($id) -and $old[$id].sha -ne $new[$id].sha) { $lines.Add(" * frissült: $($new[$id].name)") } }
    $content = @($need | Where-Object { -not $wanted[$_].id }).Count + @($gone | Where-Object { -not $state.files[$_].id }).Count
    if ($content) { $lines.Add(" * beállítások és játéktartalom: $content fájl") }
    if (-not $lines.Count) { return }
    Say 'Újdonságok:'
    $lines | Select-Object -First 25 | ForEach-Object { Say $_ }
    if ($lines.Count -gt 25) { Say " ... és még $($lines.Count - 25)" }
    Say ''
}

# --- apply ---------------------------------------------------------------------------------------------------

# Lines are edited as Latin-1, which keeps every byte; each file is checked against its hash before and after.
function Build-Patched($f, $target) {
    $latin = [Text.Encoding]::GetEncoding(28591); $sha = [Security.Cryptography.SHA1]::Create()
    $read = { param($entry) $s = $entry.Open(); $m = New-Object IO.MemoryStream; $s.CopyTo($m); $s.Dispose(); , $m.ToArray() }
    $hash = { param($b) ([BitConverter]::ToString($sha.ComputeHash([byte[]]$b)) -replace '-', '').ToLowerInvariant() }
    $write = { param($zip, $name, $b) $s = $zip.CreateEntry($name).Open(); $s.Write($b, 0, $b.Length); $s.Dispose() }
    [IO.File]::Copy((Join-Path $Stage $f.original.sha1), $target, $true)
    $patch = [IO.Compression.ZipFile]::OpenRead((Join-Path $Stage $f.patch.sha1))
    $zip = [IO.Compression.ZipFile]::Open($target, 'Update')
    try {
        $index = $latin.GetString((& $read $patch.GetEntry('patch.json'))) | ConvertFrom-Json
        foreach ($p in $index.files) {
            $entry = $zip.GetEntry($p.path); $bytes = & $read $entry
            if ((& $hash $bytes) -ne $p.before) { Stop-WithMessage "Nem illik a módosítás a shaderre: $($p.path)" }
            $lines = New-Object Collections.Generic.List[string] (, [string[]]$latin.GetString($bytes).Split([char]10))
            foreach ($op in $p.ops) { $lines.RemoveRange($op[0], $op[1]); $lines.InsertRange($op[0], [string[]]@($op[2])) }
            $bytes = $latin.GetBytes([string]::Join("`n", $lines))
            if ((& $hash $bytes) -ne $p.after) { Stop-WithMessage "Hibás shader módosítás: $($p.path)" }
            $entry.Delete(); & $write $zip $p.path $bytes
        }
        foreach ($p in $index.removed) { $zip.GetEntry($p).Delete() }
        foreach ($p in $index.added) { & $write $zip $p.path (& $read $patch.GetEntry("added/$($p.path)")) }
    } finally { $zip.Dispose(); $patch.Dispose() }
}

function Install-Files($wanted, $need) {
    foreach ($path in $need) { # first, while the original is still in staging
        $f = $wanted[$path]; if (-not $f.patch) { continue }
        $target = Get-Target $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        Build-Patched $f "$target.wfnew"
        Move-Over "$target.wfnew" $target
    }
    $byPack = @{}; $uses = @{}
    foreach ($path in $need) {
        $f = $wanted[$path]; if ($f.patch) { continue }
        if ($f.pack) {
            if (-not $byPack.ContainsKey($f.pack.asset)) { $byPack[$f.pack.asset] = @{ pack = $f.pack; paths = New-Object Collections.Generic.List[string] } }
            $byPack[$f.pack.asset].paths.Add($path)
        } else { $uses[$f.sha] = 1 + $uses[$f.sha] }
    }
    foreach ($b in $byPack.Values) {
        $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $Stage $b.pack.sha1))
        try {
            foreach ($path in $b.paths) {
                $entry = $zip.GetEntry($path)
                if (-not $entry) { Stop-WithMessage "Hiányzik a csomagból: $path" }
                $target = Get-Target $path
                [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, "$target.wfnew", $true)
                Move-Over "$target.wfnew" $target
            }
        } finally { $zip.Dispose() }
    }
    foreach ($path in $need) {
        $f = $wanted[$path]; if ($f.pack -or $f.patch) { continue }
        $target = Get-Target $path; $source = Join-Path $Stage $f.sha
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
        if ($uses[$f.sha] -gt 1) { [IO.File]::Copy($source, "$target.wfnew", $true); $uses[$f.sha]--; $source = "$target.wfnew" }
        Move-Over $source $target
    }
}

function Move-Over($source, $target) {
    if ([IO.File]::Exists($target)) { [IO.File]::SetAttributes($target, 'Normal'); [IO.File]::Delete($target) }
    [IO.File]::Move($source, $target)
}

function Remove-Obsolete($gone) {
    foreach ($path in $gone) {
        $full = Get-Target $path
        [IO.File]::SetAttributes($full, 'Normal'); [IO.File]::Delete($full)
        $dir = [IO.Path]::GetDirectoryName($full)
        while ($dir.Length -gt $Game.Length -and [IO.Directory]::GetFileSystemEntries($dir).Length -eq 0) { [IO.Directory]::Delete($dir); $dir = [IO.Path]::GetDirectoryName($dir) }
    }
}

function Read-Keys($lines) {
    $k = @{}
    foreach ($l in $lines) { if ($l.StartsWith('key_')) { $n = $l.IndexOf(':'); if ($n -gt 0) { $k[$l.Substring(0, $n)] = $l.Substring($n + 1) } } }
    return $k
}

# Adds entries that are new in the release's list (after the same neighbour as there) and drops the ones the
# release dropped. Entries keep their original escaped text. Returns the new line, or $null when nothing changes.
function Merge-PackList($name, $mineLines, $newLines, $lastLines) {
    $parse = { param($lines)
        $l = $lines | Where-Object { $_.StartsWith("${name}:[") } | Select-Object -First 1
        $r = New-Object Collections.Generic.List[object]
        if ($l) { foreach ($m in [regex]::Matches($l.Substring($name.Length + 1), '"(?:[^"\\]|\\.)*"')) { $r.Add(@{ raw = $m.Value; id = [string](ConvertFrom-Json "[$($m.Value)]")[0] }) } }
        , $r }
    $mine = & $parse $mineLines; $new = & $parse $newLines; $last = & $parse $lastLines
    if (-not @($lastLines | Where-Object { $_.StartsWith("${name}:") }).Count) { return $null } # nothing to compare with
    $lastIds = @($last | ForEach-Object { $_.id }); $newIds = @($new | ForEach-Object { $_.id }); $changed = $false
    for ($i = $mine.Count - 1; $i -ge 0; $i--) {
        if ($mine[$i].id -in $lastIds -and $mine[$i].id -notin $newIds) { $mine.RemoveAt($i); $changed = $true }
    }
    for ($n = 0; $n -lt $new.Count; $n++) {
        $ids = @($mine | ForEach-Object { $_.id })
        if ($new[$n].id -in $lastIds -or $new[$n].id -in $ids) { continue }
        $at = $mine.Count
        for ($k = $n - 1; $k -ge 0; $k--) { $p = [Array]::IndexOf($ids, $new[$k].id); if ($p -ge 0) { $at = $p + 1; break } }
        $mine.Insert($at, $new[$n]); $changed = $true
    }
    if (-not $changed) { return $null }
    return "${name}:[" + (($mine | ForEach-Object { $_.raw }) -join ',') + ']'
}

# Three-way comparison per key binding: last released value, the player's value, the new released value.
function Get-OptionsPlan($release) {
    $path = Join-Path $Game 'options.txt'
    $plan = @{ path = $path; lines = $null; changed = 0; packs = $false; conflicts = @() }
    if (-not [IO.File]::Exists($path)) { $plan.lines = @($release.options); $plan.changed = -1; return $plan }
    $lines = New-Object Collections.Generic.List[string]
    foreach ($l in [IO.File]::ReadAllLines($path, $Utf8)) { $lines.Add($l) }
    $lastLines = @(); if ([IO.File]::Exists($OptionsBase)) { $lastLines = [IO.File]::ReadAllLines($OptionsBase, $Utf8) }
    foreach ($name in 'resourcePacks', 'incompatibleResourcePacks') {
        $merged = Merge-PackList $name $lines $release.options $lastLines
        if (-not $merged) { continue }
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].StartsWith("${name}:")) { $lines[$i] = $merged; $plan.packs = $true } }
    }
    $mine = Read-Keys $lines; $theirs = Read-Keys $release.options; $last = Read-Keys $lastLines
    $set = @{}
    foreach ($k in $theirs.Keys) {
        if (-not $mine.ContainsKey($k)) { $set[$k] = $theirs[$k] }
        elseif ($mine[$k] -ne $theirs[$k] -and $last.ContainsKey($k) -and $mine[$k] -eq $last[$k]) { $set[$k] = $theirs[$k] }
    }
    if (-not $set.Count) { if ($plan.packs) { $plan.lines = $lines }; return $plan }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $n = $lines[$i].IndexOf(':'); if ($n -le 0) { continue }
        $k = $lines[$i].Substring(0, $n)
        if ($set.ContainsKey($k) -and $mine.ContainsKey($k)) { $lines[$i] = "${k}:$($set[$k])" }
    }
    foreach ($k in ($set.Keys | Sort-Object)) { if (-not $mine.ContainsKey($k)) { $lines.Add("${k}:$($set[$k])") } }
    foreach ($k in ($set.Keys | Sort-Object)) {
        if ($set[$k] -like 'key.keyboard.unknown*') { continue }
        foreach ($o in $mine.Keys) {
            if (-not $set.ContainsKey($o) -and $mine[$o] -eq $set[$k] -and $last.ContainsKey($o) -and $mine[$o] -ne $last[$o]) { $plan.conflicts += , @($k, $o, $set[$k]) }
        }
    }
    $plan.lines = $lines; $plan.changed = $set.Count
    return $plan
}

# servers.dat is uncompressed NBT. Only our own bytes are inserted or replaced (Latin-1 keeps every byte), so the
# player's entries, icons and order stay. Returns the new content, or $null when nothing changes. An entry the
# player deleted does not come back until the address changes.
function Get-ServersPlan($release, $state) {
    $server = $release.server
    if (-not $server -or $state.server -eq $server.address) { return $null }
    $latin = [Text.Encoding]::GetEncoding(28591); $ordinal = [StringComparison]::Ordinal
    $string = { param($text) $b = $Utf8.GetBytes($text); "$([char]($b.Length -shr 8))$([char]($b.Length -band 255))" + $latin.GetString($b) }
    $tag = { param($name, $value) "$([char]8)" + (& $string $name) + (& $string $value) }
    $ours = (& $tag 'name' $server.name) + (& $tag 'ip' $server.address) + [char]0
    $list = "$([char]9)" + (& $string 'servers')
    $fresh = "$([char]10)$([char]0)$([char]0)$list$([char]10)$([char]0)$([char]0)$([char]0)$([char]1)$ours$([char]0)"
    $path = Join-Path $Game 'servers.dat'
    if (-not [IO.File]::Exists($path)) { return , $latin.GetBytes($fresh) }
    $text = $latin.GetString([IO.File]::ReadAllBytes($path))
    if ($text.IndexOf((& $tag 'ip' $server.address), $ordinal) -ge 0) { return $null }
    if ($state.server) {
        $old = & $tag 'ip' $state.server; $at = $text.IndexOf($old, $ordinal)
        if ($at -ge 0) { return , $latin.GetBytes($text.Remove($at, $old.Length).Insert($at, (& $tag 'ip' $server.address))) }
    }
    $at = $text.IndexOf($list, $ordinal)
    if ($at -lt 0 -or $text.Length -lt $at + $list.Length + 5) { Write-Log 'servers.dat not understood, left alone'; return $null }
    $at += $list.Length; $count = 0
    for ($i = 1; $i -le 4; $i++) { $count = $count * 256 + [int]$text[$at + $i] }
    $count++
    $head = "$([char]10)$([char](($count -shr 24) -band 255))$([char](($count -shr 16) -band 255))$([char](($count -shr 8) -band 255))$([char]($count -band 255))"
    return , $latin.GetBytes($text.Substring(0, $at) + $head + $ours + $text.Substring($at + 5))
}

function Get-KeyLabel($release, $k) {
    $n = $release.keyNames.PSObject.Properties[$k.Substring(4)]
    if ($n) { return $n.Value } return $k.Substring(4)
}

# --- Java, NeoForge, launcher --------------------------------------------------------------------------------

function Find-Java($release) {
    $own = Join-Path $Work 'java' # the server itself runs on it: exactly 21, 64-bit
    $list = New-Object Collections.Generic.List[string]
    if ($env:WAYFARER_JAVA -ne 'download') {
        $roots = @((Join-Path $Launcher 'runtime'), (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.4297127D64EC6_8wekyb3d8bbwe\LocalCache\Local\runtime'),
            "${env:ProgramFiles(x86)}\Minecraft Launcher\runtime")
        foreach ($r in $roots) { foreach ($n in 'java-runtime-delta', 'java-runtime-epsilon') { $list.Add("$r\$n\windows-x64\$n\bin\java.exe"); $list.Add("$r\$n\bin\java.exe") } }
        if ($env:JAVA_HOME) { $list.Add("$env:JAVA_HOME\bin\java.exe") }
        foreach ($d in "$env:ProgramFiles\Java", "$env:ProgramFiles\Eclipse Adoptium", "$env:ProgramFiles\Microsoft") {
            if ([IO.Directory]::Exists($d)) { foreach ($s in [IO.Directory]::GetDirectories($d)) { $list.Add("$s\bin\java.exe") } }
        }
    }
    if ([IO.Directory]::Exists($own)) { foreach ($s in [IO.Directory]::GetDirectories($own)) { $list.Add("$s\bin\java.exe") } }
    foreach ($j in $list) {
        if (-not [IO.File]::Exists($j)) { continue }
        try { $r = Invoke-Process $j '-version' $Work } catch { continue }
        if ($r.Text -notmatch 'version "(\d+)') { continue }
        if ($Server) { if ([int]$Matches[1] -eq 21 -and $r.Text -match '64-Bit') { return $j } } elseif ([int]$Matches[1] -ge 21) { return $j }
    }
    Receive-Files @(@{ sha = $release.java.sha256; size = [long]$release.java.size; urls = @($release.java.url); label = 'Java 21' }) '      Java letöltése'
    if ([IO.Directory]::Exists($own)) { [IO.Directory]::Delete($own, $true) }
    $zip = Join-Path $Stage $release.java.sha256
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $own); [IO.File]::Delete($zip)
    return (Join-Path ([IO.Directory]::GetDirectories($own)[0]) 'bin\java.exe')
}

function Test-NeoForge($release) {
    $v = $release.neoforge
    if ($Server) { $d = "$Game\libraries\net\neoforged\neoforge\$v"; return [IO.File]::Exists("$d\win_args.txt") -and [IO.File]::Exists("$d\neoforge-$v-server.jar") }
    return [IO.File]::Exists("$Launcher\versions\neoforge-$v\neoforge-$v.json") -and [IO.File]::Exists("$Launcher\libraries\net\neoforged\neoforge\$v\neoforge-$v-client.jar")
}

# The installer runs inside the launcher folder with relative names (accented user names). It adds its own
# "NeoForge" profile, so the profile file is put back afterwards; ours is written separately.
function Install-NeoForge($release, $java) {
    $jar = Join-Path $Launcher 'wayfarer-neoforge-installer.jar'
    $profiles = Join-Path $Launcher 'launcher_profiles.json'
    $before = $null; if ([IO.File]::Exists($profiles)) { $before = [IO.File]::ReadAllBytes($profiles) }
    $litter = @($jar, "$jar.log", (Join-Path $Launcher 'installer.log') | Where-Object { -not [IO.File]::Exists($_) })
    try {
        if (-not $before) { [IO.File]::WriteAllText($profiles, '{"profiles":{},"settings":{},"version":3}', $Utf8) }
        [IO.File]::Copy((Join-Path $Stage $release.installer.sha1), $jar, $true)
        $r = Invoke-Process $java '-jar wayfarer-neoforge-installer.jar --install-client .' $Launcher
        if ($r.Code -ne 0 -or -not (Test-NeoForge $release)) { Write-Log $r.Text; Stop-WithMessage 'A NeoForge telepítése nem sikerült.' }
    } finally {
        if ($before) { [IO.File]::WriteAllBytes($profiles, $before) } elseif ([IO.File]::Exists($profiles)) { [IO.File]::Delete($profiles) }
        foreach ($f in $litter) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } }
    }
}

# The installer's own start files are removed again: they would skip the update and use whatever Java is on the PATH.
function Install-NeoForgeServer($release, $java) {
    $jar = Join-Path $Game 'wayfarer-neoforge-installer.jar'
    $memory = Join-Path $Game 'user_jvm_args.txt'
    $before = $null; if ([IO.File]::Exists($memory)) { $before = [IO.File]::ReadAllBytes($memory) }
    $litter = @($jar, "$jar.log", (Join-Path $Game 'installer.log'), (Join-Path $Game 'run.bat'), (Join-Path $Game 'run.sh'), $memory | Where-Object { -not [IO.File]::Exists($_) })
    try {
        [IO.File]::Copy((Join-Path $Stage $release.installer.sha1), $jar, $true)
        $r = Invoke-Process $java '-jar wayfarer-neoforge-installer.jar --install-server .' $Game
        if ($r.Code -ne 0 -or -not (Test-NeoForge $release)) { Write-Log $r.Text; Stop-WithMessage 'A NeoForge telepítése nem sikerült.' }
    } finally {
        if ($before) { [IO.File]::WriteAllBytes($memory, $before) }
        foreach ($f in $litter) { if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) } }
    }
}

function Get-ProfileFiles {
    return @('launcher_profiles.json', 'launcher_profiles_microsoft_store.json' | ForEach-Object { Join-Path $Launcher $_ } | Where-Object { [IO.File]::Exists($_) })
}

function Test-Profile($release) {
    foreach ($f in Get-ProfileFiles) {
        $p = ([IO.File]::ReadAllText($f, $Utf8) | ConvertFrom-Json).profiles.PSObject.Properties['wayfarer']
        if (-not $p -or $p.Value.lastVersionId -ne "neoforge-$($release.neoforge)" -or $p.Value.gameDir -ne $Game) { return $false }
    }
    return $true
}

function Set-Profile($release) {
    foreach ($f in Get-ProfileFiles) {
        $text = [IO.File]::ReadAllText($f, $Utf8); $j = $text | ConvertFrom-Json
        [IO.File]::WriteAllText((Join-Path $Work ([IO.Path]::GetFileName($f) + '.backup')), $text, $Utf8)
        $now = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
        $p = $j.profiles.PSObject.Properties['wayfarer']
        if ($p) { # memory and everything else stays as the player set it
            $p.Value | Add-Member -Force lastVersionId "neoforge-$($release.neoforge)"
            $p.Value | Add-Member -Force gameDir $Game
        } else {
            $j.profiles | Add-Member wayfarer ([pscustomobject]@{ created = $now; lastUsed = $now; icon = 'Grass'; name = $release.name; type = 'custom'
                    lastVersionId = "neoforge-$($release.neoforge)"; gameDir = $Game; javaArgs = $release.javaArgs })
        }
        Write-Safe $f ($j | ConvertTo-Json -Depth 20)
    }
}

function Wait-LauncherClosed {
    if ($Launcher -ne $DefaultLauncher) { return }
    $told = $false
    while (Get-Process MinecraftLauncher, Minecraft -ErrorAction SilentlyContinue) {
        if (-not $told) { Say 'Zárd be a Minecraft Launchert, utána magától folytatja.' Yellow; $told = $true }
        Start-Sleep -Seconds 2
    }
}

function Assert-GameClosed {
    $running = Get-CimInstance Win32_Process -Filter "name='java.exe' or name='javaw.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($Game, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
    if (-not $running) { return }
    $script:Running = $true
    Stop-WithMessage $(if ($Server) { 'Még fut a szerver. Állítsd le (stop), aztán indítsd el újra ezt a fájlt.' } else { 'Fut a játék. Lépj ki belőle, aztán indítsd el újra ezt a fájlt.' })
}

function Start-Launcher {
    if ($env:WAYFARER_NO_LAUNCH) { return }
    $app = Get-StartApps | Where-Object { $_.AppID -like 'Microsoft.4297127D64EC6*' } | Select-Object -First 1
    if ($app) { Say 'Indul a Minecraft Launcher.'; Start-Process explorer.exe "shell:AppsFolder\$($app.AppID)"; return }
    foreach ($e in "${env:ProgramFiles(x86)}\Minecraft Launcher\MinecraftLauncher.exe", "$env:ProgramFiles\Minecraft Launcher\MinecraftLauncher.exe", "$Launcher\MinecraftLauncher.exe") {
        if ([IO.File]::Exists($e)) { Say 'Indul a Minecraft Launcher.'; Start-Process $e; return }
    }
    Say 'Most nyisd meg a Minecraft Launchert.'
}

# --- server --------------------------------------------------------------------------------------------------

function Get-WorldFolder {
    $name = 'world'; $file = Join-Path $Game 'server.properties'
    if ([IO.File]::Exists($file)) { foreach ($l in [IO.File]::ReadAllLines($file)) { if ($l -match '^\s*level-name\s*[=:]\s*(.+?)\s*$') { $name = $Matches[1] } } }
    return Join-Path $Game $name
}

# Without its own world the server would generate a new one, and without a mod it would drop that mod's blocks and
# items from the world. So it does not start until everything that is handed over personally is in place.
function Assert-HandedOver($release) {
    $missing = New-Object Collections.Generic.List[string]
    $world = Get-WorldFolder
    if (-not [IO.File]::Exists((Join-Path $world 'level.dat'))) { $missing.Add(" - a világ mappája ide: $world") }
    foreach ($jar in $release.manual) { if (-not [IO.File]::Exists((Join-Path $Game "mods\$jar"))) { $missing.Add(" - $jar ide: $Game\mods (ha van ott régebbi változata, azt töröld)") } }
    if ($missing.Count) { Stop-WithMessage ("A szerver még nem indulhat, ezeket kézzel kell bemásolni:`n" + ($missing -join "`n")) }
}

function Confirm-Eula {
    $file = Join-Path $Game 'eula.txt'
    if ([IO.File]::Exists($file) -and [IO.File]::ReadAllText($file) -match '(?m)^\s*eula\s*=\s*true') { return }
    Say 'A szerver futtatásához el kell fogadni a Minecraft felhasználási feltételeit: https://aka.ms/MinecraftEULA'
    $answer = if ($env:WAYFARER_EULA) { $env:WAYFARER_EULA } elseif ($Interactive) { Read-Host 'Elfogadod? (igen / nem)' } else { '' }
    if ($answer -notmatch '^\s*(i|igen|y|yes)\s*$') { Stop-WithMessage 'A feltételek elfogadása nélkül a szerver nem indulhat.' }
    [IO.File]::WriteAllText($file, "eula=true`r`n", $Utf8)
}

# Runs the server in this window until it stops. Returns the exit code for the .bat: 3 = update and start again.
function Start-WayfarerServer {
    $release = [IO.File]::ReadAllText($Installed, $Utf8) | ConvertFrom-Json
    Assert-GameClosed
    Assert-HandedOver $release
    Confirm-Eula
    $java = Find-Java $release
    Say "Indul a szerver ($($release.version)). Leállítás: írd be, hogy stop, és várd meg, amíg kiírja, hogy leállt." Green
    # -Dwayfarer.server is only there so that Assert-GameClosed recognises the process
    $i = New-Object Diagnostics.ProcessStartInfo $java, "@user_jvm_args.txt `"-Dwayfarer.server=$Game`" @libraries/net/neoforged/neoforge/$($release.neoforge)/win_args.txt nogui"
    $i.WorkingDirectory = $Game; $i.UseShellExecute = $false
    $from = Get-Date
    $p = [Diagnostics.Process]::Start($i); $p.WaitForExit()
    $minutes = ((Get-Date) - $from).TotalMinutes
    Write-Log ("server stopped: exit code {0} after {1:0.0} minutes" -f $p.ExitCode, $minutes)
    $log = New-Object IO.FileInfo (Join-Path $Game 'logs\latest.log')
    $started = $log.Exists -and $log.LastWriteTime -ge $from -and (Select-String -LiteralPath $log.FullName -Pattern ']: Done (' -SimpleMatch -Quiet)
    Say ''
    if (-not $started) { Stop-WithMessage "A szerver nem tudott elindulni. A hiba oka itt van: $($log.FullName)" }
    if ($p.ExitCode -ne 0 -and $minutes -lt 10) { Stop-WithMessage "A szerver nem sokkal az indulás után összeomlott. A hiba oka itt van: $($log.FullName)" }
    $wait = if ($env:WAYFARER_RESTART_SECONDS) { [int]$env:WAYFARER_RESTART_SECONDS } else { 20 }
    Say $(if ($p.ExitCode -eq 0) { 'A szerver leállt.' } else { 'A szerver összeomlott.' }) Yellow
    Say "$wait másodperc múlva frissít és újraindul. Ha nem kell, most zárd be ezt az ablakot." Yellow
    Start-Sleep -Seconds $wait
    return 3
}

# --- main ----------------------------------------------------------------------------------------------------

function Update-Pack {
    $state = Read-State; $script:OldVersion = $state.version; $first = -not $state.version
    $title = if ($Server) { 'Wayfarer szerver' } else { 'Wayfarer' }
    Say $(if ($first) { "$title telepítő" } else { "$title frissítő" }) White
    Say ''
    if ($Server -and $first -and $env:OneDrive -and $Game.StartsWith($env:OneDrive.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        Stop-WithMessage 'Ez a mappa a OneDrive-ban van, ott a szerver világa megsérülhet. Tedd ezt a fájlt máshová, például egy D:\Wayfarer mappába.'
    }
    if (-not $Server -and $first -and -not (Get-ProfileFiles)) { Stop-WithMessage 'Nem találom a Minecraft Launchert. Telepítsd, jelentkezz be, indítsd el egyszer, aztán próbáld újra.' }

    $r = Invoke-Process 'curl.exe' "-fsSL --connect-timeout 15 --retry 2 -o release.new `"$Base/$(if ($Server) { 'server.json' } else { 'release.json' })`"" $Work
    if ($r.Code -ne 0) { Write-Log $r.Text; Stop-WithMessage 'Nincs kapcsolat, vagy a tárhely nem elérhető.' }
    $text = [IO.File]::ReadAllText((Join-Path $Work 'release.new'), $Utf8); $release = $text | ConvertFrom-Json
    [IO.File]::Delete((Join-Path $Work 'release.new'))
    if ($release.format -ne 1) { Stop-WithMessage 'Ismeretlen kiadásformátum.' }
    $script:AssetBase = if ($release.assets) { $release.assets } else { $Base }

    $wanted = Read-Wanted $release
    $need = Get-Needed $wanted $state
    $gone = Get-Obsolete $wanted $state
    $forge = Test-NeoForge $release
    if ($Server) { $options = @{ lines = $null; changed = 0; packs = $false; conflicts = @() }; $servers = $null; $profileOk = $true }
    else {
        $options = Get-OptionsPlan $release
        $servers = Get-ServersPlan $release $state
        $profileOk = Test-Profile $release
    }
    if ($state.version -eq $release.version -and -not $need.Count -and -not $gone.Count -and -not $options.lines -and -not $servers -and $forge -and $profileOk) {
        if ($Server -and -not [IO.File]::Exists($Installed)) { Write-Safe $Installed $text }
        Say "Minden naprakész ($($release.version))." Green; return
    }
    if (-not $first) { Say "Telepítve: $($state.version).   Elérhető: $($release.version)."; Say '' ; Show-Changes $wanted $state $need $gone }
    Assert-GameClosed
    if (-not $Server -and (-not $forge -or -not $profileOk)) { Wait-LauncherClosed }

    $v = (Invoke-Process 'curl.exe' '--version' $Work).Text
    $script:CurlParallel = $v -match '^curl (\d+)\.(\d+)' -and ([int]$Matches[1] -gt 7 -or [int]$Matches[2] -ge 66)

    $items = New-Object Collections.Generic.List[object]; $packs = @{}
    foreach ($path in $need) {
        $f = $wanted[$path]
        if ($f.patch) {
            $items.Add(@{ sha = $f.patch.sha1; size = [long]$f.patch.size; urls = @("@$($f.patch.asset)"); label = $f.name })
            $items.Add(@{ sha = $f.original.sha1; size = [long]$f.original.size; urls = @($f.original.urls); label = $f.original.name })
        }
        elseif (-not $f.pack) { $items.Add(@{ sha = $f.sha; size = $f.size; urls = $f.urls; label = $f.name }) }
        elseif (-not $packs.ContainsKey($f.pack.asset)) { $packs[$f.pack.asset] = 1; $items.Add(@{ sha = $f.pack.sha1; size = [long]$f.pack.size; urls = @("@$($f.pack.asset)"); label = $f.pack.asset }) }
    }
    $bytes = ($items | ForEach-Object { $_.size } | Measure-Object -Sum).Sum
    $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($Game))).AvailableFreeSpace
    if ($free -lt $bytes * 1.2 + 500MB) { Stop-WithMessage ("Kevés a szabad hely: {0:0.0} GB kell." -f (($bytes * 1.2 + 500MB) / 1GB)) }

    if (-not $forge) {
        Say 'Java keresése'
        $java = Find-Java $release; Write-Log "java: $java"
        Say "NeoForge $($release.neoforge) telepítése (1-2 perc)"
        Receive-Files @(@{ sha = $release.installer.sha1; size = [long]$release.installer.size; urls = @($release.installer.url); label = 'NeoForge' }) '      NeoForge'
        if ($Server) { Install-NeoForgeServer $release $java } else { Install-NeoForge $release $java }
    }
    if ($items.Count) {
        Say ("Letöltés: {0} fájl, {1:0} MB" -f $items.Count, [Math]::Ceiling($bytes / 1MB))
        Receive-Files $items 'Letöltés'
    }

    Say 'Fájlok a helyükre'
    Assert-GameClosed
    $script:Applying = $true
    if ([IO.File]::Exists($Installed)) { [IO.File]::Delete($Installed) }
    Remove-Obsolete $gone
    Install-Files $wanted $need
    if ($options.lines) { Write-Safe $options.path (($options.lines -join "`r`n") + "`r`n") }
    if (-not $Server) { Write-Safe $OptionsBase (($release.options -join "`r`n") + "`r`n") }
    if ($servers) {
        $path = Join-Path $Game 'servers.dat'
        [IO.File]::WriteAllBytes("$path.wfnew", $servers)
        Move-Over "$path.wfnew" $path
    }
    if (-not $profileOk) { Set-Profile $release }
    Save-State $release $wanted
    if ($Server) { Write-Safe $Installed $text }
    $script:Applying = $false
    if ([IO.Directory]::Exists($Stage)) { [IO.Directory]::Delete($Stage, $true) }

    if ($servers) { Say "A szerver a többjátékos listában: $($release.server.name)" }
    if ($options.packs) { Say 'A resourcepackek listája frissült.' }
    if ($options.changed -gt 0) { Say "Átvett billentyűk: $($options.changed)" }
    foreach ($c in $options.conflicts) { Say "Ütköző billentyű ($($c[2] -replace '^key\.(keyboard|mouse)\.', '')): $(Get-KeyLabel $release $c[0])  és  $(Get-KeyLabel $release $c[1])" Yellow }
    Say ''
    Say "Kész ($($release.version))." Green
    if ($first -and -not $Server) { Say "A launcherben válaszd a `"$($release.name)`" profilt, aztán Play." }
}

[void][IO.Directory]::CreateDirectory($Work)
if ([IO.File]::Exists($LogFile) -and (New-Object IO.FileInfo $LogFile).Length -gt 1MB) { [IO.File]::Delete($LogFile) }
$lock = $null
try { $lock = New-Object IO.FileStream((Join-Path $Work 'lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
catch { Write-Host $(if ($Server) { 'A szerver már fut egy másik ablakban.' } else { 'Már fut egy frissítés egy másik ablakban.' }) -ForegroundColor Yellow; exit 1 }
try {
    try { Update-Pack }
    catch {
        if (-not $Server -or $script:Applying -or $script:Running -or -not [IO.File]::Exists($Installed)) { throw }
        Write-Log ($_ | Out-String)
        Say "A frissítés most nem sikerült: $($_.Exception.Message)" Yellow
        Say "A telepített változat indul ($script:OldVersion)." Yellow
    }
    if ($Server) { if ($env:WAYFARER_NO_LAUNCH) { exit 0 }; exit (Start-WayfarerServer) }
    Start-Launcher
    if ($Interactive) { Start-Sleep -Seconds 5 }
    exit 0
} catch {
    Write-Log ($_ | Out-String); Write-Log $_.ScriptStackTrace
    Write-Host ''
    Write-Host "$(if (-not $Server) { 'Nem sikerült: ' })$($_.Exception.Message)" -ForegroundColor Yellow
    if ($script:Applying) { Write-Host 'A frissítés félbemaradt. Indítsd el újra ezt a fájlt, onnan folytatja.' -ForegroundColor Yellow }
    elseif ($Server) { Write-Host 'Ha megvan, indítsd el újra ezt a fájlt.' }
    elseif ($script:OldVersion) { Write-Host "A játékban nem változott semmi ($script:OldVersion). Indítsd el újra ezt a fájlt később." }
    else { Write-Host 'Indítsd el újra ezt a fájlt, onnan folytatja.' }
    Write-Host "Részletek: $LogFile" -ForegroundColor DarkGray
    exit 1
} finally { if ($lock) { $lock.Dispose() } }
