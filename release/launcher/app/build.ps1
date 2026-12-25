# Builds the launcher into build\ (gitignored) with the C# compiler that ships with
# Windows (.NET Framework 4.8, C# 5). Nothing is downloaded.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File release\launcher\app\build.ps1
#   ... -Test          also build and run the self tests (fixtures in a temp folder)
#   ... -Test -Real    tests also round-trip temp copies of this PC's settings files,
#                      list the games found, read their art into a temp cache, and read
#                      the co-op status (read only) of each found game
#   ... -WebView2Package <file.nupkg>   take the WebView2 SDK DLLs from Microsoft's
#                      Microsoft.Web.WebView2 NuGet package (the source for releases)
#   ... -WebView2Dir <folder>   a folder holding the two DLLs
#   ... -Release       refuse any source but the NuGet package, and refuse to run in a
#                      checkout: a release is built only by tools\release\make_release.py,
#                      from a copy of one commit's files (TASK-315)
#   ... -ReleaseRepo <owner/name>   the GitHub repo whose releases the launcher checks
#                      for updates (fixed into the exe; without it update checks are off).
#                      -Release always checks the public repo, tabsoverspacesdev/Project-Rally,
#                      and refuses any other.
#   ... -Python <python.exe>   with -Test, the Python that runs tests\cross_check.py
#                      (default: the first python.exe on PATH, outside WindowsApps)
#   ... -Friends       a dev build with the Friends tab (TASK-313) in it, to test the kept
#                      code; refused with -Release. Only $ShipFriends below ships it.
#   ... -TestRun       a test build for the rig with --test-install, --test-remove,
#                      --test-rally and --test-uninstall (src\TestRun.cs, TASK-402a,
#                      TASK-423); refused with -Release. Every other
#                      build fails if its exe holds a $TestRunTokens name (S402a-1).
#   ... -TestFeed http://127.0.0.1:<port>   with -TestRun and -ReleaseRepo only: update
#                      checks read the self-update kit's feed there instead of GitHub
#                      (TASK-176, tools\release\selfupdate_kit.py). Kept in
#                      BuildInfo.TestFeedBase, which only a -TestRun build has.
#
# Co-op install (TASK-197): the launcher installs the mod itself (src\StubInstall.cs,
# a port of tools\inject_mod.py's stub mode); players need no Python. Its payload is
# copied next to the exe: mod\**.lua minus the dead code a release leaves out
# ($notShipped), mod\assets\*.png (raw bytes), and stub\main.lua + stub\overlay.lua
# (from tools\stub). Each file's SHA-256 is pinned into the exe (BuildInfo.PayloadPins); the launcher checks the bytes it
# packs against the pins every time and refuses a changed or missing file. No machine path
# goes into the exe.
#
# WebView2 SDK DLLs (Microsoft.Web.WebView2.Core.dll from lib\net462 and the x64
# WebView2Loader.dll) are looked for in: -WebView2Package, -WebView2Dir, the NuGet
# package cache (microsoft.web.webview2), then a Visual Studio install (dev builds
# only: it is Visual Studio's own copy). The NuGet package's license covers
# redistribution. Whatever the source, both files must carry a valid Microsoft
# Authenticode signature AND match a SHA-256 pinned below, or the build stops.
[CmdletBinding()]
param(
    [switch]$Test,
    [switch]$Real,
    [switch]$Release,
    [string]$WebView2Package,
    [string]$WebView2Dir,
    [string]$Python,
    [string]$ReleaseRepo,
    [switch]$Friends,
    [switch]$TestRun,
    [string]$TestFeed
)
$ErrorActionPreference = 'Stop'
# TASK-379: the one switch for the Friends tab (TASK-313), off until Discord linking and Steam
# friends work. While it is $false a build has none of it: the C# behind `#if FRIENDS` is not
# compiled, and each "#if FRIENDS" ... "#endif FRIENDS" block in ui\ is cut from build\ui. The
# build then checks that neither the exe nor build\ui holds a friends name ($FriendsTokens).
# Set it to $true to ship the tab again.
$ShipFriends = $false
if ($Release -and $Friends) { throw "-Friends is for dev builds only; a release has the Friends tab only through `$ShipFriends in build.ps1" }
$withFriends = $ShipFriends -or $Friends
if ($Release -and $TestRun) { throw "-TestRun is for test builds only; a release never has the test flags (S402a-1)" }
# TASK-176: the kit's loopback feed, only in a -TestRun build, only http://127.0.0.1:<port>.
if ($PSBoundParameters.ContainsKey('TestFeed')) {
    if ($Release -or -not $TestRun) { throw "-TestFeed needs -TestRun; a release or a player's build never reads a test feed" }
    if (-not $ReleaseRepo) { throw "-TestFeed needs -ReleaseRepo (the feed serves that repo's releases)" }
    if ($TestFeed -cnotmatch '^http://127\.0\.0\.1:([1-9][0-9]{0,4})\z' -or [int]$Matches[1] -gt 65535) { throw "-TestFeed must be http://127.0.0.1:<port>" }
}
$here = $PSScriptRoot
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $here '..\..\..'))
# A release packs exactly one commit's files (TASK-315). tools\release\make_release.py copies
# them out of the commit, blob by blob, into a folder with no .git and runs this script there.
# In a checkout (a .git folder, or a worktree's .git file) the working tree's files, committed
# or not, would go in instead, so -Release refuses before anything is deleted or built.
if ($Release -and (Test-Path -LiteralPath (Join-Path $repoRoot '.git'))) {
    throw "-Release builds only from a commit copy, not from a checkout ($repoRoot has .git). Run: python -B tools\release\make_release.py"
}
$out = Join-Path $here 'build'
$obj = Join-Path $out 'obj'

