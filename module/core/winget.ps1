# jdm - core/winget.ps1
# Wraps winget search and install commands

function Search-Winget {
    param(
        [Parameter(Mandatory)] [string] $Query
    )

    Write-Step "Searching for '$Query'..."

    $env:WINGET_DISABLE_PROGRESS_BAR = "1"
    $raw = winget search $Query --source winget --accept-source-agreements 2>&1

    if ($raw -match "No package found" -or $raw -match "No results found") {
        return @()
    }

    $results = @()
    $lines = $raw -split "`n"
    $parsing = $false

    foreach ($line in $lines) {
        $trimmed = $line.Trim()

        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        if ($trimmed -match "^\s*-\s*$") { continue }

        if ($trimmed -match "^-{5,}") {
            $parsing = $true
            continue
        }

        if (-not $parsing) { continue }

        if ($trimmed -match "([\w]+\.[\w]+\.[\w.]+)") {
            $id = $matches[1].Trim()
            $name = $trimmed -replace "\s+$id.*", "" | ForEach-Object { $_.Trim() }

            $results += [PSCustomObject]@{
                Name    = $name
                Id      = $id
                Version = "unknown"
            }
        }
    }

    return $results
}

function Filter-JDK {
    param(
        [Parameter(Mandatory)] [array] $Results
    )

    return $Results | Where-Object { $_.Id -match "JDK" -or $_.Name -match "JDK" }
}

function Build-Query {
    param([string] $UserQuery)
    $query = $UserQuery -replace "-", "."
    return $query.Trim()
}

function Get-VendorFromId {
    param(
        [Parameter(Mandatory)] [string] $Id
    )

    if ($Id -match "Temurin") { return "temurin" }
    if ($Id -match "Corretto") { return "corretto" }
    if ($Id -match "Zulu") { return "azul" }
    if ($Id -match "Microsoft") { return "microsoft" }

    $parts = $Id -split "\."
    if ($parts.Count -ge 2) { return $parts[1].ToLower() }

    return "unknown"
}

function Get-VersionFromId {
    param(
        [Parameter(Mandatory)] [string] $Id
    )

    if ($Id -match "\.(\d+)(?:\.|$)") {
        return $matches[1]
    }

    return "unknown"
}

function Get-RegistryKey {
    param(
        [Parameter(Mandatory)] [PSCustomObject] $Result
    )

    $vendor = Get-VendorFromId  -Id $Result.Id
    $version = Get-VersionFromId -Id $Result.Id

    # ADR-0001: Use dot format for version keys
    return "$vendor.$version"
}

# ── Shared IDE exclude helpers (DRY: reused by snapshot + cleanup) ──
function Get-IdeExcludePatterns {
    # Paths to exclude (IDE bundled runtimes)
    return @(
        "IntelliJ",
        "PyCharm",
        "WebStorm",
        "PhpStorm",
        "GoLand",
        "Rider",
        "CLion",
        "DataGrip",
        "DataSpell",
        "Android Studio",
        "\jbr",
        "\jre"
    )
}

function Test-IsIdeRuntime {
    param(
        [Parameter(Mandatory)] [string] $Path
    )

    foreach ($pattern in (Get-IdeExcludePatterns)) {
        if ($Path -like "*$pattern*") {
            return $true
        }
    }

    return $false
}

# ── Snapshot all java.exe paths currently on disk ────────────
function Get-JavaSnapshot {
    $searchRoots = @(
        "$env:ProgramFiles",
        "${env:ProgramFiles(x86)}",
        "$env:LOCALAPPDATA",
        "$env:APPDATA"
    )

    $snapshot = @{}

    foreach ($root in $searchRoots) {
        if (-not (Test-Path $root)) { continue }

        $hits = Get-ChildItem -Path $root -Filter "java.exe" -Recurse -ErrorAction SilentlyContinue
        foreach ($hit in $hits) {
            $jdkRoot = $hit.Directory.Parent.FullName

            # Skip IDE bundled JBRs
            if (Test-IsIdeRuntime -Path $jdkRoot) { continue }

            $snapshot[$jdkRoot] = $true
        }
    }

    return $snapshot
}

# Read the identity reported by a JDK itself so an existing path can be
# matched to the package winget says is already installed.
function Get-JavaIdentity {
    param(
        [Parameter(Mandatory)] [string] $Path
    )

    $javaExe = Join-Path $Path "bin\java.exe"
    if (-not (Test-Path $javaExe)) { return $null }

    try {
        $javaOutput = @(& $javaExe -XshowSettings:properties -version 2>&1)
        if ($LASTEXITCODE -ne 0) { return $null }

        $output = @($javaOutput | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) {
                $_.Exception.Message
            }
            else {
                [string] $_
            }
        }) -join "`n"
    }
    catch {
        return $null
    }

    $vendorMatch = [regex]::Match($output, '(?m)^\s*java\.vendor\s*=\s*(.+?)\s*$')
    $versionMatch = [regex]::Match($output, '(?m)^\s*java\.version\s*=\s*(.+?)\s*$')
    if (-not $vendorMatch.Success -or -not $versionMatch.Success) { return $null }

    $reportedVersion = $versionMatch.Groups[1].Value.Trim()
    if ($reportedVersion -match '^1\.(\d+)\.') {
        $majorVersion = $matches[1]
    }
    elseif ($reportedVersion -match '^(\d+)') {
        $majorVersion = $matches[1]
    }
    else {
        return $null
    }

    return [PSCustomObject]@{
        Vendor       = $vendorMatch.Groups[1].Value.Trim()
        MajorVersion = $majorVersion
    }
}

