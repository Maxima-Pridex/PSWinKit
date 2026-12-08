#Requires -Version 5.1
# PSWinKit updater: check the latest GitHub commit, download a source ZIP and run install.ps1.
# File comparison, installation and removal of obsolete files belong to install.ps1.

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'Common\Common.ps1')
$utility = Start-Utility -ScriptPath $PSCommandPath
if ($null -eq $utility) { return }
$m = $utility.Messages

$owner = 'Maxima-Pridex'
$repository = 'PSWinKit'
$branch = 'main'
$apiUrl = "https://api.github.com/repos/$owner/$repository/commits/$branch"
$branchUrl = "https://github.com/$owner/$repository/archive/refs/heads/$branch.zip"
$noCacheHeaders = @{ 'Cache-Control' = 'no-cache'; 'Pragma' = 'no-cache' }
$apiHeaders = @{ 'User-Agent' = 'PSWinKit-Updater'; 'Accept' = 'application/vnd.github+json' }
$metadataSha = ''

# Validate managed relative paths before recognizing an installation inventory.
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
    param([Parameter(Mandatory = $true)][string]$ScriptRoot)

    $root = Resolve-PSWinKitInstallDirectory -Path $ScriptRoot
    if (Test-PSWinKitInstallation -Directory $root) { return $root }

    # The current directory is both the second candidate and the initial-install
    # fallback. Its inventory is checked below when reading the installed version.
    return (Resolve-PSWinKitInstallDirectory -Path (Get-Location).Path)
}

function Format-CommitVersion {
    param([string]$Commit, [string]$CommitDate)
    if ($Commit -notmatch '^[0-9a-fA-F]{40}$') { return $null }
    $date = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($CommitDate, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$date)) { return $null }
    return ('{0} ({1})' -f $date.ToLocalTime().ToString('G', [Globalization.CultureInfo]::CurrentCulture), $Commit.Substring(0, 8))
}

$tempDir = Join-Path $env:TEMP ('PSWinKit-Update-' + [guid]::NewGuid().ToString('N'))
$zip = Join-Path $tempDir 'source.zip'
$extract = Join-Path $tempDir 'unpacked'
$installerStarted = $false

try {
    $target = Resolve-PSWinKitInstallTarget -ScriptRoot $PSScriptRoot
    Write-Host ($m.Destination -f $target)
    $manifest = Join-Path $target 'install.psd1'
    $state = $null
    $installedVersion = $m.FirstInstallation
    if (Test-PSWinKitInstallation -Directory $target) {
        try {
            $state = Import-PowerShellDataFile -LiteralPath $manifest -ErrorAction Stop
            if ($state -is [hashtable] -and $state.ContainsKey('install-info')) {
                $installedVersion = $m.UnknownVersion
                $info = $state['install-info']
                if ($info -is [hashtable]) {
                    $formatted = Format-CommitVersion -Commit ([string]$info['Commit']) -CommitDate ([string]$info['CommitDate'])
                    if ($formatted) { $installedVersion = $formatted }
                }
            }
        } catch {
            $installedVersion = $m.FirstInstallation
        }
    }
    Write-Host ($m.InstalledVersion -f $installedVersion)
    Write-Host ''
    Write-Host $m.CheckingGitHub
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $url = $branchUrl
    try {
        $remote = Invoke-RestMethod -Uri $apiUrl -Headers $apiHeaders -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        $candidateSha = [string]$remote.sha
        $candidateDate = [string]$remote.commit.committer.date
        $formatted = Format-CommitVersion -Commit $candidateSha -CommitDate $candidateDate
        if (-not $formatted) { throw $m.InvalidCommitMetadata }
        $metadataSha = $candidateSha.ToLowerInvariant()
        Write-Host ($m.LatestVersion -f $formatted)
        if ($installedVersion -ne $m.FirstInstallation -and $installedVersion -ne $m.UnknownVersion -and
            $state -is [hashtable] -and
            $state.ContainsKey('install-info') -and $state['install-info'] -is [hashtable] -and
            $state.ContainsKey('installed-files') -and $state['installed-files'] -is [array] -and
            $state['installed-files'].Count -gt 0 -and
            ([string]$state['install-info']['Commit']) -ieq $metadataSha) {
            Write-Host $m.AlreadyLatest -ForegroundColor Green
            return
        }
        Write-Host $m.NewVersion -ForegroundColor Cyan
        Write-Host ''
        $url = "https://github.com/$owner/$repository/archive/$metadataSha.zip"
    }
    catch {
        $metadataSha = ''
        Write-Host ($m.ApiCheckFailed -f $_.Exception.Message) -ForegroundColor Yellow
        Write-Host $m.FallbackZip -ForegroundColor Yellow
    }

    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    Write-Host ($m.Downloading -f $url)
    $downloadUrl = $url + '?cacheBust=' + [guid]::NewGuid().ToString('N')
    Invoke-WebRequest -Uri $downloadUrl -Headers $noCacheHeaders -OutFile $zip -UseBasicParsing -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) { throw $m.ZipMissing }
    Write-Host $m.Extracting
    Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force -ErrorAction Stop
    $roots = @(Get-ChildItem -LiteralPath $extract -Directory)
    if ($roots.Count -ne 1) { throw $m.InvalidZipRoot }
    $sourceRoot = $roots[0].FullName.TrimEnd('\')
    foreach ($required in @('install.ps1', 'Common\Common.ps1', 'Common\Languages\en.psd1', 'README.md')) {
        if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot $required) -PathType Leaf)) {
            throw ($m.ZipFileMissing -f $required)
        }
    }
    $installerStarted = $true
    & (Join-Path $sourceRoot 'install.ps1') -Commit $metadataSha -TargetPath $target
}
catch {
    Write-Host ''
    Write-Host ($m.UpdateError -f $_.Exception.Message) -ForegroundColor Red
    throw
}
finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    # The fresh installer owns the final keypress when launched from Explorer.
    if ($installerStarted) { $utility.PauseOnExit = $false }
    Stop-Utility -Utility $utility
}
