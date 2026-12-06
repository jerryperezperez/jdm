# jdm - commands/install.ps1
# Orchestrates the full install flow

. "$PSScriptRoot\..\core\winget.ps1"
. "$PSScriptRoot\..\core\registry.ps1"
. "$PSScriptRoot\..\core\symlink.ps1"

function Invoke-Install {
    param(
        [Parameter(Mandatory)] [string] $UserInput,
        [switch] $Force
    )

    Write-Title "jdm install $UserInput"
    Write-Host ""

    # Step 1: Build search query
    $query = Build-Query -UserQuery $UserInput
    $results = Search-Winget -Query $query

    if ($results.Count -eq 0) {
        Write-Fail "No packages found for '$UserInput'. Check the name and try again."
        Write-Host ""
        Write-Host "  Examples:" -ForegroundColor Gray
        Write-Host "    jdm install temurin.21" -ForegroundColor Gray
        Write-Host "    jdm install corretto.17" -ForegroundColor Gray
        Write-Host "    jdm install azul.21" -ForegroundColor Gray
        return
    }

    # Step 2: Filter to JDK only
    $jdkResults = Filter-JDK -Results $results

    if ($jdkResults.Count -eq 0) {
        Write-Fail "No JDK packages found for '$UserInput'. Only JDK is supported."
        return
    }

    # Step 3: Let user pick if multiple results
    $selected = Select-Result -Results $jdkResults -Force:$Force

    if (-not $selected) {
        Write-Step "Installation cancelled."
        return
    }

    # Step 4: Build registry key and check if already installed
    $key = Get-RegistryKey -Result $selected

    if (Test-VersionInstalled -Key $key) {
        Write-Host ""
        Write-Host "  [!] '$key' is already installed." -ForegroundColor Yellow
        if ($Force) { $confirm = "y" } else { $confirm = Read-Host "  Reinstall? (y/n)" }
        if ($confirm -ne "y") {
            Write-Step "Skipping install."
            return
        }
    }

    # Step 5: Confirm with user before installing
    Write-Host ""
    Write-Host "  Package : $($selected.Name)" -ForegroundColor White
    Write-Host "  ID      : $($selected.Id)"   -ForegroundColor White
    Write-Host ""

    $confirm = if ($Force) { "y" } else { Read-Host "  Proceed with install? (y/n)" }
    if ($confirm -ne "y") {
        Write-Step "Installation cancelled."
        return
    }

    # Step 6: Run winget install
    # winget will install to Program Files; we detect the real path later
    Write-Host ""

    $success = Install-WithWinget -Id $selected.Id

    if (-not $success) {
        Write-Fail "Installation failed. Please try again."
        return
    }

    # Step 7: Read the real install path from the marker file
    $markerFile = "$env:USERPROFILE\.jdm\tmp\last_install_path.txt"
    if (-not (Test-Path $markerFile)) {
        Write-Fail "Could not determine install path."
        return
    }

    $realPath = Get-Content $markerFile -Raw
    $realPath = $realPath.Trim()
    Remove-Item $markerFile -Force -ErrorAction SilentlyContinue

    Write-Ok "JDK installed at: $realPath"

    # Step 8: Update registry with real path
    $currentBeforeInstall = Get-CurrentVersion
    $vendor = Get-VendorFromId  -Id $selected.Id
    $version = Get-VersionFromId -Id $selected.Id

    $registered = Add-Version `
        -Key         $key `
        -Result      $selected `
        -InstallPath $realPath `
        -Vendor      $vendor `
        -Version     $version

    if (-not $registered) {
        Write-Fail "Failed to update registry."
        return
    }

    # Step 9: Update symlink
    $shouldSwitch = $false
    $activated = $false

    if (-not $currentBeforeInstall) {
        $shouldSwitch = $true
    }
    else {
        Write-Host ""
        $switchAnswer = if ($Force) { "y" } else { Read-Host "  Set '$key' as current version? (y/n)" }
        $shouldSwitch = ($switchAnswer -eq "y")
    }

    if ($shouldSwitch) {
        $activated = Switch-Version -TargetPath $realPath
        if ($activated) {
            $currentUpdated = Set-CurrentVersion -Key $key
            if (-not $currentUpdated) {
                Write-Fail "Java was switched to '$key', but jdm could not save it as the current version. Restoring the previous Java version."

                $restored = $false
                if ($currentBeforeInstall) {
                    $previousEntry = Get-Version -Key $currentBeforeInstall
                    if ($previousEntry -and $previousEntry.path -and (Test-Path $previousEntry.path)) {
                        $restored = Switch-Version -TargetPath $previousEntry.path
                    }
                }

                if (-not $restored) {
                    Remove-CurrentSymlink
                    Remove-JdmJavaEnvironment
                    if ($currentBeforeInstall) {
                        Write-Fail "Could not restore the previous Java link. Run 'jdm use $currentBeforeInstall' to repair it."
                    }
                }
                $activated = $false
            }
        }
        else {
            Write-Fail "Installed '$key', but could not activate it because the current Java link was not updated."
        }
    }

    # Done
    Write-Host ""
    Write-Host "  [OK] Installed : $key" -ForegroundColor Green
    Write-Host "  [OK] Path      : $realPath" -ForegroundColor Green

    if ($activated) {
        Write-Host "  [OK] Active    : $key (current)" -ForegroundColor Green
        Write-Host ""
        Write-Host "  Open a new terminal and run: java -version" -ForegroundColor Cyan
    }
    elseif ($shouldSwitch) {
        Write-Host ""
        Write-Host "  Activation was not completed. Check the errors above, then run: jdm use $key" -ForegroundColor Yellow
    }
    else {
        Write-Host ""
        Write-Host "  To activate: jdm use $key" -ForegroundColor Cyan
    }

    Write-Host ""
}

function Select-Result {
    param(
        [Parameter(Mandatory)] [array] $Results,
        [switch] $Force
    )

    if ($Results.Count -eq 1) {
        return $Results[0]
    }

    if ($Force) {
        return $Results[0]
    }

    Write-Host ""
    Write-Host "  Found multiple matches:" -ForegroundColor Yellow
    Write-Host ""

    for ($i = 0; $i -lt $Results.Count; $i++) {
        $r = $Results[$i]
        Write-Host "    $($i + 1). $($r.Name)" -ForegroundColor White
        Write-Host "       $($r.Id)" -ForegroundColor Gray
    }

    Write-Host ""
    $choice = Read-Host "  Which one? (1-$($Results.Count)) or q to cancel"

    if ($choice -eq "q") { return $null }

    $index = [int]$choice - 1

    if ($index -lt 0 -or $index -ge $Results.Count) {
        Write-Fail "Invalid choice."
        return $null
    }

    return $Results[$index]
}
