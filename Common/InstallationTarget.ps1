#Requires -Version 5.1
# Shared destination detection for install.ps1 and update.ps1.
# This module reads installation state without executing it or changing location.

# Validate managed relative paths before using an inventory for detection or removal.
function Test-PSWinKitInstallFileName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name) -or [IO.Path]::IsPathRooted($Name)) { return $false }
    if ($Name -match '[:*?"<>|\x00-\x1f]' -or $Name -match '(?:^|[\\/])\.{1,2}(?:[\\/]|$)') { return $false }
    if ($Name -match '(?:^|[\\/])\.' -or $Name -match '[\\/]$') { return $false }
    if ($Name -match '(?:^|[\\/])[^\\/]*[. ](?:[\\/]|$)') { return $false }
    return $true
}

function Test-PSWinKitInstallation {
    param([Parameter(Mandatory = $true)][string]$Directory)

    $manifest = Join-Path $Directory 'install.psd1'
    try {
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf -ErrorAction Stop)) { return $false }
        $state = Import-PowerShellDataFile -LiteralPath $manifest -ErrorAction Stop
        if ($state -isnot [hashtable] -or -not $state.ContainsKey('installed-files')) { return $false }
        $files = $state['installed-files']
        if ($files -isnot [array] -or $files.Count -eq 0) { return $false }
        # Older inventories may have no version section; empty commit metadata is valid.
        if ($state.ContainsKey('install-info') -and $state['install-info'] -isnot [hashtable]) { return $false }
        $names = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($name in $files) {
            if ($name -isnot [string] -or -not (Test-PSWinKitInstallFileName -Name $name) -or
                $name -ieq 'install.psd1' -or $name -ieq 'install.ps1' -or -not $names.Add($name)) {
                return $false
            }
        }
        # update.ps1 is installed by the current and legacy installers. Its presence
        # in the inventory identifies a PSWinKit installation, even if files are missing.
        return $names.Contains('update.ps1')
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        return $false
    }
}

function Resolve-PSWinKitInstallDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item -isnot [IO.DirectoryInfo]) {
        throw "Installation destination must be an existing filesystem directory: $Path"
    }
    # FullName normalizes relative paths and PowerShell-qualified filesystem paths.
    return [string]$item.FullName
}

function Resolve-PSWinKitInstallTarget {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptRoot,
        [string]$TargetPath
    )

    # The updater's explicit destination must not be silently replaced by a fallback.
    if (-not [string]::IsNullOrEmpty($TargetPath)) {
        return (Resolve-PSWinKitInstallDirectory -Path $TargetPath)
    }

    $root = Resolve-PSWinKitInstallDirectory -Path $ScriptRoot
    if (Test-PSWinKitInstallation -Directory $root) { return $root }

    $current = Resolve-PSWinKitInstallDirectory -Path (Get-Location).Path
    if (Test-PSWinKitInstallation -Directory $current) { return $current }

    # Initial installation or the legacy updater: preserve the working-directory target.
    return $current
}
