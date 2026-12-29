# Zpi native Windows installer (PowerShell 7+ or Windows PowerShell)
# Usage:
#   irm https://zpiagent.com/install.ps1 | iex
#   $env:ZPI_VERSION="0.6.5"; irm https://zpiagent.com/install.ps1 | iex
$ErrorActionPreference = 'Stop'

$Repo = if ($env:ZPI_REPO) { $env:ZPI_REPO } else { 'syuchua/zpi' }
$Arch = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
    'X64'   { 'windows-x64' }
    'Arm64' { 'windows-arm64' }
    default { throw "Unsupported Windows architecture: $([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)" }
}

$Channel = if ($env:ZPI_CHANNEL) { $env:ZPI_CHANNEL } else { 'stable' }
if ($Channel -notin @('stable', 'nightly')) { throw 'Expected ZPI_CHANNEL=stable or nightly' }
$CommandName = if ($Channel -eq 'nightly') { 'zpi-nightly' } else { 'zpi' }
if ($env:ZPI_VERSION) {
    $Version = $env:ZPI_VERSION.Trim().TrimStart('v')
} elseif ($Channel -eq 'nightly') {
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/tags/nightly" -Headers @{ 'User-Agent' = 'zpi-installer' }
    if ($release.tag_name -cne 'nightly' -or -not $release.prerelease -or
        $release.name -cnotmatch '^Zpi Nightly v(.+)$') { throw 'Invalid nightly release' }
    $Version = $Matches[1]
} else {
    Write-Host "Resolving latest Zpi release from github.com/$Repo..."
    $release = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'zpi-installer' }
    if (-not $release.tag_name) { throw 'Could not determine latest release tag.' }
    $Version = $release.tag_name.Trim().TrimStart('v')
}

if ($Channel -eq 'nightly') {
    if ($Version.Length -gt 64 -or $Version -cnotmatch '^\d+\.\d+\.\d+-nightly\.\d{8}\.[1-9]\d*\.g[0-9a-f]{12}$') {
        throw 'Invalid nightly version'
    }
} elseif ($Version -cnotmatch '^\d+\.\d+\.\d+(-[A-Za-z0-9.-]+)?$' -or $Version -match '-(pr|nightly)\.') {
    throw 'Invalid version for this channel'
}
$ReleaseName = "zpi-$Version-$Arch"
$ArchiveName = "$ReleaseName.zip"
$BaseUrl = if ($env:ZPI_BASE_URL) {
    $env:ZPI_BASE_URL.TrimEnd('/')
} elseif ($Channel -eq 'nightly') {
    "https://github.com/$Repo/releases/download/nightly"
} else {
    "https://github.com/$Repo/releases/download/v$Version"
}

$InstallRoot = if ($env:ZPI_INSTALL_ROOT) {
    $env:ZPI_INSTALL_ROOT
} else {
    Join-Path $env:LOCALAPPDATA 'Programs\zpi'
}
$BinDir = Join-Path $InstallRoot 'bin'
$OptDir = Join-Path $InstallRoot "opt\$CommandName"
New-Item -ItemType Directory -Force -Path $BinDir, $OptDir | Out-Null

