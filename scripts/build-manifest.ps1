<#
.SYNOPSIS
  Copy a clean GGO CE client build into ggoce-deploy and generate client/manifest.json.

.DESCRIPTION
  Default files are a conservative auto-update allowlist:
  runtime binaries, cuo.dll, ClassicUO.exe, version.txt, and the bundled kodia font.

  User-owned files are intentionally excluded:
  settings.json, Logs, Macros, Profiles, Screenshots, and *.pdb.

  Unchanged files come from the previous complete package (client/v<prev>/):
    - a required file missing from the build output (e.g. Fonts/kodia.ttf, which
      the NAOT build does not produce) is filled from it;
    - ClassicUO.exe is always taken from it, because the NAOT loader rebuilds with a
      different hash even when unchanged. Pass -UpdateLoader to ship the rebuilt loader.

.EXAMPLE
  .\scripts\build-manifest.ps1 `
    -BuildPath "C:\Users\USER\Desktop\CUO-GGOCE-Test\CUO-GGOCustomEdition-v1.4.2" `
    -Version "1.4.2" `
    -Notes "Official ClassicUO multi reading fix + GGO CE v1.4.2"
#>

param(
    [Parameter(Mandatory=$true)][string]$BuildPath,
    [Parameter(Mandatory=$true)][string]$Version,
    [string]$Notes = "",
    [string[]]$Include,
    [switch]$UpdateLoader
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot 'client-package.ps1')
if (-not $Include) {
    $Include = @(Get-RequiredClientFiles | Where-Object { $_ -ne 'version.txt' }) + @(Get-OptionalClientPatterns)
}

function To-NormalizedRelativePath([string]$Path) {
    return ($Path -replace "\\", "/").TrimStart("/")
}

function Write-Utf8NoBomLf([string]$Path, [string]$Content) {
    $normalized = $Content.Replace("`r`n", "`n").Replace("`r", "`n")
    [System.IO.File]::WriteAllText($Path, $normalized, [System.Text.UTF8Encoding]::new($false))
}

if (-not (Test-Path -LiteralPath $BuildPath -PathType Container)) {
    throw "BuildPath is not a directory: $BuildPath"
}

$resolvedBuildPath = (Resolve-Path -LiteralPath $BuildPath).Path
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
$clientDir = Join-Path $repoRoot "client"
$versionDir = Join-Path $clientDir "v$Version"
$manifestPath = Join-Path $clientDir "manifest.json"

Write-Host "==> Build:    $resolvedBuildPath" -ForegroundColor Cyan
Write-Host "==> Version:  v$Version" -ForegroundColor Cyan
Write-Host "==> Target:   $versionDir" -ForegroundColor Cyan

$prev = Get-PreviousVersionDir $clientDir $Version
if ($prev) {
    Write-Host "==> Reuse:    v$($prev.Name) (previous complete package)" -ForegroundColor Cyan
}
$reused = @(Get-ReusedClientFiles)

$fileMap = @{}

foreach ($entry in $Include) {
    $normalized = To-NormalizedRelativePath $entry
    $localPattern = $normalized -replace "/", [System.IO.Path]::DirectorySeparatorChar
    $fullPattern = Join-Path $resolvedBuildPath $localPattern

    if ($normalized.Contains("*") -or $normalized.Contains("?")) {
        $root = $resolvedBuildPath
        $matches = @(Get-ChildItem -Path $fullPattern -File -ErrorAction SilentlyContinue)
        # Not in this build (e.g. content folders the NAOT build never outputs): carry over from the previous package
        if ($matches.Count -eq 0 -and $prev) {
            $matches = @(Get-ChildItem -Path (Join-Path $prev.Path $localPattern) -File -ErrorAction SilentlyContinue)
            if ($matches.Count -gt 0) {
                $root = $prev.Path
                Write-Host "  = $normalized ($($matches.Count) files) not in build output; carried over from v$($prev.Name)" -ForegroundColor Yellow
            }
        }
        foreach ($match in $matches) {
            $rel = [System.IO.Path]::GetRelativePath($root, $match.FullName)
            $rel = To-NormalizedRelativePath $rel
            $fileMap[$rel] = $match.FullName
        }
        continue
    }

    $prevFile = $null
    if ($prev) {
        $prevFile = Join-Path $prev.Path ($normalized -replace "/", [System.IO.Path]::DirectorySeparatorChar)
    }

    if ($prevFile -and -not $UpdateLoader -and $reused -ccontains $normalized) {
        Write-Host "  = $normalized reused from v$($prev.Name) (pass -UpdateLoader to ship the rebuilt one)" -ForegroundColor Yellow
        $fileMap[$normalized] = $prevFile
        continue
    }

    if (-not (Test-Path -LiteralPath $fullPattern -PathType Leaf)) {
        # cuo.dll carries this release's code and version; never ship the old one.
        if ($normalized -eq 'cuo.dll') {
            throw "Required release file is missing: cuo.dll (the build output must contain the new cuo.dll)"
        }
        if (-not $prevFile -or -not (Test-Path -LiteralPath $prevFile -PathType Leaf)) {
            throw "Required release file is missing: $normalized (not in the build output, and not in a previous complete package)"
        }
        Write-Host "  = $normalized not in build output; filled from v$($prev.Name)" -ForegroundColor Yellow
        $fileMap[$normalized] = $prevFile
        continue
    }

    $fileMap[$normalized] = (Resolve-Path -LiteralPath $fullPattern).Path
}