# Accepted WebView2 SDK versions. Hashes are of the files in Microsoft's NuGet package
# Microsoft.Web.WebView2 <version> (lib\net462 and runtimes\win-x64\native). Visual
# Studio 2022's copies of 1.0.2903.40 are byte-identical. Add a version only after
# hashing the files from the official package.
$PinnedWebView2 = @{
    '1.0.2903.40' = @{
        Core   = '88A3B62F45225A811CDB85DF6DFD95C2BFF9A0E43E3B04F813B125EACA56CC9F'
        Loader = '462B36FD1BE6CA9F7563466A89E57C41EF4A4DEF3E0A84FA885D203AEA4A3AAF'
    }
}
$CoreEntry = 'lib/net462/Microsoft.Web.WebView2.Core.dll'
$LoaderEntry = 'runtimes/win-x64/native/WebView2Loader.dll'

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { throw "C# compiler not found at $csc (.NET Framework 4.8 is part of Windows 10 and 11)" }

if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Force $obj | Out-Null

function From-Package([string]$nupkg) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $dir = Join-Path $obj 'webview2-package'
    New-Item -ItemType Directory -Force $dir | Out-Null
    $zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $nupkg).Path)
    try {
        foreach ($name in @($CoreEntry, $LoaderEntry)) {
            $e = $zip.GetEntry($name)
            if (-not $e) { throw "$nupkg has no $name; is it the Microsoft.Web.WebView2 package?" }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($e, (Join-Path $dir (Split-Path $name -Leaf)), $true)
        }
    } finally { $zip.Dispose() }
    [pscustomobject]@{ Core = (Join-Path $dir 'Microsoft.Web.WebView2.Core.dll'); Loader = (Join-Path $dir 'WebView2Loader.dll'); Source = "NuGet package $nupkg"; Package = $true }
}

