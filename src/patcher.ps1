param(
  [string]$GameDir = "",
  [string]$Out = "",
  [switch]$Force
)

$ErrorActionPreference = "Stop"
$script:GameFolderName = "Dungekon Online"
$script:UserDirName = "TazWorks Offline 2026"
$script:AppName = "塔兹工坊 TazWorks"
$script:AppDesc = "塔兹工坊 · 离线版"
$script:ExeName = "TazWorks.exe"
$script:Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:Files = @("dk_server.gd", "dk_store.gd", "dk_steam.gd")

function Step([string]$t) { Write-Host ("[*] " + $t) }
function Ok([string]$t) { Write-Host ("[OK] " + $t) -ForegroundColor Green }
function Warn2([string]$t) { Write-Host ("[!] " + $t) -ForegroundColor Yellow }

function Find-GameDir {
  $cands = New-Object System.Collections.ArrayList
  try {
    $sp = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction Stop).SteamPath
    if ($sp) {
      [void]$cands.Add((Join-Path $sp ("steamapps\common\" + $script:GameFolderName)))
      $lf = Join-Path $sp "steamapps\libraryfolders.vdf"
      if (Test-Path $lf) {
        $txt = Get-Content -Raw -LiteralPath $lf
        foreach ($m in [regex]::Matches($txt, '"path"\s+"([^"]+)"')) {
          $p = $m.Groups[1].Value -replace '\\\\', '\'
          [void]$cands.Add((Join-Path $p ("steamapps\common\" + $script:GameFolderName)))
        }
      }
    }
  } catch { }
  if (${env:ProgramFiles(x86)}) { [void]$cands.Add((Join-Path ${env:ProgramFiles(x86)} ("Steam\steamapps\common\" + $script:GameFolderName))) }
  if ($env:ProgramFiles) { [void]$cands.Add((Join-Path $env:ProgramFiles ("Steam\steamapps\common\" + $script:GameFolderName))) }
  foreach ($c in $cands) {
    if ($c -and (Test-Path -LiteralPath (Join-Path $c "DungekonOnline.pck"))) { return (Resolve-Path -LiteralPath $c).Path }
  }
  return ""
}

function Get-VarString([byte[]]$val) {
  if ($val.Length -lt 8) { return $null }
  if ([BitConverter]::ToUInt32($val, 0) -ne 4) { return $null }
  $n = [int][BitConverter]::ToUInt32($val, 4)
  if (8 + $n -gt $val.Length) { return $null }
  return [Text.Encoding]::UTF8.GetString($val, 8, $n)
}

function New-StrVariant([string]$s) {
  $sb = [Text.Encoding]::UTF8.GetBytes($s)
  $raw = 4 + $sb.Length
  $pad = (4 - ($raw % 4)) % 4
  $body = New-Object byte[] (4 + $raw + $pad)
  [BitConverter]::GetBytes([uint32]4).CopyTo($body, 0)
  [BitConverter]::GetBytes([uint32]$sb.Length).CopyTo($body, 4)
  [Array]::Copy($sb, 0, $body, 8, $sb.Length)
  return ,$body
}

function Get-MD5([byte[]]$b) {
  $m = [System.Security.Cryptography.MD5]::Create()
  $h = $m.ComputeHash($b)
  $m.Dispose()
  return ,$h
}

function New-Entry([string]$path, [uint64]$rel, [uint64]$size, [byte[]]$md5) {
  $pb = [Text.Encoding]::UTF8.GetBytes($path)
  $plen = [int]([Math]::Ceiling($pb.Length / 4.0) * 4)
  $buf = New-Object byte[] (4 + $plen + 8 + 8 + 16 + 4)
  $o = 0
  [BitConverter]::GetBytes([uint32]$plen).CopyTo($buf, $o); $o += 4
  [Array]::Copy($pb, 0, $buf, $o, $pb.Length); $o += $plen
  [BitConverter]::GetBytes([uint64]$rel).CopyTo($buf, $o); $o += 8
  [BitConverter]::GetBytes([uint64]$size).CopyTo($buf, $o); $o += 8
  [Array]::Copy($md5, 0, $buf, $o, 16); $o += 16
  [BitConverter]::GetBytes([uint32]0).CopyTo($buf, $o)
  return ,$buf
}

function Patch-ProjectBinary([byte[]]$b) {
  if ([Text.Encoding]::ASCII.GetString($b, 0, 4) -ne "ECFG") { throw "project.binary 格式不符（不是 ECFG）" }
  $count = [BitConverter]::ToUInt32($b, 4)
  $pos = 8
  $entries = New-Object System.Collections.ArrayList
  for ($i = 0; $i -lt $count; $i++) {
    $klen = [int][BitConverter]::ToUInt32($b, $pos); $pos += 4
    $key = [Text.Encoding]::UTF8.GetString($b, $pos, $klen); $pos += $klen
    $vsize = [int][BitConverter]::ToUInt32($b, $pos); $pos += 4
    $val = New-Object byte[] $vsize
    [Array]::Copy($b, $pos, $val, 0, $vsize); $pos += $vsize
    [void]$entries.Add(@{ key = $key; val = $val })
  }
  if ($pos -ne $b.Length) { throw "project.binary 结构解析失败" }
  $foundFeat = $false
  $foundDir = $false
  $ver = ""
  foreach ($e in $entries) {
    if ($e.key -eq "application/config/version") { $ver = [string](Get-VarString $e.val) }
    if ($e.key -eq "_custom_features") {
      $s = Get-VarString $e.val
      if ($null -eq $s) { throw "_custom_features 不是字符串" }
      if ($s -notmatch "(^|,)dk_test(,|$)") { $s = $s + ",dk_test" }
      $e.val = New-StrVariant $s
      $foundFeat = $true
    }
    elseif ($e.key -eq "application/config/custom_user_dir_name.steam") {
      $s = Get-VarString $e.val
      if ($null -eq $s) { throw "custom_user_dir_name.steam 不是字符串" }
      if ($s -ne $script:UserDirName) {
        if ($s.Length -ne $script:UserDirName.Length) { throw ("用户目录名长度不符（版本不同）：" + $s) }
        $s = $script:UserDirName
      }
      $e.val = New-StrVariant $s
      $foundDir = $true
    }
    elseif ($e.key -eq "application/config/name" -or $e.key -eq "application/config/name.steam" -or $e.key -eq "application/config/name.itch") {
      $e.val = New-StrVariant $script:AppName
    }
    elseif ($e.key -eq "application/config/description") {
      $e.val = New-StrVariant $script:AppDesc
    }
    elseif ($e.key -eq "application/config/custom_user_dir_name" -or $e.key -eq "application/config/custom_user_dir_name.itch") {
      $e.val = New-StrVariant $script:UserDirName
    }
  }
  if (-not $foundFeat) { throw "project.binary 里缺少 _custom_features" }
  if (-not $foundDir) { throw "project.binary 里缺少 custom_user_dir_name.steam（游戏版本不符？）" }
  $ms = New-Object System.IO.MemoryStream
  $hdr = [Text.Encoding]::ASCII.GetBytes("ECFG")
  $ms.Write($hdr, 0, 4)
  $cb = [BitConverter]::GetBytes([uint32]$entries.Count); $ms.Write($cb, 0, 4)
  foreach ($e in $entries) {
    $kb = [Text.Encoding]::UTF8.GetBytes([string]$e.key)
    $kl = [BitConverter]::GetBytes([uint32]$kb.Length); $ms.Write($kl, 0, 4); $ms.Write($kb, 0, $kb.Length)
    $vl = [BitConverter]::GetBytes([uint32]$e.val.Length); $ms.Write($vl, 0, 4); $ms.Write($e.val, 0, $e.val.Length)
  }
  $out = $ms.ToArray()
  $ms.Dispose()
  Write-Host ("    游戏版本字段: " + $ver)
  return ,$out
}


Write-Host ""
Write-Host "  塔兹工坊 TazWorks · 离线版安装器"
Write-Host "  =========================================="
Write-Host ""

$src = $GameDir
if (-not $src) { $src = Find-GameDir }
if (-not $src -or -not (Test-Path -LiteralPath (Join-Path $src "DungekonOnline.pck"))) {
  Warn2 "没有自动找到原版游戏（本体免费，请先在 Steam 安装好）。"
  $src = (Read-Host "请输入游戏安装目录（包含 DungekonOnline.pck 的文件夹）").Trim('"')
}
if (-not $src -or -not (Test-Path -LiteralPath (Join-Path $src "DungekonOnline.pck"))) { Write-Host "找不到 DungekonOnline.pck，退出。"; exit 1 }
$src = (Resolve-Path -LiteralPath $src).Path
Step ("游戏目录: " + $src)

$serverBytes = @{}
if ($script:B64) {
  foreach ($f in $script:Files) { $serverBytes[$f] = [Convert]::FromBase64String([string]$script:B64[$f]) }
} else {
  $serverDir = Join-Path $script:Here "server"
  foreach ($f in $script:Files) {
    if (-not (Test-Path -LiteralPath (Join-Path $serverDir $f))) { Write-Host ("缺少 server\" + $f + "，补丁包不完整。"); exit 1 }
    $serverBytes[$f] = [System.IO.File]::ReadAllBytes((Join-Path $serverDir $f))
  }
}

$patchBytes = @{}
if ($script:B64F) {
  foreach ($pk in $script:B64F.Keys) { $patchBytes[[string]$pk] = [Convert]::FromBase64String([string]$script:B64F[$pk]) }
} else {
  $pd = Join-Path $script:Here "pck_patch"
  if (Test-Path -LiteralPath (Join-Path $pd "sim.gdc")) { $patchBytes["core/sim.gdc"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "sim.gdc")) }
  if (Test-Path -LiteralPath (Join-Path $pd "menu.gdc")) { $patchBytes["game/menu.gdc"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "menu.gdc")) }
  if (Test-Path -LiteralPath (Join-Path $pd "cube_data.gdc")) { $patchBytes["core/cube_data.gdc"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "cube_data.gdc")) }
  if (Test-Path -LiteralPath (Join-Path $pd "main.gdc")) { $patchBytes["game/main.gdc"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "main.gdc")) }
  if (Test-Path -LiteralPath (Join-Path $pd "icon.png")) { $patchBytes["icon.png"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "icon.png")) }
  if (Test-Path -LiteralPath (Join-Path $pd "icon.ico")) { $patchBytes["icon.ico"] = [System.IO.File]::ReadAllBytes((Join-Path $pd "icon.ico")) }
}

$outRoot = $Out
if (-not $outRoot) { $outRoot = Join-Path $env:USERPROFILE "TazWorks" }
if (Test-Path -LiteralPath $outRoot) {
  if (-not $Force) {
    $ans = Read-Host ("输出目录已存在: " + $outRoot + " ，覆盖吗？(Y/N)")
    if ($ans -notmatch '^[Yy]') { Write-Host "已取消。"; exit 0 }
  } else {
    Remove-Item -LiteralPath $outRoot -Recurse -Force
  }
}
$gameOut = Join-Path $outRoot "game"
New-Item -ItemType Directory -Force -Path $gameOut | Out-Null

Step "读取原版 PCK（约 330MB，需要几秒）..."
$pckPath = Join-Path $src "DungekonOnline.pck"
$pck = [System.IO.File]::ReadAllBytes($pckPath)
if ([Text.Encoding]::ASCII.GetString($pck, 0, 4) -ne "GDPC") { Write-Host "不是有效的 Godot PCK，退出。"; exit 1 }
$packVer = [BitConverter]::ToUInt32($pck, 4)
if ($packVer -ne 3) { Warn2 ("PCK 版本为 " + $packVer + "，本补丁按版本 3 制作，可能不兼容。") }
$dirOff = [int][BitConverter]::ToUInt64($pck, 32)
$count = [int][BitConverter]::ToUInt32($pck, $dirOff)
$pos = $dirOff + 4
$wantPaths = @("project.binary")
foreach ($pp in $patchBytes.Keys) { $wantPaths += [string]$pp }
$found = @{}
for ($i = 0; $i -lt $count; $i++) {
  $eStart = $pos
  $len = [int][BitConverter]::ToUInt32($pck, $pos); $pos += 4
  $path = [Text.Encoding]::UTF8.GetString($pck, $pos, $len).TrimEnd([char]0)
  $pos += $len
  if ($wantPaths -contains $path) { $found[$path] = @{ start = $eStart; len = $len; relpos = $pos } }
  $pos += 8 + 8 + 16 + 4
  if ($found.Count -eq $wantPaths.Count) { break }
}
if (-not $found.ContainsKey("project.binary")) { Write-Host "PCK 里找不到 project.binary，退出。"; exit 1 }
foreach ($pp in $patchBytes.Keys) { if (-not $found.ContainsKey([string]$pp)) { Write-Host ("PCK 里找不到 " + $pp + "（游戏版本不符？）"); exit 1 } }
$dirLen = $pck.Length - $dirOff
$pb = $found["project.binary"]
$rel = [int][BitConverter]::ToUInt64($pck, $pb.relpos)
$size = [int][BitConverter]::ToUInt64($pck, $pb.relpos + 8)
$oldProj = New-Object byte[] $size
[Array]::Copy($pck, $rel + 112, $oldProj, 0, $size)

Step "修补 project.binary ..."
$newProj = Patch-ProjectBinary $oldProj
Ok ("project.binary: " + $size + " -> " + $newProj.Length + " 字节（加了 dk_test 开关、用户目录隔离）")

$blobList = New-Object System.Collections.ArrayList
$blobMap = @{}
[void]$blobList.Add(@{ key = "project.binary"; blob = $newProj })
$blobMap["project.binary"] = $newProj
foreach ($pp in ($patchBytes.Keys | Sort-Object)) {
  $kk = [string]$pp
  [void]$blobList.Add(@{ key = $kk; blob = $patchBytes[$kk] })
  $blobMap[$kk] = $patchBytes[$kk]
}
foreach ($f in $script:Files) {
  $kk = "server/" + $f
  [void]$blobList.Add(@{ key = $kk; blob = $serverBytes[$f] })
  $blobMap[$kk] = $serverBytes[$f]
}

$append = New-Object System.Collections.ArrayList
$dataLen = $dirOff
$newRel = @{}
foreach ($bi in $blobList) {
  $pad = (4 - ($dataLen % 4)) % 4
  if ($pad -gt 0) { [void]$append.Add((New-Object byte[] $pad)); $dataLen += $pad }
  $newRel[$bi.key] = [uint64]($dataLen - 112)
  [void]$append.Add($bi.blob); $dataLen += $bi.blob.Length
}

$eList = New-Object System.Collections.ArrayList
foreach ($f in $script:Files) {
  $key = "server/" + $f
  $blob = $serverBytes[$f]
  [void]$eList.Add((New-Entry $key $newRel[$key] ([uint64]$blob.Length) (Get-MD5 $blob)))
}
$extra = 0
foreach ($e in $eList) { $extra += $e.Length }
$newDir = New-Object byte[] ($dirLen + $extra)
[Array]::Copy($pck, $dirOff, $newDir, 0, $dirLen)
[BitConverter]::GetBytes([uint32]($count + $eList.Count)).CopyTo($newDir, 0)
foreach ($rk in $wantPaths) {
  $rf = ($found[$rk].start - $dirOff) + 4 + $found[$rk].len
  $blob = $blobMap[$rk]
  [BitConverter]::GetBytes([uint64]$newRel[$rk]).CopyTo($newDir, $rf)
  [BitConverter]::GetBytes([uint64]$blob.Length).CopyTo($newDir, $rf + 8)
  (Get-MD5 $blob).CopyTo($newDir, $rf + 16)
}
$o = $dirLen
foreach ($e in $eList) { [Array]::Copy($e, 0, $newDir, $o, $e.Length); $o += $e.Length }

$totalLen = $dataLen + $newDir.Length
Step ("写出新 PCK（" + $totalLen + " 字节）...")
$outBuf = New-Object byte[] $totalLen
[Array]::Copy($pck, 0, $outBuf, 0, $dirOff)
$o = $dirOff
foreach ($chunk in $append) { [Array]::Copy($chunk, 0, $outBuf, $o, $chunk.Length); $o += $chunk.Length }
[Array]::Copy($newDir, 0, $outBuf, $dataLen, $newDir.Length)
[BitConverter]::GetBytes([uint64]$dataLen).CopyTo($outBuf, 32)
$outPck = Join-Path $gameOut "TazWorks.pck"
$fs = [System.IO.File]::Create($outPck)
$fs.Write($outBuf, 0, $outBuf.Length)
$fs.Close()
$pck = $null; $outBuf = $null; $newDir = $null
Ok ("已生成: " + $outPck)

Step "复制启动文件 ..."
$exeFrom = Join-Path $src "DungekonOnline.exe"
if (Test-Path -LiteralPath $exeFrom) { Copy-Item -LiteralPath $exeFrom -Destination (Join-Path $gameOut $script:ExeName) -Force }
else { Warn2 "游戏目录里缺少 DungekonOnline.exe" }
foreach ($f in @("libgodotsteam.windows.template_release.x86_64.dll", "steam_api64.dll")) {
  $from = Join-Path $src $f
  if (Test-Path -LiteralPath $from) { Copy-Item -LiteralPath $from -Destination (Join-Path $gameOut $f) -Force }
  else { Warn2 ("游戏目录里缺少 " + $f) }
}

$cmd = @'
@echo off
cd /d "%~dp0game"
start "" "TazWorks.exe" -- --server=
'@
$cmd = $cmd -replace "`r?`n", "`r`n"
[System.IO.File]::WriteAllText((Join-Path $outRoot "启动塔兹工坊.cmd"), $cmd, [System.Text.Encoding]::ASCII)

$readme = Join-Path $script:Here "使用说明.txt"
if (Test-Path -LiteralPath $readme) { Copy-Item -LiteralPath $readme -Destination (Join-Path $outRoot "使用说明.txt") -Force }

Write-Host ""
Ok "完成！"
Write-Host ""
Write-Host ("  离线版目录: " + $outRoot)
Write-Host ("  启动方式  : 双击 " + (Join-Path $outRoot "启动塔兹工坊.cmd"))
Write-Host ("  存档位置  : %APPDATA%\TazWorks Offline 2026\server\store.json")
Write-Host "  游戏里按 F1 可打开开发者控制台。"
Write-Host ""