if ($fileMap.Count -eq 0) {
    throw "No files matched Include list."
}

# Validate the complete source inventory before replacing an existing package.
Assert-ClientPackageComplete -Paths (@($fileMap.Keys) + @('version.txt'))

if (Test-Path -LiteralPath $versionDir) {
    Write-Host "Existing $versionDir found; replacing it" -ForegroundColor Yellow
    Remove-Item -LiteralPath $versionDir -Recurse -Force
}
New-Item -ItemType Directory -Path $versionDir | Out-Null

$entries = @()
foreach ($relPath in ($fileMap.Keys | Sort-Object)) {
    $source = $fileMap[$relPath]
    $dest = Join-Path $versionDir ($relPath -replace "/", [System.IO.Path]::DirectorySeparatorChar)
    $destDir = Split-Path -Parent $dest

    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir | Out-Null
    }

    Copy-Item -LiteralPath $source -Destination $dest -Force
    $item = Get-Item -LiteralPath $dest
    $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLower()

    $entries += [PSCustomObject]@{
        path = $relPath
        size = $item.Length
        sha256 = $hash
    }

    Write-Host ("  + {0,-55} {1,10} bytes  sha256={2}..." -f $relPath, $item.Length, $hash.Substring(0,12)) -ForegroundColor Gray
}

$versionTxt = Join-Path $versionDir "version.txt"
Write-Utf8NoBomLf $versionTxt $Version
$vItem = Get-Item -LiteralPath $versionTxt
$vHash = (Get-FileHash -LiteralPath $versionTxt -Algorithm SHA256).Hash.ToLower()
$entries += [PSCustomObject]@{
    path = "version.txt"
    size = $vItem.Length
    sha256 = $vHash
}
Write-Host ("  + version.txt                                             {0,10} bytes  sha256={1}..." -f $vItem.Length, $vHash.Substring(0,12)) -ForegroundColor Gray

$baseUrl = "https://raw.githubusercontent.com/gu2tarman/ggoce-deploy/main/client/v$Version/"
$manifest = [ordered]@{
    version = $Version
    released = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    notes = $Notes
    base_url = $baseUrl
    files = $entries
}

$json = $manifest | ConvertTo-Json -Depth 5
Write-Utf8NoBomLf $manifestPath $json

Write-Host ""
Write-Host "==> manifest created: $manifestPath" -ForegroundColor Green
Write-Host "==> files: $($entries.Count), total size: $([math]::Round(($entries | Measure-Object size -Sum).Sum / 1MB, 2)) MB" -ForegroundColor Green
Write-Host ""
Write-Host "Next:" -ForegroundColor Cyan
Write-Host "  .\scripts\release.ps1 notice -Channel ggouo -Title `"GGO CE $Version 패치노트`" -BodyMd `"## GGO CE $Version 패치노트...`"" -ForegroundColor White
Write-Host "  .\scripts\release.ps1 verify -Deep" -ForegroundColor White
Write-Host "  .\scripts\release.ps1 stage" -ForegroundColor White