function Find-WebView2 {
    if ($WebView2Package) { return From-Package $WebView2Package }
    $cands = @()
    if ($WebView2Dir) { $cands += [pscustomobject]@{ Core = (Join-Path $WebView2Dir 'Microsoft.Web.WebView2.Core.dll'); Loader = (Join-Path $WebView2Dir 'WebView2Loader.dll'); Source = "folder $WebView2Dir"; Package = $false } }
    $nuget = Join-Path $env:USERPROFILE '.nuget\packages\microsoft.web.webview2'
    if (Test-Path $nuget) {
        Get-ChildItem $nuget -Directory | Sort-Object { [version]($_.Name -replace '-.*$', '') } -Descending | ForEach-Object {
            $cands += [pscustomobject]@{ Core = (Join-Path $_.FullName ($CoreEntry -replace '/', '\')); Loader = (Join-Path $_.FullName ($LoaderEntry -replace '/', '\')); Source = "NuGet cache $($_.FullName)"; Package = $true }
        }
    }
    if (-not $Release) {
        $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path $vswhere) {
            & $vswhere -all -prerelease -property installationPath | ForEach-Object {
                $pa = Join-Path $_ 'Common7\IDE\PrivateAssemblies'
                $cands += [pscustomobject]@{ Core = (Join-Path $pa 'Microsoft.Web.WebView2.Core.dll'); Loader = (Join-Path $pa 'WebView2Loader.dll'); Source = "Visual Studio $pa (dev builds only)"; Package = $false }
            }
        }
    }
    # The first source that has both files is used; if it fails the checks the build
    # stops rather than trying the next one.
    foreach ($c in $cands) {
        if ((Test-Path $c.Core) -and (Test-Path $c.Loader)) { return $c }
    }
    throw "WebView2 SDK DLLs not found. Pass -WebView2Package <Microsoft.Web.WebView2.<version>.nupkg> from nuget.org."
}

function Assert-WebView2($wv) {
    $version = (Get-Item $wv.Core).VersionInfo.FileVersion
    $pin = $PinnedWebView2[$version]
    if (-not $pin) { throw "WebView2 SDK $version from $($wv.Source) is not a pinned version; refusing it." }
    foreach ($kind in @('Core', 'Loader')) {
        $file = $wv.$kind
        $hash = (Get-FileHash -Algorithm SHA256 $file).Hash
        if ($hash -ne $pin[$kind]) { throw "$file has SHA-256 $hash, not the pinned $($pin[$kind]) for $version; refusing it." }
        $sig = Get-AuthenticodeSignature $file
        if ($sig.Status -ne 'Valid' -or -not $sig.SignerCertificate -or -not $sig.SignerCertificate.Subject.StartsWith('CN=Microsoft Corporation,')) {
            throw "$file is not validly signed by Microsoft ($($sig.Status)); refusing it."
        }
        Write-Host "  $kind $hash (signed: $($sig.SignerCertificate.Subject.Split(',')[0]))"
    }
    if ($Release -and -not $wv.Package) { throw "-Release takes the DLLs only from the Microsoft.Web.WebView2 NuGet package." }
}

$wv = Find-WebView2
Write-Host "WebView2 SDK $((Get-Item $wv.Core).VersionInfo.FileVersion) from $($wv.Source)"
Copy-Item $wv.Core, $wv.Loader $out
# Check the copies that ship (and that the exe is compiled against), not the originals.
$wv = [pscustomobject]@{ Core = (Join-Path $out 'Microsoft.Web.WebView2.Core.dll'); Loader = (Join-Path $out 'WebView2Loader.dll'); Source = $wv.Source; Package = $wv.Package }
Assert-WebView2 $wv
# Pinned into the exe too: it opens its window only beside these exact DLLs, else it runs
# setup (Setup.Needed, S257-1).
$wvCoreSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $wv.Core).Hash
$wvLoaderSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $wv.Loader).Hash

