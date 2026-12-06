# Spider CLI installer for Windows (PowerShell 5.1 or later).
#
#   irm https://spiderme.org/install.ps1 | iex
#
# With options:
#
#   & ([scriptblock]::Create((irm https://spiderme.org/install.ps1))) -Version 0.14.0
#   & ([scriptblock]::Create((irm https://spiderme.org/install.ps1))) -Version canary
#
# -Version     latest (default), a release (0.14.0 or v0.14.0), or canary:
#              build the CLI from the develop branch (needs git and zig).
# -InstallDir  where spider.exe goes (default: %LOCALAPPDATA%\Programs\spider);
#              it is added to the user's PATH.
# -NoPath      leave PATH as it is (the CLI keeps a project's release this way).

param(
    [string]$Version = "latest",
    [string]$InstallDir = "",
    [switch]$NoPath
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue" # the progress bar makes downloads much slower
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Repo = "llllOllOOll/spider"
$AssetName = "spider-windows-x86_64.tar.gz"
if ($InstallDir -eq "") { $InstallDir = Join-Path $env:LOCALAPPDATA "Programs\spider" }

function Info($msg) { Write-Host "[spider] $msg" -ForegroundColor Green }
function Fail($msg) { Write-Host "[spider] $msg" -ForegroundColor Red; throw $msg }

function Main {
    if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -eq "ARM64") {
        Fail "Spider's Windows build is for x86_64 only"
    }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    $temp = Join-Path ([IO.Path]::GetTempPath()) ("spider-" + [Guid]::NewGuid())
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        if ($Version -eq "canary" -or $Version -eq "develop") {
            $exe = Build-Canary $temp
        } else {
            $exe = Get-Release $temp
        }
        Install-Exe $exe
    } finally {
        Remove-Item -Recurse -Force $temp -ErrorAction SilentlyContinue
    }
    if (-not $NoPath) { Add-ToPath }
    Info "Installation complete! Run 'spider help' to get started."
}

# A release: the archive from GitHub, checked against the SHA-256 GitHub
# gives for it.
function Get-Release($temp) {
    if ($Version -eq "latest") {
        Info "Fetching latest version..."
        $release = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest"
    } else {
        $tag = "v" + $Version.TrimStart("v")
        try {
            $release = Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/tags/$tag"
        } catch {
            Fail "Spider $tag not found. Releases: https://github.com/$Repo/releases"
        }
    }
    $file = $release.assets | Where-Object { $_.name -eq $AssetName }
    if (-not $file) { Fail "Release $($release.tag_name) has no $AssetName" }

    Info "Installing Spider CLI $($release.tag_name)..."
    $archive = Join-Path $temp $AssetName
    Invoke-WebRequest -UseBasicParsing $file.browser_download_url -OutFile $archive
    if ($file.digest -and $file.digest.StartsWith("sha256:")) {
        $want = $file.digest.Substring(7)
        $got = (Get-FileHash -Algorithm SHA256 $archive).Hash.ToLower()
        if ($got -ne $want) { Fail "SHA-256 mismatch for $AssetName (expected $want, got $got): not installed" }
    } else {
        Fail "GitHub gives no SHA-256 for $AssetName of $($release.tag_name): not installed"
    }
    tar -xzf $archive -C $temp
    if ($LASTEXITCODE -ne 0) { Fail "Could not extract $AssetName" }
    $exe = Join-Path $temp "spider.exe"
    if (-not (Test-Path $exe)) { Fail "spider.exe not found in $AssetName" }
    return $exe
}

# The development channel: no prebuilt binary; the CLI built from develop.
function Build-Canary($temp) {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail "-Version canary needs git" }
    if (-not (Get-Command zig -ErrorAction SilentlyContinue)) { Fail "-Version canary needs zig: it builds the CLI from the develop branch" }
    Info "Building Spider CLI from the develop branch (a few minutes)..."
    $src = Join-Path $temp "spider"
    git clone --quiet --depth 1 --branch develop "https://github.com/$Repo.git" $src
    if ($LASTEXITCODE -ne 0) { Fail "Could not clone the develop branch" }
    Push-Location $src
    try {
        zig build -Doptimize=ReleaseSafe
        if ($LASTEXITCODE -ne 0) { Fail "zig build failed" }
    } finally {
        Pop-Location
    }
    return Join-Path $src "zig-out\bin\spider.exe"
}

# A running spider.exe cannot be overwritten, but it can be renamed: the
# old one moves aside (and is removed on the next install).
function Install-Exe($exe) {
    $dest = Join-Path $InstallDir "spider.exe"
    $old = Join-Path $InstallDir "spider.exe.old"
    Remove-Item -Force $old -ErrorAction SilentlyContinue
    if (Test-Path $dest) { Move-Item -Force $dest $old }
    Copy-Item $exe $dest
    Remove-Item -Force $old -ErrorAction SilentlyContinue
    Info "Spider CLI installed to $dest"
}

function Add-ToPath {
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    $parts = @()
    if ($userPath) { $parts = $userPath.Split(";") | Where-Object { $_ -ne "" } }
    if ($parts -notcontains $InstallDir) {
        [Environment]::SetEnvironmentVariable("Path", (($parts + $InstallDir) -join ";"), "User")
        Info "Added $InstallDir to your PATH (new terminals see it)"
    }
    if (($env:Path.Split(";")) -notcontains $InstallDir) { $env:Path = "$env:Path;$InstallDir" }
}

Main