function Test-JavaIdentityMatchesPackage {
    param(
        [Parameter(Mandatory)] [string] $Id,
        [Parameter()] [AllowNull()] [PSCustomObject] $Identity
    )

    if (-not $Identity) { return $false }

    $expectedVendor = Get-VendorFromId -Id $Id
    $expectedVersion = Get-VersionFromId -Id $Id
    if ($expectedVersion -eq "unknown") { return $false }

    $vendorPattern = switch ($expectedVendor) {
        "temurin"   { 'Eclipse Adoptium|AdoptOpenJDK' }
        "corretto"  { 'Amazon(\.com)? Inc\.|Amazon Corretto' }
        "azul"      { 'Azul Systems, Inc\.|Azul' }
        "microsoft" { 'Microsoft' }
        default     { return $false }
    }

    return ($Identity.Vendor -match $vendorPattern) -and
           ([string]$Identity.MajorVersion -eq $expectedVersion)
}

function Install-WithWinget {
    param(
        [Parameter(Mandatory)] [string] $Id
    )

    # Check if winget is available
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Fail "winget is not installed or not in PATH"
        Write-Host "      Please install App Installer from Microsoft Store" -ForegroundColor Yellow
        return $false
    }

    Write-Step "Installing $Id via winget..."

    # Snapshot existing java installations BEFORE install
    Write-Step "Scanning existing Java installations..."
    $before = Get-JavaSnapshot

    # Install in a dedicated terminal so winget shows progress bars properly
    Write-Step "Launching winget installer..."
    Write-Host ""

    $proc = Start-Process -FilePath "winget" `
        -ArgumentList @("install", $Id,
            "--source", "winget",
            "--accept-package-agreements",
            "--accept-source-agreements") `
        -Wait -PassThru

    if ($proc.ExitCode -ne 0) {
        # 0x8A15001B = package already installed, no update available
        if ($proc.ExitCode -eq -1978335189) {
            Write-Ok "Package is already installed and up to date"

            # Match the detected JDKs by their own reported vendor and version;
            # never assume an unrelated or sole Java installation is this package.
            $existingPaths = @(
                foreach ($path in $before.Keys) {
                    $identity = Get-JavaIdentity -Path $path
                    if (Test-JavaIdentityMatchesPackage -Id $Id -Identity $identity) {
                        $path
                    }
                }
            )
            if ($existingPaths.Count -ne 1) {
                Write-Fail "Could not uniquely match an existing JDK path to '$Id'. Found $($existingPaths.Count) matching installations."
                return $false
            }

            $tmpDir = "$env:USERPROFILE\.jdm\tmp"
            if (-not (Test-Path $tmpDir)) {
                New-Item -ItemType Directory $tmpDir -Force | Out-Null
            }
            Set-Content "$tmpDir\last_install_path.txt" $existingPaths[0]

            return $true
        }
        Write-Fail "winget install failed with exit code $($proc.ExitCode)"
        return $false
    }

    Write-Ok "Winget install completed"

    # Snapshot AFTER install and find what's new
    Write-Step "Detecting new installation..."
    $after = Get-JavaSnapshot

    $newPaths = @($after.Keys | Where-Object { -not $before.ContainsKey($_) })

    if ($newPaths.Count -ne 1) {
        Write-Fail "Could not uniquely identify the new JDK installation. Found $($newPaths.Count) new Java paths."
        return $false
    }

    $realPath = $newPaths[0]
    Write-Ok "Detected new JDK at: $realPath"

    # Write real path to marker file for install.ps1 to read
    $tmpDir = "$env:USERPROFILE\.jdm\tmp"
    if (-not (Test-Path $tmpDir)) {
        New-Item -ItemType Directory $tmpDir -Force | Out-Null
    }
    Set-Content "$tmpDir\last_install_path.txt" $realPath

    return $true
}

# ── Uninstall a package via winget ──────────────────────────
function Uninstall-WithWinget {
    param(
        [Parameter(Mandatory)] [string] $Id
    )

    # Check if winget is available
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Fail "winget is not installed or not in PATH"
        Write-Host "      Please install App Installer from Microsoft Store" -ForegroundColor Yellow
        return $false
    }

    Write-Step "Uninstalling $Id via winget..."

    $proc = Start-Process -FilePath "winget" `
        -ArgumentList @("uninstall", "--id", $Id,
            "--exact",
            "--source", "winget",
            "--silent",
            "--accept-source-agreements") `
        -Wait -PassThru

    if ($proc.ExitCode -ne 0) {
        Write-Fail "winget uninstall failed with exit code $($proc.ExitCode)"
        return $false
    }

    Write-Ok "Winget uninstall completed"
    return $true
}