# The main.lua hash the co-op mod is made for (to tell "game updated" from "not installed").
$sha = ''
$srcJson = Join-Path $here '..\..\..\tools\game_src\main.lua.source.json'
if (Test-Path $srcJson) { $sha = (Get-Content $srcJson -Raw | ConvertFrom-Json).main_lua_bytecode_sha256 }
if ($sha -notmatch '^[0-9a-f]{64}$') { Write-Host 'No main.lua hash found: the launcher will not detect "game updated".'; $sha = '' }
function CsLit([string]$v) { if ($v) { '@"' + $v.Replace('"', '""') + '"' } else { 'null' } }
# The co-op payload, copied next to the exe and pinned: path (with '/') and SHA-256 pairs.
# CRLF becomes LF: the committed files are LF, and a checkout or `git archive` with
# core.autocrlf=true hands out CRLF, which would pin bytes that no release ships.
$payloadPins = @()
$latin1 = [System.Text.Encoding]::GetEncoding(28591)   # maps every byte to one char and back
function Add-Payload([string]$from, [string]$rel) {
    $dest = Join-Path $out ($rel -replace '/', '\')
    New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
    $bytes = [System.IO.File]::ReadAllBytes($from)
    $text = $latin1.GetString($bytes)
    if ($text.Contains("`r`n")) { $bytes = $latin1.GetBytes($text.Replace("`r`n", "`n")) }
    [System.IO.File]::WriteAllBytes($dest, $bytes)
    $script:payloadPins += @($rel, (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash)
}
foreach ($f in @('main.lua', 'overlay.lua')) {
    $from = Join-Path $repoRoot "tools\stub\$f"
    if (-not (Test-Path -LiteralPath $from)) { throw "tools\stub\$f not found: the launcher can't install co-op without the boot stub" }
    Add-Payload $from "stub/$f"
}
$modRoot = Join-Path $repoRoot 'mod'
# Never shipped, so never pinned: the launcher refuses an install with a pinned file missing.
# The same list as tools/release/export_public.py DEAD, AGENT_FILES and TEST_ONLY
# (tests\cross_check.py checks they agree).
$notShipped = @('mod/net/lockstep_old.lua', 'mod/net/steam_client.lua', 'mod/net/steam_host.lua',
                'mod/net/steam_messages_v2.lua', 'mod/ui/drawing_demo.lua')
# export_public TEST_ONLY: left out of every build but -TestRun, which the rig installs and
# needs the start gold (and --mp-fuse-hide's mask) from. Kept out of $notShipped on purpose:
# the rig reads that list to pick its install route. -Release never has -TestRun (line 68).
$testRunOnly = @('mod/autotest/start_gold.lua', 'mod/autotest/mount_mask.lua')
# TASK-441j: the rest of mod/autotest is test-run-only too, left out by rule (export_public.py
# test_only), all but the two files init.lua requires on every launch (AUTOTEST_RUNTIME, same
# list). Only a -TestRun build, the rig's, keeps the autotest so the rig can drive it.
$autotestRuntime = @('mod/autotest/config.lua', 'mod/autotest/crash.lua')
# The files the injector packs, minus those: mod\**\*.lua (an extension test, not -Filter,
# which also matches 8.3 names such as .luac).
Get-ChildItem -LiteralPath $modRoot -Recurse -File | Where-Object { $_.Extension -ieq '.lua' } | ForEach-Object {
    $rel = 'mod/' + $_.FullName.Substring($modRoot.Length + 1).Replace('\', '/')
    if ($rel -notmatch '^mod/[A-Za-z0-9_./ -]+$' -or $rel -match '(^|/)\.\.?(/|$)') { throw "unexpected mod file name: $rel" }
    if ($notShipped -contains $rel) { return }
    if (-not $TestRun -and $testRunOnly -contains $rel) { return }
    if (-not $TestRun -and $rel -like 'mod/autotest/*' -and $autotestRuntime -notcontains $rel) { return }
    Add-Payload $_.FullName $rel
}
# mod/assets/<name>.png: owner-made art (no game pixels; .gitignore lists each one). Copied
# byte for byte (no CRLF step: that would corrupt a binary) and pinned like the .lua files.
# StubInstall.PinPathOk takes only ^mod/assets/[a-z0-9_]+\.png$ (case-sensitive), at most
# MaxPayloadFile (4 MiB), with the 8-byte PNG signature; anything else fails the build.
$pngMagic = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
$maxPayloadFile = 4 * 1024 * 1024   # StubInstall.MaxPayloadFile
function Add-PayloadBinary([string]$from, [string]$rel) {
    if ($rel -cnotmatch '^mod/assets/[a-z0-9_]+\.png\z') { throw "unexpected mod asset name: $rel (only mod/assets/[a-z0-9_]+.png)" }
    $bytes = [System.IO.File]::ReadAllBytes($from)
    if ($bytes.Length -gt $maxPayloadFile) { throw "$rel is $($bytes.Length) bytes, over the launcher's $maxPayloadFile-byte limit" }
    if ($bytes.Length -lt 8) { throw "$rel is not a PNG image" }
    for ($i = 0; $i -lt 8; $i++) { if ($bytes[$i] -ne $pngMagic[$i]) { throw "$rel is not a PNG image" } }
    $dest = Join-Path $out ($rel -replace '/', '\')
    New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
    [System.IO.File]::WriteAllBytes($dest, $bytes)
    $script:payloadPins += @($rel, (Get-FileHash -Algorithm SHA256 -LiteralPath $dest).Hash)
}
# Every PNG under mod\, so one outside mod\assets fails the build (inject_mod._asset_files
# refuses it too).
Get-ChildItem -LiteralPath $modRoot -Recurse -File | Where-Object { $_.Extension -ieq '.png' } | Sort-Object FullName | ForEach-Object {
    Add-PayloadBinary $_.FullName ('mod/' + $_.FullName.Substring($modRoot.Length + 1).Replace('\', '/'))
}
if (-not ($payloadPins -contains 'mod/init.lua')) { throw "mod\init.lua not found" }
# Fail closed: a -TestRun build without the start gold would give runs that don't count.
if ($TestRun) { foreach ($t in $testRunOnly) { if (-not ($payloadPins -contains $t)) { throw "-TestRun build lacks $t" } } }
Write-Host "Co-op installer: built in, $($payloadPins.Count / 2) files pinned"

# One version for the launcher and the mod: the repo's VERSION file (release/docs/updates.md).
$versionFile = Join-Path $here '..\..\..\VERSION'
if (-not (Test-Path $versionFile)) { throw "VERSION not found at the repo root" }
$version = (Get-Content $versionFile -Raw).Trim()
if ($version -cnotmatch '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$') { throw "VERSION must be MAJOR.MINOR.PATCH, not '$version'" }
Write-Host "Version $version"

# The release feed: owner/name of the public GitHub repo, or none (update checks off).
# A release build is pinned to the public repo (TASK-186; asset links are pinned to it, S176-3).
$PublicReleaseRepo = 'tabsoverspacesdev/Project-Rally'
if ($Release) {
    if ($ReleaseRepo -and $ReleaseRepo -cne $PublicReleaseRepo) { throw "-Release checks only $PublicReleaseRepo for updates, not $ReleaseRepo" }
    $ReleaseRepo = $PublicReleaseRepo
}
$relOwner = $null; $relRepo = $null
if ($ReleaseRepo) {
    if ($ReleaseRepo -notmatch '^([A-Za-z0-9][A-Za-z0-9-]{0,38})/([A-Za-z0-9._-]{1,100})$' -or $Matches[2] -in @('.', '..')) { throw "-ReleaseRepo must be owner/name" }
    $relOwner = $Matches[1]; $relRepo = $Matches[2]
    Write-Host "Update checks: $(if ($TestFeed) { "test feed $TestFeed" } else { 'github.com' })/$ReleaseRepo"
} else { Write-Host 'Update checks: off (no -ReleaseRepo)' }

# The release signing key's public half. Updates are applied only when SHA256SUMS.txt carries
# a valid signature from it; while the file holds the placeholder, nothing is downloaded.
$keyFile = Join-Path $here '..\..\keys\release-signing.pub'
$relKey = $null
if (Test-Path $keyFile) {
    $line = Get-Content $keyFile | Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -First 1
    if ($line -and $line.Trim() -cne 'PLACEHOLDER') {
        try { $kb = [Convert]::FromBase64String($line.Trim()) } catch { throw "release/keys/release-signing.pub is not base64" }
        if ($kb.Length -ne 72 -or [System.Text.Encoding]::ASCII.GetString($kb, 0, 4) -cne 'ECS1' -or [BitConverter]::ToInt32($kb, 4) -ne 32) { throw "release/keys/release-signing.pub is not a P-256 public key blob" }
        $relKey = $line.Trim()
    }
}
if ($relKey) { Write-Host "Release key: $($relKey.Substring(0, 16))..." }
else {
    if ($Release -and $ReleaseRepo) { throw "A release build that checks for updates needs the real key in release/keys/release-signing.pub" }
    Write-Host 'Release key: placeholder (updates are found but never downloaded)'
}

Copy-Item (Join-Path $here 'ui') (Join-Path $out 'ui') -Recurse

# TASK-379: names only the Friends tab's code holds. Without $withFriends none may be in the
# exe (as UTF-8 or UTF-16 text) or in build\ui, or the build stops.
$FriendsTokens = @('FriendsPanel', 'SteamFriends', 'SteamHelper', 'InviteTicket', 'steam-helper', 'friends_', 'friends-col', '#if FRIENDS',
    '#endif FRIENDS', 'steamFriends', 'friendMutes', 'withfriends', 'loadFriends', 'friendsCol', 'friendsAct', 'friendsnote',
    'inviteCard', 'invite-card', 'FriendsCommand', 'HelperProcess', 'FRIENDS_', 'ShipFriends')
function Assert-NoFriends([string]$file) {
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($file))   # one char per byte
    foreach ($t in $FriendsTokens) {
        $wide = -join ($t.ToCharArray() | ForEach-Object { "$_" + [char]0 })
        if ($text.Contains($t) -or $text.Contains($wide)) { throw "$file holds '$t', but this build has no Friends tab (`$ShipFriends)" }
    }
}
# TASK-402a (S402a-1): names only src\TestRun.cs holds. Without -TestRun none may be in the exe.
# TestFeedBase (TASK-176): the loopback feed's name; BuildInfo has it only in a -TestRun build.
$TestRunTokens = @('TestRun', '--test-install', '--test-remove', '--test-rally', '--test-uninstall', 'TestFeedBase')
function Assert-NoTestRun([string]$file) {
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($file))   # one char per byte
    foreach ($t in $TestRunTokens) {
        $wide = -join ($t.ToCharArray() | ForEach-Object { "$_" + [char]0 })
        if ($text.Contains($t) -or $text.Contains($wide)) { throw "$file holds '$t', but only a -TestRun build may have the test flags" }
    }
}
# TASK-671: the rig's world build lives only in the test exe (tests\RigWorld.cs). No player or
# -TestRun exe may hold its switch or folder name.
# TASK-671 (f): the same for the shot run (tests\RigShots.cs) and its seams in src\, which only the
# test compile's define turns on.
$TestExeOnlyTokens = @('--rig-world', 'RigWorld', '_wcache', '--rig-shots', 'RigShots', '_lshots', 'RigAllow', 'RigStart', 'RigController')
function Assert-NoTestExeOnly([string]$file) {
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($file))   # one char per byte
    foreach ($t in $TestExeOnlyTokens) {
        $wide = -join ($t.ToCharArray() | ForEach-Object { "$_" + [char]0 })
        if ($text.Contains($t) -or $text.Contains($wide)) { throw "$file holds '$t', but only the test exe may have the rig's world build" }
    }
}
# Cuts each "#if FRIENDS" ... "#endif FRIENDS" block, marker lines included, from a page file.
# Line comments in .js ("// #if FRIENDS"), block comments in .css ("/* #if FRIENDS */"); no nesting.
function Remove-FriendsBlocks([string]$file) {
    $text = [System.IO.File]::ReadAllText($file)
    if (-not $text.Contains('#if FRIENDS')) { return }
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $keep = New-Object System.Collections.Generic.List[string]
    $in = $false
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*(//|/\*)\s*#if FRIENDS\b') { if ($in) { throw "nested #if FRIENDS in $file" }; $in = $true; continue }
        if ($line -match '^\s*(//|/\*)\s*#endif FRIENDS\b') { if (-not $in) { throw "#endif FRIENDS without #if in $file" }; $in = $false; continue }
        if (-not $in) { $keep.Add($line) }
    }
    if ($in) { throw "#if FRIENDS without #endif FRIENDS in $file" }
    [System.IO.File]::WriteAllText($file, ($keep -join $nl), (New-Object System.Text.UTF8Encoding($false)))
}
if (-not $withFriends) {
    foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $out 'ui') -Recurse -File)) { Remove-FriendsBlocks $f.FullName; Assert-NoFriends $f.FullName }
}
Write-Host "Friends tab: $(if ($withFriends) { 'in this build' } else { 'left out' })"