$Stage = Join-Path $OptDir ("zpi-install-" + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $Stage | Out-Null

try {
    $ArchivePath = Join-Path $Stage $ArchiveName
    $ShaPath = Join-Path $Stage "$ArchiveName.sha256"

    Write-Host "Downloading $ArchiveName..."
    if ($BaseUrl.StartsWith('file://')) {
        $LocalDir = $BaseUrl.Substring('file://'.Length).TrimStart('/')
        Copy-Item -Path (Join-Path $LocalDir $ArchiveName) -Destination $ArchivePath -Force
        Copy-Item -Path (Join-Path $LocalDir "$ArchiveName.sha256") -Destination $ShaPath -Force
    } else {
        Invoke-WebRequest -Uri "$BaseUrl/$ArchiveName" -OutFile $ArchivePath
        Invoke-WebRequest -Uri "$BaseUrl/$ArchiveName.sha256" -OutFile $ShaPath
    }

    $ShaLine = (Get-Content -Path $ShaPath -Raw).Trim()
    $Parts = $ShaLine -split '\s+'
    if ($Parts.Count -lt 2 -or $Parts[1] -ne $ArchiveName) {
        throw "Invalid checksum file format: $ShaLine"
    }
    $ExpectedHash = $Parts[0].ToLowerInvariant()
    $ActualHash = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ActualHash -ne $ExpectedHash) {
        throw "SHA-256 mismatch for $ArchiveName (expected $ExpectedHash, got $ActualHash)"
    }
    Write-Host "Verified SHA-256: $ActualHash"

    $ExtractDir = Join-Path $Stage 'extract'
    Expand-Archive -Path $ArchivePath -DestinationPath $ExtractDir -Force

    $ExtractedRuntime = Join-Path $ExtractDir $ReleaseName
    $ExtractedBin = Join-Path $ExtractedRuntime 'bin\zpi.exe'
    if (-not (Test-Path -LiteralPath $ExtractedBin)) {
        throw "Release archive missing bin\zpi.exe"
    }

    if ((& $ExtractedBin --version).Trim() -ne "zpi $Version" -or $LASTEXITCODE -ne 0) {
        throw 'Release binary version mismatch'
    }
    foreach ($name in @('pi-sdk.mjs', 'ts-host.mjs', 'zpi-plugin-host.mjs')) {
        if (-not (Test-Path -LiteralPath (Join-Path $ExtractedRuntime "share\zpi\$name") -PathType Leaf)) {
            throw "Release archive missing share\zpi\$name"
        }
    }

    # Keep all moves on the same volume. Never replace the other channel's hosts.
    $DestRuntime = Join-Path $OptDir "$Version-$Arch"
    $Previous = Join-Path $Stage 'previous'
    $TargetExe = Join-Path $BinDir "$CommandName.exe"
    $OldExe = "$TargetExe.old"
    $NewExe = Join-Path $Stage 'new.exe'
    Copy-Item -LiteralPath $ExtractedBin -Destination $NewExe
    $MovedExe = $false
    $MovedRuntime = $false
    try {
        if (Test-Path -LiteralPath $DestRuntime) {
            Move-Item -LiteralPath $DestRuntime -Destination $Previous
        }
        Move-Item -LiteralPath $ExtractedRuntime -Destination $DestRuntime
        $MovedRuntime = $true
        if (Test-Path -LiteralPath $TargetExe) {
            Move-Item -LiteralPath $TargetExe -Destination $OldExe -Force
            $MovedExe = $true
        }
        Move-Item -LiteralPath $NewExe -Destination $TargetExe
    } catch {
        if ($MovedExe) { Move-Item -LiteralPath $OldExe -Destination $TargetExe }
        if ($MovedRuntime) { Move-Item -LiteralPath $DestRuntime -Destination $ExtractedRuntime }
        if (Test-Path -LiteralPath $Previous) { Move-Item -LiteralPath $Previous -Destination $DestRuntime }
        throw
    }

    # Add BinDir to User PATH if not already present.
    $UserPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $Entries = @()
    if ($UserPath) { $Entries = $UserPath -split ';' | Where-Object { $_ -ne '' } }
    $AlreadyInPath = $false
    foreach ($e in $Entries) {
        if ($e.TrimEnd('\').Equals($BinDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            $AlreadyInPath = $true
            break
        }
    }
    if (-not $AlreadyInPath) {
        $NewPath = if ($UserPath) { "$UserPath;$BinDir" } else { $BinDir }
        [Environment]::SetEnvironmentVariable('Path', $NewPath, 'User')
        $env:Path = "$BinDir;$env:Path"
        Write-Host "Added $BinDir to User PATH (restart open terminals to pick it up)."
    }

    $InstalledVer = (& $TargetExe --version).Trim()
    Write-Host "Installed $InstalledVer to $TargetExe"
    Write-Host "Run '$CommandName doctor' to check your environment."
} finally {
    Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue
}