# The page's files, pinned into the exe: it opens its window only beside exactly these
# (Setup.Needed, S257-3). "ui/<path>" and SHA-256 pairs, hashed from the copies that ship.
$uiOut = (Resolve-Path (Join-Path $out 'ui')).Path
$uiPins = @()
foreach ($f in (Get-ChildItem -LiteralPath $uiOut -Recurse -File | Sort-Object FullName)) {
    $uiPins += @(('ui/' + $f.FullName.Substring($uiOut.Length + 1).Replace('\', '/')), (Get-FileHash -Algorithm SHA256 -LiteralPath $f.FullName).Hash)
}
if ($uiPins.Count -eq 0) { throw "ui\ is empty" }

$buildInfo = Join-Path $obj 'BuildInfo.cs'
$shaLit = if ($sha) { '"' + $sha + '"' } else { 'null' }
$pinsLit = 'new string[] { ' + (($payloadPins | ForEach-Object { CsLit $_ }) -join ', ') + ' }'
$uiPinsLit = 'new string[] { ' + (($uiPins | ForEach-Object { CsLit $_ }) -join ', ') + ' }'
# Only a -TestRun build has the name at all (Assert-NoTestRun scans every other exe for it).
$testFeedLine = if ($TestRun) { "`n    public const string TestFeedBase = $(CsLit $TestFeed);" } else { '' }
Set-Content -Encoding UTF8 $buildInfo @"
// Generated by build.ps1; not committed.
[assembly: System.Reflection.AssemblyVersion("$version.0")]
[assembly: System.Reflection.AssemblyFileVersion("$version.0")]
namespace CoopLauncher { internal static class BuildInfo {
    public const string Version = "$version";
    public const string ReleaseOwner = $(CsLit $relOwner);
    public const string ReleaseRepo = $(CsLit $relRepo);
    public const string ReleasePublicKey = $(CsLit $relKey);
    public const string ExpectedMainLuaSha256 = $shaLit;
    public const string WebView2CoreSha256 = "$wvCoreSha";
    public const string WebView2LoaderSha256 = "$wvLoaderSha";
    public static readonly string[] PayloadPins = $pinsLit;
    public static readonly string[] UiPins = $uiPinsLit;$testFeedLine
} }
"@

$src = Get-ChildItem (Join-Path $here 'src') -Filter *.cs | ForEach-Object { $_.FullName }
# v9 world map (the owner, 2026-12-21 23:44, TASK-699): his approved fill art, embedded; WorldCache pins its SHA-256.
$fillArt = Join-Path $here 'assets\world_fill_v5.png'
if (-not (Test-Path -LiteralPath $fillArt -PathType Leaf)) { throw "assets\world_fill_v5.png is missing" }
$fillRes = "-resource:$fillArt,world_fill_v5.png"
# The exe's icon, Rally logo #3 (owner 2026-12-24): owner-made art, 16 to 256 px frames.
$exeIcon = Join-Path $here 'assets\rally.ico'
if (-not (Test-Path -LiteralPath $exeIcon -PathType Leaf)) { throw "assets\rally.ico is missing" }
$refs = @('System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.Web.Extensions.dll', 'System.IO.Compression.dll', 'System.Security.dll', $wv.Core)
$common = @('-nologo', '-optimize+', '-platform:x64', '-warnaserror+', '-utf8output') + ($refs | ForEach-Object { "-r:$_" })
if ($withFriends) { $common += '-define:FRIENDS' }
if ($TestRun) { $common += '-define:TESTRUN' }

& $csc @common '-target:winexe' "-out:$(Join-Path $out 'CoopModLauncher.exe')" "-win32icon:$exeIcon" $fillRes $src $buildInfo
if ($LASTEXITCODE -ne 0) { throw "compile failed" }
if (-not $withFriends) { Assert-NoFriends (Join-Path $out 'CoopModLauncher.exe') }
if (-not $TestRun) { Assert-NoTestRun (Join-Path $out 'CoopModLauncher.exe') }
Assert-NoTestExeOnly (Join-Path $out 'CoopModLauncher.exe')
Write-Host "Test flags: $(if ($TestRun) { 'in this build (-TestRun, never for players)' } else { 'left out' })"
# The offline copy for the Changelog tab.
$changelog = Join-Path $here '..\..\..\CHANGELOG.md'
if (Test-Path $changelog) { Copy-Item $changelog (Join-Path $out 'CHANGELOG.md') }
Write-Host "Built $(Join-Path $out 'CoopModLauncher.exe')"

if ($Test) {
    # Every test writes temp files only in the repo's test temp folder (git-ignored), the one
    # tools/run_tests.py picks: studio\test-reports\_tmp, or .test-tmp in a copy without studio\.
    # TEMP, TMP and TMPDIR point there for the test compiles, the test exe and cross_check,
    # then go back. The test exe and TASK-260's Python guard refuse any other temp folder.
    $testTmp = if (Test-Path -LiteralPath (Join-Path $repoRoot 'studio') -PathType Container) {
        Join-Path $repoRoot 'studio\test-reports\_tmp' } else { Join-Path $repoRoot '.test-tmp' }
    New-Item -ItemType Directory -Force $testTmp | Out-Null
    $savedTmp = @{}
    foreach ($n in @('TEMP', 'TMP', 'TMPDIR')) {
        $savedTmp[$n] = [Environment]::GetEnvironmentVariable($n, 'Process')
        [Environment]::SetEnvironmentVariable($n, $testTmp, 'Process')
    }
    try {
        $lib = $src | Where-Object { (Split-Path $_ -Leaf) -notin @('Program.cs', 'MainForm.cs', 'Launcher.cs') }
        $testExe = Join-Path $obj 'LauncherTests.exe'
        $fakeSrc = @((Join-Path $here 'tests\FakeInjector.cs'), (Join-Path $here 'tests\FakeGame.cs'), (Join-Path $here 'src\FusedZip.cs'))
        & $csc @common '-target:exe' "-out:$(Join-Path $obj 'FakeInjector.exe')" $fakeSrc
        if ($LASTEXITCODE -ne 0) { throw "fake injector compile failed" }
        & $csc @common '-define:RIG_SHOTS' '-target:exe' "-out:$testExe" $fillRes $lib (Join-Path $here 'src\MainForm.cs') (Join-Path $here 'src\Launcher.cs') $buildInfo (Join-Path $here 'tests\Tests.cs') (Join-Path $here 'tests\FakeGame.cs') (Join-Path $here 'tests\FakeFeed.cs') (Join-Path $here 'tests\SelfUpdateTests.cs') (Join-Path $here 'tests\StubInstallTests.cs') (Join-Path $here 'tests\SetupTests.cs') (Join-Path $here 'tests\AddonsTests.cs') (Join-Path $here 'tests\FuseTests.cs') (Join-Path $here 'tests\WorldTests.cs') (Join-Path $here 'tests\RigWorld.cs') (Join-Path $here 'tests\RigShots.cs')
        if ($LASTEXITCODE -ne 0) { throw "test compile failed" }
        $targs = @()
        if ($Real) { $targs = @('--real-copy', '--detect', '--art', '--status') }
        & $testExe @targs
        if ($LASTEXITCODE -ne 0) { throw "tests failed" }
        # The port against the Python injector, on the same fake exes (TASK-197). A public clone
        # has no tests\cross_check.py (the export ships only the .cs tests), so there it is skipped.
        $crossCheck = Join-Path $here 'tests\cross_check.py'
        if (-not (Test-Path -LiteralPath $crossCheck) -or -not (Test-Path -LiteralPath (Join-Path $repoRoot 'tools\inject_mod.py'))) {
            Write-Host "cross-check skipped (not in this tree)"
        } else {
            if ($Python) { $py = (Resolve-Path $Python).Path }
            else {
                $py = Get-Command python.exe -CommandType Application -ErrorAction SilentlyContinue |
                    Where-Object { $_.Source -notmatch '\\WindowsApps\\' } | Select-Object -First 1 -ExpandProperty Source
            }
            if (-not $py) { throw "no Python found for tests\cross_check.py (pass -Python)" }
            & $py -B -I $crossCheck $testExe
            if ($LASTEXITCODE -ne 0) { throw "cross-check with the Python injector failed" }
        }
    }
    finally { foreach ($n in $savedTmp.Keys) { [Environment]::SetEnvironmentVariable($n, $savedTmp[$n], 'Process') } }
}
