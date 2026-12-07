#requires -Version 5.1
<#
WinRepair: OS-aware Windows repair (Windows 7/Server 2008 R2 and newer).
- Windows client 8+: first try DISM with default source. Offer ISO/WIM/ESD on failure.
- Windows Server 2012+: ask for source immediately, but allow default source.
- Check the system volume and local volumes hosting known Windows folders before repair (Repair-Volume or CHKDSK).
- Windows 7 / Server 2008 R2 and earlier: no unsupported RestoreHealth; run SFC.
- Verify each successful DISM repair and repeat while measurable progress continues.
- Run SFC even if DISM fails. Offer in-place Setup on failure or after a confirmed clean check if suitable media is already available.
- Ctrl+C cancels the script.
- No WSUS policy changes, component cleanup or cache reset; reboot only with consent.
- Compatible with Windows PowerShell 2.0 (shipped with Windows 7).
#>
. (Join-Path $PSScriptRoot '..\Common\Common.ps1')
. (Join-Path $PSScriptRoot '..\Common\Questions.ps1')
$utility = Start-Utility -ScriptPath $PSCommandPath -RequireAdministrator
if ($null -eq $utility) { return }
$script:RepairMessages = $utility.Messages
. (Join-Path $PSScriptRoot '..\Common\ImageCatalog.ps1')
. (Join-Path $PSScriptRoot '..\Common\InstallationSources.ps1')
. (Join-Path $PSScriptRoot 'Module-ISORepair.ps1')
. (Join-Path $PSScriptRoot 'Module-DismRepair.ps1')


$script:DiskResult = $null
$script:SfcResult = $null
$script:SfcCleanConfirmed = $false
$script:VolumeStatus = $script:RepairMessages.NotChecked
$script:VolumeChecks = @()
$script:VolumeNeedsAttention = $false
$script:VolumeScheduled = $false
$script:ChkdskDescriptions = @{
    '0x00000001' = $script:RepairMessages.CHKDSKExitFixed
    '0x00000002' = $script:RepairMessages.CHKDSKExitCleanup
    '0x00000003' = $script:RepairMessages.CHKDSKExitNotFixed
}
$script:RestartRequested = $false
$script:RestartInitiated = $false
$script:HadError = $false
$script:TranscriptOn = $false
$script:LogPath = $null
$script:SelectedRepairImage = $null
$script:SelectedRepairDetails = $null
$script:SelectedRepairIndex = 0
$script:SetupLaunched = $false
$script:ProgramDirectory = Join-Path $env:SystemRoot 'System32'
if (($env:PROCESSOR_ARCHITEW6432 -ne $null) -and ($env:PROCESSOR_ARCHITEW6432 -ne '')) {
    # Running 32-bit PowerShell on a 64-bit OS: use native system binaries.
    $script:ProgramDirectory = Join-Path $env:SystemRoot 'Sysnative'
}
$script:DismExe = Join-Path $script:ProgramDirectory 'dism.exe'
$script:SfcExe = Join-Path $script:ProgramDirectory 'sfc.exe'
$script:ChkdskExe = Join-Path $script:ProgramDirectory 'chkdsk.exe'
$script:ChkntfsExe = Join-Path $script:ProgramDirectory 'chkntfs.exe'

function Format-RepairToolResult {
    param([int]$Code, [switch]$Dism)
    $known = @{}
    if ($Dism) {
        $known = @{
            '0x800F081F' = $script:RepairMessages.DISMSourceMissing
            '0x800F0906' = $script:RepairMessages.DISMDownloadFailure
            '0x800F0915' = $script:RepairMessages.DISMSourceIncomplete
        }
    }
    return (Format-PSWinKitToolResult -Code $Code -Messages $utility.CommonMessages `
        -ToolDescriptions $known -RestartRequired:($Dism -and $Code -eq 3010))
}

function Find-ImageAtPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $value = $Path.Trim().Trim('"')
    if ($value -match '^[A-Za-z]$') { $value += ':\' }
    elseif ($value -match '^[A-Za-z]:$') { $value += '\' }
    if (-not (Test-Path -LiteralPath $value)) { return $null }
    $item = Get-Item -LiteralPath $value -ErrorAction Stop
    if (-not $item.PSIsContainer) {
        if ($item.Extension -ieq '.iso') {
            $selected = Mount-PSWinKitInstallationISO -Path $item.FullName -Messages $utility.CommonMessages
            $script:RepairISOOrigin = [string]$selected.ISOPath
            return [string]$selected.Source
        }
        if ($item.Extension -match '^(?i:\.(wim|esd))$' -or
            $item.Name -ieq 'install.swm') { return [string]$item.FullName }
        return $null
    }
    return (Get-PSWinKitInstallationImageAtRoot $item.FullName)
}

function Find-ImagesOnDrives {
    param([switch]$Quiet)
    # Search only conventional ISO roots, not a costly recursive scan of disks.
    $found = @()
    $checked = @()
    try {
        $drives = @(Get-WmiObject -Class Win32_LogicalDisk -ErrorAction Stop |
            Where-Object { @('2','3','4','5') -contains ([string]$_.DriveType) } |
            Sort-Object DeviceID)
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        $drives = @()
        foreach ($disk in [IO.DriveInfo]::GetDrives()) {
            if ($disk.DriveType -ne [IO.DriveType]::Unknown) {
                $drives += (New-Object PSObject -Property @{ DeviceID = $disk.Name.TrimEnd('\'); DriveType = [string][int]$disk.DriveType })
            }
        }
    }
    foreach ($drive in $drives) {
        $root = [string]$drive.DeviceID
        if ($root -notmatch '^[A-Za-z]:$') { continue }
        $checked += $root
        $file = $null
        try { $file = Find-ImageAtPath $root } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
        if (($file -ne $null) -and (-not ($found -contains $file))) { $found += $file }
    }
    if (-not $Quiet) {
        Write-Host ($script:RepairMessages.CheckedDrives + $(if ($checked.Count -gt 0) { $checked -join ', ' } else { $script:RepairMessages.UnableToListDrives }))
        Write-Host $script:RepairMessages.OnlySourcesInstallWim
    }
    return $found
}

function Choose-Image {
    param([switch]$AskForDrive, $OsProfile)
    # After failed DISM without ISO, ask for the mounted drive directly.
    # For other scenarios, retain the existing automatic image discovery.
    if (-not $AskForDrive) {
        # Common ISO catalog takes precedence, but every entry is checked again.
        $cached = Get-RepairImageFromCatalog -OsProfile $OsProfile
        if ($cached) { return [string]$cached }
        Write-Host ''
        Write-Host $script:RepairMessages.SearchingAvailableDrivesFor -ForegroundColor Cyan
        $found = @(Find-ImagesOnDrives)
        if ($found.Count -eq 1) {
            Write-Host ($script:RepairMessages.FoundOneImage + $found[0]) -ForegroundColor Green
            Write-Host $script:RepairMessages.UsingTheDetectedImage
            return [string]$found[0]
        }
        if ($found.Count -gt 1) {
            Write-Host $script:RepairMessages.MultipleImagesFound -ForegroundColor Cyan
            for ($i = 0; $i -lt $found.Count; $i++) {
                Write-Host (' {0}. {1}' -f ($i + 1), $found[$i])
            }
            while ($true) {
                $answer = (Read-Host $script:RepairMessages.ImageNumberEnterSpecify).Trim()
                if ($answer -eq '') { break }
                $selected = 0
                if ([int]::TryParse($answer, [ref]$selected) -and $selected -gt 0 -and $selected -le $found.Count) {
                    return [string]$found[$selected - 1]
                }
                Write-Host $script:RepairMessages.InvalidNumber -ForegroundColor Yellow
            }
        } else {
            Write-Host $script:RepairMessages.NoMountedWindowsInstallation -ForegroundColor Yellow
        }
    }
    Write-Host ''
    Write-Host $script:RepairMessages.MountAWindowsInstallation -ForegroundColor Cyan
    Write-Host $script:RepairMessages.YouMayAlsoEnter
    Write-Host $script:RepairMessages.EnterSkipISOBased
    while ($true) {
        $raw = (Read-Host $script:RepairMessages.DriveLetter).Trim()
        if ($raw.Length -eq 0) { return $null }
        try { $file = Find-ImageAtPath $raw } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }; $file = $null }
        if ($file -ne $null) {
            Write-Host ($script:RepairMessages.FoundImage + $file) -ForegroundColor Green
            return $file
        }
        Write-Host $script:RepairMessages.CouldNotFindSources -ForegroundColor Yellow
    }
}

function Get-OsImageProfile {
    param($OperatingSystem, [string]$Edition, [bool]$IsServer)
    # Win32_Processor.AddressWidth is the operating system bitness, even with 32-bit PowerShell.
    $cpu = Get-WmiObject Win32_Processor | Select-Object -First 1
    $arch = ''
    if ($cpu -ne $null) {
        if ([int]$cpu.AddressWidth -eq 32) { $arch = 'x86' }
        elseif ([int]$cpu.Architecture -eq 12) { $arch = 'arm64' }
        elseif ([int]$cpu.AddressWidth -eq 64) { $arch = 'x64' }
    }
    $installation = if ($IsServer) { 'Server' } else { 'Client' }
    if ($IsServer) {
        try {
            $installation = [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).InstallationType
        } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }; $installation = '' }
    }
    # Get-UICulture is advisory for the default image language, not a guarantee of OS integrity.
    $lang = ''
    try { $lang = [string](Get-UICulture).Name } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
    $osFamily = ''
    $name = [string]$OperatingSystem.Caption
    $familyMatch = [regex]::Match($name, '(?i)Windows Server\s+\d{4}(?:\s+R2)?|Windows\s+(?:11|10|8\.1|8|7)')
    if ($familyMatch.Success) { $osFamily = $familyMatch.Value }
    return (New-Object PSObject -Property @{
        Edition = $Edition; Architecture = $arch; Installation = $installation
        Language = $lang; Version = [string]$OperatingSystem.Version; Family = $osFamily
    })
}

function Get-ImageDetails {
    param([string]$ImagePath, [int]$ImageIndex)
    $raw = @(& $script:DismExe /English /Get-WimInfo ("/WimFile:{0}" -f $ImagePath) ("/Index:{0}" -f $ImageIndex) 2>&1)
    if ([int]$LASTEXITCODE -ne 0) { return $null }
    $output = [string]::Join("`n", [string[]]$raw)
    # DISM prints its OWN "Version: ..." before the image details. Parse only
    # the "Details for image" section, never the executable banner.
    $detailsHeading = [regex]::Match($output, '(?im)^\s*Details\s+for\s+image\s*:\s*[^\r\n]*')
    if (-not $detailsHeading.Success) {
        Write-Host $script:RepairMessages.CouldNotFindThe -ForegroundColor Yellow
        return $null
    }
    $body = $output.Substring($detailsHeading.Index + $detailsHeading.Length)
    $result = New-Object PSObject -Property @{
        Name = ''; Edition = ''; Architecture = ''; Installation = ''; Language = ''; Version = ''; ServicePackBuild = ''
    }
    foreach ($name in @('Name', 'Edition', 'Architecture', 'Installation', 'Version')) {

        $match = [regex]::Match($body, ('(?im)^\s*{0}\s*:\s*(.*?)\s*$' -f $name))
        if ($match.Success) { $result.$name = $match.Groups[1].Value.Trim() }
    }
    $servicePackBuild = [regex]::Match($body, '(?im)^\s*ServicePack Build\s*:\s*(\d+)\s*$')
    if ($servicePackBuild.Success) { $result.ServicePackBuild = $servicePackBuild.Groups[1].Value }
    # Prefer the language explicitly marked as Default. A single-language image is unambiguous too.
    $languageHeading = [regex]::Match($body, '(?im)^\s*Languages\s*:\s*([^\r\n]*)')
    if ($languageHeading.Success) {
        $rest = $body.Substring($languageHeading.Index + $languageHeading.Length)
        $nextSection = [regex]::Match($rest, '(?m)^\s*[A-Za-z][A-Za-z ]{2,}\s*:\s*')
        if ($nextSection.Success) { $rest = $rest.Substring(0, $nextSection.Index) }
        $langValues = @()
        foreach ($line in ($languageHeading.Groups[1].Value + "`n" + $rest).Split([char[]]@("`r", "`n"), [StringSplitOptions]::RemoveEmptyEntries)) {
            $match = [regex]::Match($line, '(?i)\b([a-z]{2,3}-[a-z0-9-]+)\b')
            if ($match.Success) {
                $langValues += (New-Object PSObject -Property @{ Name = $match.Groups[1].Value; Default = ($line -match '(?i)\(Default\)') })
            }
        }
        $default = @($langValues | Where-Object { $_.Default })
        if ($default.Count -eq 1) { $result.Language = $default[0].Name }
        elseif ($langValues.Count -eq 1) { $result.Language = $langValues[0].Name }
    }
    return $result
}

function Choose-ImageIndex {
    param([string]$ImagePath, [string]$OsCaption, $OsProfile, [bool]$IsServer)
    Write-Host ''
    Write-Host ($script:RepairMessages.EditionsIn + $ImagePath) -ForegroundColor Cyan

    $rawLines = @(& $script:DismExe /English /Get-WimInfo ("/WimFile:{0}" -f $ImagePath) 2>&1)
    $code = [int]$LASTEXITCODE
    if ($code -ne 0) {
        foreach ($line in $rawLines) { Write-Host ([string]$line) }
        Write-Host ($script:RepairMessages.CouldNotReadImage + (Format-RepairToolResult -Code $code -Dism)) -ForegroundColor Red
        return $null
    }
    $images = @()
    $currentIndex = 0
    foreach ($line in $rawLines) {
        $value = [string]$line
        if ($value -match '^\s*Index\s*:\s*(\d+)\s*$') {
            $currentIndex = [int]$Matches[1]
        } elseif (($currentIndex -gt 0) -and ($value -match '^\s*Name\s*:\s*(.+?)\s*$')) {
            $images += (New-Object PSObject -Property @{ Index = $currentIndex; Name = $Matches[1] })
            $currentIndex = 0
        }
    }
    if ($images.Count -eq 0) {
        Write-Host $script:RepairMessages.CouldNotReadThe -ForegroundColor Yellow
        foreach ($line in $rawLines) { Write-Host ([string]$line) }
        return $null
    }

    $targetName = ($OsCaption -replace '^\s*(Microsoft|Майкрософт)\s+', '').Trim()
    $nameMatches = @($images | Where-Object { $_.Name.Trim() -ieq $targetName })
    $suggested = 0
    if (($nameMatches.Count -eq 1) -and (-not $IsServer)) { $suggested = [int]$nameMatches[0].Index }

    Write-Host ''
    foreach ($image in $images) {
        $mark = if ([int]$image.Index -eq $suggested) { $script:RepairMessages.NameMatches } else { '' }
        Write-Host (' {0,2} — {1}{2}' -f $image.Index, $image.Name, $mark)
    }
    Write-Host ($script:RepairMessages.InstalledOS0EditionID -f $OsCaption, $OsProfile.Edition)

    # Verify real WIM/ESD metadata (not only friendly name). Skip questions only if
    # Edition, Architecture, InstallationType and default language all match uniquely.
    Write-Host $script:RepairMessages.CheckingEditionWindowsVersion -ForegroundColor Cyan
    $verified = @()
    $candidate = @()
    foreach ($image in $images) {
        $d = Get-ImageDetails -ImagePath $ImagePath -ImageIndex ([int]$image.Index)
        if ($null -eq $d) { continue }
        $sameEdition = ($OsProfile.Edition -ne '') -and ($d.Edition -ieq $OsProfile.Edition)
        $sameArch = ($OsProfile.Architecture -ne '') -and ($d.Architecture -ieq $OsProfile.Architecture)
        $sameInstallation = ($OsProfile.Installation -ne '') -and ($d.Installation -ieq $OsProfile.Installation)
        $sameLanguage = ($OsProfile.Language -ne '') -and ($d.Language -ieq $OsProfile.Language)
        $sameFamily = ($OsProfile.Family -ne '') -and ($image.Name.IndexOf([string]$OsProfile.Family, [StringComparison]::OrdinalIgnoreCase) -ge 0)
        # Verify the build when available. Shared servicing baselines may differ, so
        # mismatches are not silently accepted but may still be manually confirmed.
        $sameVersion = ($d.Version -ne '') -and ($d.Version -ieq $OsProfile.Version)
        if ($sameEdition -and $sameArch -and $sameInstallation -and $sameFamily) {
            $candidate += [int]$image.Index
            if ($sameLanguage -and $sameVersion) { $verified += [int]$image.Index }
        }
    }
    if ($verified.Count -eq 1) {
        Write-Host ($script:RepairMessages.Index0SelectedAutomatically -f $verified[0]) -ForegroundColor Green
        return [int]$verified[0]
    }
    # If language information is absent or different, do not assume 100% compatibility.
    # Offer Enter to accept a single well-supported candidate without hiding ambiguity.
    if ($candidate.Count -eq 1) { $suggested = [int]$candidate[0] }
    if ($verified.Count -gt 1) { $suggested = 0 }
    if ($candidate.Count -ne 1) { $suggested = 0 }

    if ($suggested -gt 0) {
        Write-Host ($script:RepairMessages.SuggestedIndex0Press -f $suggested) -ForegroundColor Cyan
        Write-Host $script:RepairMessages.AutomaticSelectionSkippedNot -ForegroundColor Yellow
    } else {
        Write-Host $script:RepairMessages.NoUnambiguousMatchSelect -ForegroundColor Yellow
        if ($IsServer) { Write-Host $script:RepairMessages.OnServersDistinguishCarefully -ForegroundColor Yellow }
    }
    Write-Host $script:RepairMessages.TheSourceMustMatch -ForegroundColor Yellow

    while ($true) {
        $question = if ($suggested -gt 0) { $script:RepairMessages.ImageIndexEnterSuggested } else { $script:RepairMessages.ImageIndexEnterCancel }
        $raw = (Read-Host $question).Trim()
        if ($raw.Length -eq 0) {
            if ($suggested -gt 0) { return $suggested }
            return $null
        }
        $index = 0
        if ([int]::TryParse($raw, [ref]$index)) {
            foreach ($image in $images) {
                if ([int]$image.Index -eq $index) { return $index }
            }
        }
        Write-Host $script:RepairMessages.TheIndexIsNot -ForegroundColor Yellow
    }
}

function Invoke-RepairExecutable {
    param([string]$Executable, [string]$Arguments, [ref]$ScanOutput)
    # System.Diagnostics.Process inherits the parent console, so DISM/SFC can
    # render their normal in-place progress. It also avoids the PowerShell bug
    # where Start-Process -NoNewWindow can report a bogus ExitCode of 0.
    $process = New-Object System.Diagnostics.Process
    try {
        $process.StartInfo.FileName = $Executable
        $process.StartInfo.Arguments = $Arguments
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $false
        if ($null -ne $ScanOutput) { $process.StartInfo.RedirectStandardOutput = $true }
        if (-not $process.Start()) { throw ($script:RepairMessages.FailedToStart + $Executable) }
        if ($null -ne $ScanOutput) {
            # Only ScanHealth requires machine-readable output. Keep a live
            # progress indicator and retain the result lines, not progress spam.
            $lines = New-Object 'System.Collections.Generic.List[string]'
            while ($true) {
                $read = $process.StandardOutput.ReadLineAsync()
                while (-not $read.Wait(400)) { }
                $line = $read.Result
                if ($null -eq $line) { break }
                if ($line -match '^\s*\[.*?(\d+(?:\.\d+)?)%.*\]\s*$') {
                    Write-Progress -Activity 'DISM ScanHealth' -PercentComplete ([int][double]$Matches[1])
                } else {
                    # DISM can emit empty lines between progress records.
                    # Retain them in the captured output, not on the console.
                    if (-not [string]::IsNullOrWhiteSpace($line)) { Write-Host $line }
                    $lines.Add($line)
                }
            }
            $ScanOutput.Value = $lines.ToArray()
        }
        while (-not $process.WaitForExit(400)) { }
        $process.Refresh()
        return [int]$process.ExitCode
    } finally {
        if ($null -ne $ScanOutput) { Write-Progress -Activity 'DISM ScanHealth' -Completed }
        if ($process -ne $null) {
            try {
                if (-not $process.HasExited) {
                    $process.Kill()
                    $process.WaitForExit(3000) | Out-Null
                }
            } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
            $process.Dispose()
        }
    }
}

function Run-Dism {
    param([string]$ImagePath, [int]$ImageIndex)
    $argList = @('/Online', '/Cleanup-Image', '/RestoreHealth')
    if (-not [string]::IsNullOrEmpty($ImagePath)) {
        $kind = if ($ImagePath.ToLowerInvariant().EndsWith('.esd')) { 'ESD' } else { 'WIM' }
        # Quoted filename preserves spaces in the native DISM command line.
        $argList += ('/Source:{0}:"{1}":{2}' -f $kind, $ImagePath, $ImageIndex)
        # Always permit the Windows Update fallback: do not add /LimitAccess.
        # Actual Microsoft Update access still depends on local policies/network.
        Write-Host ''
        Write-Host ($script:RepairMessages.DISMUsingSource0 -f $ImagePath, $ImageIndex) -ForegroundColor Cyan
        Write-Host $script:RepairMessages.WindowsUpdateFallbackIs
    } else {
        Write-Host ''
        Write-Host $script:RepairMessages.DISMUsingTheDefault -ForegroundColor Cyan
    }

    # Do not catch cancellation and turn it into an ordinary DISM error.
    # In particular, Ctrl+C must not trigger the ISO prompt or SFC.
    $arguments = [string]::Join(' ', [string[]]$argList)
    $code = Invoke-DismRepairPasses -Arguments $arguments
    if ($code -eq -2146498283) {
        Write-Host $script:RepairMessages.Error0x800F0915InspectCBS -ForegroundColor Yellow
    }
    if ((Test-DismNeedsAlternative -Code $code) -and (-not [string]::IsNullOrEmpty($ImagePath))) {
        Write-Host $script:RepairMessages.RepairUsingTheISO -ForegroundColor Yellow
        Write-Host $script:RepairMessages.SomeRequiredFileVersions -ForegroundColor Yellow
        if ($code -eq -2146498283) {
            Write-Host $script:RepairMessages.TheRepairSourceDid -ForegroundColor Yellow
        } else {
            Write-Host $script:RepairMessages.CheckCBSLogAnd -ForegroundColor Yellow
        }
    }
    return $code
}


# Schedule an offline repair only with the user's explicit approval.
function Schedule-SystemVolumeCheck {
    param([string]$Drive)
    if ((Read-PSWinKitChoice -Prompt ($script:RepairMessages.ScheduleARepairOf -f $Drive) `
            -Choices @('Y', 'N') -Default 'Y' `
            -Messages $utility.CommonMessages) -eq 'N') {
        Write-Host $script:RepairMessages.StartupTimeCheckingWas -ForegroundColor Yellow
        return
    }
    $code = Invoke-RepairExecutable -Executable $script:ChkntfsExe -Arguments ('/c ' + $Drive)
    if ($code -eq 0) {
        $script:VolumeScheduled = $true
        $script:VolumeNeedsAttention = $true
        $script:VolumeStatus = 'ScheduledAtBoot'
        Write-Host $script:RepairMessages.RepairScheduledForThe -ForegroundColor Yellow
    } else {
        Write-Host ($script:RepairMessages.ChkntfsError + (Format-RepairToolResult -Code $code)) -ForegroundColor Red
    }
}

# Keep the native Repair-Volume progress, but put the actual drive letter
# in the command text shown by the PowerShell host (rather than $letter).
# Both interpolated values are strictly validated before building the block.
function Invoke-RepairVolume {
    param(
        [char]$DriveLetter,
        [ValidateSet('Scan', 'SpotFix', 'OfflineScanAndFix')][string]$Mode
    )
    $name = [string]$DriveLetter
    if ($name -notmatch '^[A-Za-z]$') { throw $script:RepairMessages.InvalidVolumeDriveLetter }
    $command = ('Repair-Volume -DriveLetter {0} -{1} -ErrorAction Stop' -f $name, $Mode)
    if ($Mode -ne 'Scan') { $command += ' -Confirm:$false' }
    & ([scriptblock]::Create($command))
}

# Read the installed Windows release directly, never infer it from OS build.
function Get-WindowsRelease {
    try {
        $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        return ([string]$cv.DisplayVersion).Trim()
    } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }; return '' }
}

# Inspect fixed local volumes hosting Windows folders and the ORIGINAL user's
# folders as captured by Common before any UAC elevation.
function Get-RepairVolumes {
    $candidates = New-Object System.Collections.ArrayList
    foreach ($entry in @(
        @{ Name = 'Windows'; Path = [string]$env:SystemRoot }
        @{ Name = 'ProgramData'; Path = [string]$env:ProgramData }
        @{ Name = 'Program Files'; Path = [string]$env:ProgramFiles }
        @{ Name = 'Public'; Path = [string]$env:PUBLIC }
        @{ Name = 'TEMP'; Path = [string]$env:TEMP }
    )) { [void]$candidates.Add($entry) }
    if (${env:ProgramFiles(x86)}) {
        [void]$candidates.Add(@{ Name = 'Program Files (x86)'; Path = [string]${env:ProgramFiles(x86)} })
    }

    $labels = @{
        UserProfile  = $script:RepairMessages.FolderProfile
        Downloads    = $script:RepairMessages.FolderDownloads
        Desktop      = $script:RepairMessages.FolderDesktop
        Documents    = $script:RepairMessages.FolderDocuments
        Pictures     = $script:RepairMessages.FolderPictures
        Music        = $script:RepairMessages.FolderMusic
        Videos       = $script:RepairMessages.FolderVideos
        RoamingAppData = 'AppData (Roaming)'
        LocalAppData = 'AppData (Local)'
        TEMP         = 'TEMP'
    }
    $snapshot = $utility.OriginalUserFolders
    if ($null -ne $snapshot -and $snapshot.Paths -is [Collections.IDictionary]) {
        $unresolvedFolders = New-Object 'System.Collections.Generic.List[string]'
        foreach ($key in @('UserProfile','Downloads','Desktop','Documents','Pictures','Music','Videos','RoamingAppData','LocalAppData','TEMP')) {
            $value = [string]$snapshot.Paths[$key]
            if (-not [string]::IsNullOrWhiteSpace($value)) {
                [void]$candidates.Add(@{ Name = [string]$labels[$key]; Path = $value; Prechecked = $true })
            } else {
                # A missing/unavailable user folder can hide an additional fixed disk.
                # Report it in the main diagnostic window, after UAC and transcript start.
                $unresolvedFolders.Add([string]$labels[$key])
            }
        }
        if ($unresolvedFolders.Count -gt 0) {
            Write-Warning ($script:RepairMessages.UserFoldersNotResolved -f
                ([string]::Join(', ', $unresolvedFolders.ToArray())))
        }
    } else {
        Write-Warning $script:RepairMessages.UserFoldersSnapshotUnavailable
    }

    $fixed = @{}
    try {
        foreach ($disk in @(Get-WmiObject Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction Stop)) {
            $fixed[([string]$disk.DeviceID).ToUpperInvariant()] = $true
        }
    } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
    if ($fixed.Count -eq 0) {
        try {
            foreach ($disk in [IO.DriveInfo]::GetDrives()) {
                if ($disk.DriveType -eq [IO.DriveType]::Fixed -and $disk.IsReady) {
                    $fixed[$disk.Name.Substring(0, 2).ToUpperInvariant()] = $true
                }
            }
        } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
    }
    if ($fixed.Count -eq 0) {
        Write-Warning $script:RepairMessages.FixedDriveListUnavailable
    }

    $volumes = [ordered]@{}
    $systemDrive = [string]$env:SystemDrive
    if ($systemDrive -match '^[A-Za-z]:$') {
        $volumes[$systemDrive.ToUpperInvariant()] = $true
    }
    foreach ($candidate in $candidates) {
        # The original user's environment variables were expanded BEFORE UAC.
        $path = [string]$candidate.Path
        if ($path -notmatch '^[A-Za-z]:\\') { continue }
        # Only snapshot entries carry Prechecked; ordinary folder candidates do not.
        $prechecked = $candidate.ContainsKey('Prechecked') -and [bool]$candidate['Prechecked']
        if (-not $prechecked -and
            -not (Test-Path -LiteralPath $path -PathType Container -ErrorAction SilentlyContinue)) { continue }
        $drive = $path.Substring(0, 2).ToUpperInvariant()
        if (-not $fixed.ContainsKey($drive)) { continue }
        if (-not $volumes.Contains($drive)) {
            $volumes[$drive] = $true
            Write-Host ($script:RepairMessages.VolumeAddedForFolder -f $drive, $candidate.Name, $path) -ForegroundColor Cyan
        }
    }
    return @($volumes.Keys)
}

# Present recognizable Repair-Volume statuses in the active utility language.
# Keep the raw status in the summary only when no mapping exists.
function Get-VolumeStatusText {
    param([string]$Status)
    switch ($Status) {
        'NoErrorsFound'            { return $script:RepairMessages.TheFileSystemIs }
        'SpotFixNeeded'            { return $script:RepairMessages.VolumeSpotFixNeeded }
        'OfflineScanAndFixNeeded'  { return $script:RepairMessages.VolumeOfflineFixNeeded }
        'ScanNeeded'               { return $script:RepairMessages.VolumeScanNeeded }
        'Repaired'                 { return $script:RepairMessages.VerificationNoErrorsFound }
        default                    { return $Status }
    }
}

function Test-SystemVolume {
    param([version]$OsVersion, [string]$Drive)
    $drive = [string]$Drive
    if ($drive -notmatch '^[A-Za-z]:$') {
        $script:VolumeStatus = 'UnknownSystemDrive'
        $script:VolumeNeedsAttention = $true
        Write-Host ($script:RepairMessages.CouldNotDetermineThe + $drive) -ForegroundColor Red
        return
    }
    $letter = [char]$drive.Substring(0, 1)
    if ($script:VolumeChecks.Count -gt 0) { Write-Host '' }
    Write-Host ($script:RepairMessages.CheckingFileSystemOn -f $drive) -ForegroundColor Cyan
    if ($OsVersion -ge [version]'6.2') {
        $cmdlet = Get-Command Repair-Volume -ErrorAction SilentlyContinue
        if ($null -ne $cmdlet) {
            try {
                $scan = @(Invoke-RepairVolume -DriveLetter $letter -Mode Scan)
                if ($scan.Count -ne 1) { throw $script:RepairMessages.RepairVolumeReturnedAn }
                $status = ([string]$scan[0]).Trim()
                $script:VolumeStatus = $status
                if ($status -eq 'NoErrorsFound') {
                    Write-Host $script:RepairMessages.TheFileSystemIs -ForegroundColor Green
                    return
                }
                if (@('SpotFixNeeded', 'OfflineScanAndFixNeeded', 'ScanNeeded') -contains $status) {
                    $script:VolumeNeedsAttention = $true
                    Write-Host (Get-VolumeStatusText -Status $status) -ForegroundColor Yellow
                    $spot = ($status -eq 'SpotFixNeeded')
                    $mode = if ($spot) { 'SpotFix' } else { 'OfflineScanAndFix' }
                    if ((Read-PSWinKitChoice -Prompt ($script:RepairMessages.TryRepairVolume0 -f $mode, $drive) `
                            -Choices @('Y', 'N') -Default 'Y' `
                            -Messages $utility.CommonMessages) -eq 'Y') {
                        try {
                            if ($spot) {
                                $fix = @(Invoke-RepairVolume -DriveLetter $letter -Mode SpotFix)
                            } else {
                                $fix = @(Invoke-RepairVolume -DriveLetter $letter -Mode OfflineScanAndFix)
                            }
                            Write-Host ($script:RepairMessages.RepairResult + ($fix -join ', '))
                            $verify = @(Invoke-RepairVolume -DriveLetter $letter -Mode Scan)
                            if (($verify.Count -eq 1) -and (([string]$verify[0]).Trim() -eq 'NoErrorsFound')) {
                                $script:VolumeNeedsAttention = $false
                                $script:VolumeStatus = 'Repaired'
                                Write-Host $script:RepairMessages.VerificationNoErrorsFound -ForegroundColor Green
                                return
                            }
                            Write-Host ($script:RepairMessages.FurtherCheckingIsStill + ($verify -join ', ')) -ForegroundColor Yellow
                        } catch [System.Management.Automation.PipelineStoppedException] {
                            throw
                        } catch {
                            if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
                            Write-Host ($script:RepairMessages.OnlineRepairDidNot + $_.Exception.Message) -ForegroundColor Red
                        }
                    }
                    Schedule-SystemVolumeCheck -Drive $drive
                    return
                }
                Write-Host ($script:RepairMessages.UnknownRepairVolumeStatus -f $status) -ForegroundColor Yellow
            } catch [System.Management.Automation.PipelineStoppedException] {
                throw
            } catch {
                if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
                $errorText = [string]$_.Exception.Message
                if ([string]::IsNullOrWhiteSpace($errorText)) {
                    $errorText = Format-PSWinKitErrorCode -Code ([long]$_.Exception.HResult) `
                        -Messages $utility.CommonMessages
                }
                Write-Host ($script:RepairMessages.CouldNotCheckThe + $errorText) -ForegroundColor Red
                Write-Host $script:RepairMessages.SwitchingToReadOnly -ForegroundColor Yellow
            }
        } else {
            Write-Host $script:RepairMessages.RepairVolumeIsUnavailable -ForegroundColor Yellow
        }
    } else {
        Write-Host $script:RepairMessages.Windows7Server2008 -ForegroundColor Cyan
    }
    # Read-only fallback: neither /f nor /r is used automatically.
    $code = Invoke-RepairExecutable -Executable $script:ChkdskExe -Arguments $drive
    $chkdskStatus = Format-PSWinKitErrorCode -Code $code `
        -Messages $utility.CommonMessages -ToolDescriptions $script:ChkdskDescriptions
    $script:VolumeStatus = ('CHKDSK ' + $chkdskStatus)
    if ($code -eq 0) {
        Write-Host $script:RepairMessages.CHKDSKNoErrorsFound -ForegroundColor Green
        return
    }
    $script:VolumeNeedsAttention = $true
    Write-Host ('CHKDSK: ' + $chkdskStatus) -ForegroundColor Red
    Write-Host $script:RepairMessages.TheFileSystemMay
    Schedule-SystemVolumeCheck -Drive $drive
}


# Require the installer and the checked image to belong to the same media.
# Keep the existing compatibility rules for both repair-failure and optional Setup.
function Get-InPlaceSetupCandidate {
    param([string]$ImagePath, [int]$ImageIndex, $OsProfile)

    if ([string]::IsNullOrEmpty($ImagePath)) {
        Write-Host $script:RepairMessages.NoInstallationISOWas -ForegroundColor Yellow
        return
    }
    # Require an image in the standard sources folder and setup.exe on the
    # very same media; a random .wim/.esd cannot safely identify its installer.
    $match = [regex]::Match($ImagePath, '(?i)^([A-Z]:)\\sources\\install\.(?:wim|esd)$')
    if (-not $match.Success) {
        Write-Host $script:RepairMessages.TheWIMESDSource -ForegroundColor Yellow
        Write-Host $script:RepairMessages.RunSetupExeManually -ForegroundColor Yellow
        return
    }
    $setup = Join-Path ($match.Groups[1].Value + '\') 'setup.exe'
    if (-not (Test-Path -LiteralPath $setup -PathType Leaf)) {
        Write-Host ($script:RepairMessages.InstallerNotFoundOn + $setup) -ForegroundColor Yellow
        return
    }
    if ($ImageIndex -le 0) {
        Write-Host $script:RepairMessages.NoImageIndexWas -ForegroundColor Yellow
        return
    }
    # Re-read metadata for exactly the index being passed to setup.exe.
    # Do not rely on the earlier DISM choice if media content has changed.
    $details = Get-ImageDetails -ImagePath $ImagePath -ImageIndex $ImageIndex
    if ($null -eq $details) {
        Write-Host $script:RepairMessages.CouldNotVerifyInstallation -ForegroundColor Yellow
        return
    }
    if (($OsProfile.Edition -eq '') -or ($details.Edition -ieq '') -or
        ($details.Edition -ine $OsProfile.Edition)) {
        Write-Host ($script:RepairMessages.ISOEditionNotVerified -f $OsProfile.Edition, $ImageIndex, $details.Edition) -ForegroundColor Yellow
        Write-Host $script:RepairMessages.SetupCanceledUnverifiedEdition -ForegroundColor Yellow
        return
    }
    if (($OsProfile.Architecture -eq '') -or ($details.Architecture -eq '') -or
        ($details.Architecture -ine $OsProfile.Architecture) -or
        ($details.Installation -ine 'Client')) {
        Write-Host $script:RepairMessages.TheISOArchitectureOr -ForegroundColor Yellow
        return
    }
    if (($OsProfile.Language -eq '') -or ($details.Language -eq '') -or
        ($details.Language -ine $OsProfile.Language)) {
        Write-Host ($script:RepairMessages.LanguageMismatchOrUnknown -f $OsProfile.Language, $details.Language) -ForegroundColor Yellow
        Write-Host $script:RepairMessages.ToKeepAppsThe -ForegroundColor Yellow
        return
    }
    try {
        $installed = [version]$OsProfile.Version
        $target = [version]$details.Version
        if ($target -lt $installed) {
            Write-Host ($script:RepairMessages.TheISOContainsAn -f $target, $installed) -ForegroundColor Yellow
            Write-Host $script:RepairMessages.SetupCanceledDowngrade -ForegroundColor Yellow
            return
        }
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        Write-Host $script:RepairMessages.CouldNotReliablyCompare -ForegroundColor Yellow
        return
    }

    return [pscustomobject]@{ Image = $ImagePath; Index = $ImageIndex; Details = $details; Setup = $setup; MountedISO = $null }
}

function Find-InPlaceSetupOnImage {
    param([string]$ImagePath, $OsProfile)
    $match = [regex]::Match($ImagePath, '(?i)^([A-Z]:)\\sources\\install\.(?:wim|esd)$')
    if (-not $match.Success) { return $null }
    $setup = Join-Path ($match.Groups[1].Value + '\') 'setup.exe'
    if (-not (Test-Path -LiteralPath $setup -PathType Leaf)) { return $null }
    $lines = @(& $script:DismExe /English /Get-WimInfo ("/WimFile:{0}" -f $ImagePath) 2>&1)
    if ($LASTEXITCODE -ne 0) { return $null }
    $valid = @()
    foreach ($line in $lines) {
        $match = [regex]::Match([string]$line, '^\s*Index\s*:\s*(\d+)\s*$', 'IgnoreCase')
        if (-not $match.Success) { continue }
        $index = [int]$match.Groups[1].Value
        $candidate = Get-InPlaceSetupCandidate -ImagePath $ImagePath -ImageIndex $index -OsProfile $OsProfile 6>$null
        if ($null -ne $candidate) { $valid += $candidate }
    }
    # No edition-selection prompt in the optional workflow. Ambiguous media
    # is skipped in favor of another candidate or the manual recommendation.
    if ($valid.Count -eq 1) { return $valid[0] }
    return $null
}

function Find-AvailableInPlaceSetup {
    param($OsProfile)
    # Prefer already available media so we do not mount an ISO unnecessarily.
    foreach ($image in @(Find-ImagesOnDrives -Quiet)) {
        try {
            $candidate = Find-InPlaceSetupOnImage -ImagePath $image -OsProfile $OsProfile
            if ($null -ne $candidate) { return $candidate }
        } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
    }
    # Use the existing catalog and its file identity / host checks. Mount
    # only known compatible-build candidates; never request a path here.
    foreach ($record in @(Get-RepairHistoryCandidates -OsProfile $OsProfile -ForSetup)) {
        $path = [string]$record.path
        $mountedHere = $false
        $candidate = $null
        try {
            $diskImage = Get-DiskImage -ImagePath $path -ErrorAction Stop
            $mountedHere = -not $diskImage.Attached
            $selected = Mount-PSWinKitInstallationISO -Path $path -Messages $utility.CommonMessages
            $candidate = Find-InPlaceSetupOnImage -ImagePath $selected.Source -OsProfile $OsProfile
            if ($null -ne $candidate) {
                if ($mountedHere) { $candidate.MountedISO = [string]$selected.ISOPath }
                return $candidate
            }
        } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
        finally {
            if ($mountedHere -and $null -eq $candidate) {
                try { Dismount-DiskImage -ImagePath $path -ErrorAction Stop | Out-Null }
                catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
            }
        }
    }
    return $null
}

function Offer-InPlaceWindowsSetup {
    param([string]$OsCaption, $OsProfile, [bool]$IsServer, [version]$OsVersion, [switch]$Optional)

    if ($IsServer -or ($OsVersion -lt [version]'10.0')) {
        Write-Host $script:RepairMessages.AutomaticSetupLaunchIs -ForegroundColor Yellow
        return
    }
    $candidate = Get-InPlaceSetupCandidate -ImagePath ([string]$script:SelectedRepairImage) `
        -ImageIndex ([int]$script:SelectedRepairIndex) -OsProfile $OsProfile
    if ($null -eq $candidate) { return }
    $setup = $candidate.Setup
    $index = $candidate.Index
    $details = $candidate.Details

    # Explicitly preserve apps and files. DynamicUpdate Disable avoids downloads
    # during Setup, /EULA Accept avoids the extra Windows 11 license dialog.
    # Explicitly specify the index already checked by DISM. No /Quiet or
    # compatibility bypass: the user must see Setup and its warnings.
    $args = ('/Auto Upgrade /ImageIndex {0} /DynamicUpdate Disable /EULA Accept' -f $index)
    Write-Host ''
    $targetVersion = [string]$details.Version
    if (($details.ServicePackBuild -ne '') -and ($details.ServicePackBuild -ne '0')) {
        $targetVersion += '.' + $details.ServicePackBuild
    }
    Write-Host $script:RepairMessages.EDITIONCOMPARISON -ForegroundColor Cyan
    Write-Host $script:RepairMessages.CurrentWindows -ForegroundColor Cyan
    Write-Host ($script:RepairMessages.InstalledWindowsName -f $OsCaption)
    Write-Host ($script:RepairMessages.InstalledWindowsEdition -f $OsProfile.Edition)
    Write-Host ($script:RepairMessages.InstalledWindowsVersion -f $OsProfile.Version)
    Write-Host ($script:RepairMessages.InstalledWindowsArchitecture -f $OsProfile.Architecture)
    Write-Host ($script:RepairMessages.InstalledWindowsLanguage -f $OsProfile.Language)
    Write-Host ($script:RepairMessages.ISOImageIndex0 -f $index) -ForegroundColor Cyan
    Write-Host ($script:RepairMessages.InstalledWindowsName -f $details.Name)
    Write-Host ($script:RepairMessages.InstalledWindowsEdition -f $details.Edition)
    Write-Host ($script:RepairMessages.InstalledWindowsVersion -f $targetVersion)
    Write-Host ($script:RepairMessages.InstalledWindowsArchitecture -f $details.Architecture)
    Write-Host ($script:RepairMessages.InstalledWindowsLanguage -f $details.Language)
    Write-Host ($script:RepairMessages.Installer0 -f $setup)
    Write-Host $script:RepairMessages.EditionArchitectureAndLanguage -ForegroundColor Green
    Write-Host $script:RepairMessages.CarefullyReviewBothEditions -ForegroundColor Yellow
    Write-Host ''
    $defaultChoice = if ($Optional) { 'N' } else { 'Y' }
    if ((Read-PSWinKitChoice -Prompt ($script:RepairMessages.StartAnInPlace -f $args) `
            -Choices @('Y', 'N') -Default $defaultChoice `
            -Messages $utility.CommonMessages) -ne 'Y') {
        Write-Host $script:RepairMessages.InstallationCanceledByThe
        return
    }
    try {
        # Windows Setup runs independently. The console remains open at script
        # exit only when the original launch was from Explorer.
        $process = Start-Process -FilePath $setup -ArgumentList $args -PassThru -ErrorAction Stop
        if ($null -eq $process) { throw $script:RepairMessages.StartProcessDidNot }
        $script:SetupLaunched = $true
        Write-Host ($script:RepairMessages.WindowsSetupStartedPID -f $process.Id) -ForegroundColor Green
    } catch [System.Management.Automation.PipelineStoppedException] {
        throw
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        $script:HadError = $true
        Write-Host ($script:RepairMessages.CouldNotStartWindows + $_.Exception.Message) -ForegroundColor Red
    }
}


function Try-RepairFromImage {
    param([string]$OsCaption, $OsProfile, [bool]$IsServer, [switch]$AskForDrive)
    $script:RepairISOOrigin = $null
    $image = Choose-Image -AskForDrive:$AskForDrive -OsProfile $OsProfile
    if ($null -eq $image) { return $null }
    $index = Choose-ImageIndex -ImagePath $image -OsCaption $OsCaption -OsProfile $OsProfile -IsServer $IsServer
    if ($null -eq $index) { return $null }
    # The image name/edition may match while its servicing build differs.
    # Show the image version so the user can diagnose a missing repair payload.
    $details = Get-ImageDetails -ImagePath $image -ImageIndex $index
    # Keep the exact media and selected edition for an optional in-place Setup.
    # This is only a candidate; Windows Setup performs its own compatibility check.
    $script:SelectedRepairImage = [string]$image
    $script:SelectedRepairIndex = [int]$index
    $script:SelectedRepairDetails = $details
    if (($null -ne $details) -and (-not [string]::IsNullOrEmpty($details.Version))) {
        $displayVersion = [string]$details.Version
        if (($details.ServicePackBuild -ne '') -and ($details.ServicePackBuild -ne '0')) {
            $displayVersion += ('.' + $details.ServicePackBuild)
        }
        Write-Host ($script:RepairMessages.WindowsVersion0ISO -f $OsProfile.Version, $displayVersion)
        if (($OsProfile.Version -ne '') -and ($details.Version -ine $OsProfile.Version)) {
            Write-Host $script:RepairMessages.VersionsDifferTheImage -ForegroundColor Yellow
            Write-Host $script:RepairMessages.DISMRestoreHealthNeedsThe -ForegroundColor Yellow
        }
    }
    Save-RepairISOHistory -ImagePath $image -ImageIndex $index -Details $details
    Reset-DismVerification
    if ([IO.Path]::GetExtension($image) -ieq '.swm') {
        # The native online repair source cannot be a split SWM. Export the
        # validated selected index, use temporary WIM:1, then clean staging.
        return (Invoke-RepairFromSplitWim -ImagePath $image -ImageIndex $index -OriginalDetails $details)
    }
    return (Run-Dism -ImagePath $image -ImageIndex $index)
}

$script:RepairRunHandled = $false
try {

    try {
        $folder = $env:TEMP
        $script:LogPath = Join-Path $folder ('WinRepair_{0}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
        Start-Transcript -Path $script:LogPath -ErrorAction Stop | Out-Null
        $script:TranscriptOn = $true
        Write-Host ($script:RepairMessages.RepairWindowsLogStarted + $script:LogPath)
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        Write-Host ($script:RepairMessages.CouldNotStartThe + $_.Exception.Message) -ForegroundColor Yellow
    }
    Write-Host ''

    $os = Get-WmiObject -Class Win32_OperatingSystem -ErrorAction Stop
    $version = [version]$os.Version
    $isServer = ([int]$os.ProductType -ne 1)
    $canRestoreHealth = ($version.Major -gt 6) -or (($version.Major -eq 6) -and ($version.Minor -ge 2))
    $edition = ''
    try { $edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID } catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
    $profile = Get-OsImageProfile -OperatingSystem $os -Edition $edition -IsServer $isServer

    $release = Get-WindowsRelease
    $osName = ([string]$os.Caption).Trim()
    if ($release) { $osName = '{0} {1}' -f $osName, $release }
    Write-Host ($script:RepairMessages.OS0Version1 -f $osName, $os.Version)
    Write-Host ($script:RepairMessages.Edition0Type1 -f $edition, $(if ($isServer) { 'Server' } else { 'Client' }))
    Write-Host ''
    Write-Host $script:RepairMessages.TheScriptDoesNot
    Write-Host $script:RepairMessages.CtrlCCancelAll -ForegroundColor Yellow
    Write-Host ''

    $anyAttention = $false
    $anyScheduled = $false
    $systemNeedsAttention = $false
    $systemScheduled = $false
    foreach ($drive in @(Get-RepairVolumes)) {
        $script:VolumeStatus = $script:RepairMessages.NotChecked
        $script:VolumeNeedsAttention = $false
        $script:VolumeScheduled = $false
        Test-SystemVolume -OsVersion $version -Drive $drive
        $script:VolumeChecks += [pscustomobject]@{
            Drive = $drive
            Status = $script:VolumeStatus
            NeedsAttention = $script:VolumeNeedsAttention
            Scheduled = $script:VolumeScheduled
        }
        if ($script:VolumeNeedsAttention) { $anyAttention = $true }
        if ($script:VolumeScheduled) { $anyScheduled = $true }
        if ($drive -ieq $env:SystemDrive) {
            $systemNeedsAttention = $script:VolumeNeedsAttention
            $systemScheduled = $script:VolumeScheduled
        }
    }
    $script:VolumeNeedsAttention = $anyAttention
    $script:VolumeScheduled = $anyScheduled
    $skipWindowsRepair = $systemScheduled
    if ($systemNeedsAttention -and (-not $skipWindowsRepair)) {
        Write-Host $script:RepairMessages.FileSystemIntegrityCould -ForegroundColor Yellow
        if ((Read-PSWinKitChoice -Prompt $script:RepairMessages.ContinueWithDISMSFC `
                -Choices @('Y', 'N') -Default 'N' `
                -Messages $utility.CommonMessages) -eq 'N') {
            $skipWindowsRepair = $true
        }
    }
    if ($skipWindowsRepair) {
        Write-Host $script:RepairMessages.DISMAndSFCSkipped -ForegroundColor Yellow
    } else {
        if (-not $canRestoreHealth) {
            Write-Host ''
            Write-Host $script:RepairMessages.DISMRestoreHealthIsNot -ForegroundColor Yellow
            Write-Host $script:RepairMessages.OnlySFCWillRun
            Write-Host 'https://www.catalog.update.microsoft.com/Search.aspx?q=KB947821'
        } else {
            if ($isServer) {
                Write-Host ''
                Write-Host $script:RepairMessages.WindowsServerSpecifyAn -ForegroundColor Yellow
                $script:DiskResult = Try-RepairFromImage -OsCaption $os.Caption -OsProfile $profile -IsServer $isServer
                if ($null -eq $script:DiskResult) {
                    Write-Host $script:RepairMessages.NoSourceSelectedRunning
                    $script:DiskResult = Run-Dism -ImagePath $null -ImageIndex 0
                }
            } else {
                Write-Host ''
                Write-Host $script:RepairMessages.WindowsClientTryingDISM -ForegroundColor Cyan
                $script:DiskResult = Run-Dism -ImagePath $null -ImageIndex 0
            }
            if (Test-DismNeedsAlternative -Code $script:DiskResult) {
                if ($null -eq $script:SelectedRepairImage) {
                    # The first attempt used the built-in/default source.
                    # A mounted ISO can now be entered without an extra Y/N prompt.
                    Write-Host ''
                    Write-Host $script:RepairMessages.DISMCouldNotRepair -ForegroundColor Yellow
                    $ret = Try-RepairFromImage -OsCaption $os.Caption -OsProfile $profile -IsServer $isServer
                    if ($null -ne $ret) { $script:DiskResult = $ret }
                    else { Write-Host $script:RepairMessages.NoRepairSourceSelected -ForegroundColor Yellow }
                } elseif ((Read-PSWinKitChoice -Prompt $script:RepairMessages.RepairWithTheSelected `
                        -Choices @('Y', 'N') -Default 'Y' `
                        -Messages $utility.CommonMessages) -eq 'Y') {
                    $ret = Try-RepairFromImage -OsCaption $os.Caption -OsProfile $profile -IsServer $isServer -AskForDrive
                    if ($null -ne $ret) { $script:DiskResult = $ret }
                    else { Write-Host $script:RepairMessages.RetryUsingISOCanceled -ForegroundColor Yellow }
                }
            }
        }

        # SFC must NOT be in finally: Ctrl+C must not launch the next repair operation.
        Write-Host ''
        Write-Host $script:RepairMessages.CheckingSystemFilesSFC -ForegroundColor Cyan
        $sfcCursor = $null
        # Only collect SFC evidence for the new optional-Setup path; no extra scan.
        if ($script:DismNoCorruptionDetected -and -not $isServer -and $version -ge [version]'10.0' -and
            $null -eq $script:SelectedRepairImage -and -not $script:VolumeNeedsAttention -and -not $script:VolumeScheduled) {
            $sfcCursor = New-DismCbsCursor
        }
        try {
            $script:SfcResult = Invoke-RepairExecutable -Executable $script:SfcExe -Arguments '/scannow'
            if ($null -ne $sfcCursor -and $script:SfcResult -eq 0) {
                $script:SfcCleanConfirmed = Test-SfcCleanReport -Cursor $sfcCursor
            }
        } finally {
            if ($null -ne $sfcCursor -and $null -ne $sfcCursor.Stream) { $sfcCursor.Stream.Dispose() }
        }
    }
    Write-Host ''
    Write-Host $script:RepairMessages.SUMMARY -ForegroundColor Cyan
    Write-Host $script:RepairMessages.CheckedVolumes
    foreach ($check in $script:VolumeChecks) {
        $statusText = Get-VolumeStatusText -Status ([string]$check.Status)
        $statusColor = if (-not $check.NeedsAttention) { 'Green' } else { 'Yellow' }
        Write-Host ('  {0} {1}' -f $check.Drive, $statusText) -ForegroundColor $statusColor
    }
    if ($script:VolumeScheduled) { Write-Host $script:RepairMessages.RepairScheduledAtStartup -ForegroundColor Yellow }
    if ($null -ne $script:DiskResult) {
        Write-Host ('DISM RestoreHealth: ' + (Format-RepairToolResult -Code $script:DiskResult -Dism))
        if ($null -ne $script:DismScanCode) {
            Write-Host ('DISM ScanHealth: ' + (Format-RepairToolResult -Code $script:DismScanCode -Dism))
        }
        Write-DismVerificationSummary
    } else {
        Write-Host $script:RepairMessages.DISMNotRunOr
    }
    if ($null -ne $script:SfcResult) {
        Write-Host ('SFC:  ' + (Format-RepairToolResult -Code $script:SfcResult))
    } else {
        Write-Host $script:RepairMessages.SFCNotRun
    }
    Write-Host $script:RepairMessages.AlsoEvaluateTheSFC
    Write-Host ($script:RepairMessages.DISMLog + (Join-Path $env:SystemRoot 'Logs\DISM\dism.log'))
    Write-Host ($script:RepairMessages.CBSLog + (Join-Path $env:SystemRoot 'Logs\CBS\CBS.log'))
    if ($script:LogPath -ne $null -and $script:TranscriptOn) {
        Write-Host ($script:RepairMessages.RepairWindowsLogStarted + $script:LogPath)
    }
    if (Test-DismNeedsAlternative -Code $script:DiskResult) {
        Write-Host $script:RepairMessages.DISMDidNotRepair -ForegroundColor Yellow
        Write-Host ''
        Write-Host $script:RepairMessages.IfDISMISORepair -ForegroundColor Yellow
        Write-Host $script:RepairMessages.ConsiderInstallingACompatible
        Write-Host $script:RepairMessages.MountAnISOFrom
        Write-Host $script:RepairMessages.SelectKeepPersonalFiles
        Write-Host $script:RepairMessages.IfThatOptionIs
        Write-Host $script:RepairMessages.BackUpImportantData
        $script:HadError = $true
    }
    if (Test-DismNeedsAttention -Code $script:DiskResult) { $script:HadError = $true }
    if (($null -ne $script:SfcResult) -and ($script:SfcResult -ne 0)) { $script:HadError = $true }
    if ($script:VolumeNeedsAttention) { $script:HadError = $true }
    if ($script:DiskResult -eq 3010 -or $script:DismRebootRequired) { Write-Host $script:RepairMessages.DISMReportedThatA -ForegroundColor Yellow }

    if (Test-DismNeedsAttention -Code $script:DiskResult) {
        Write-Host ''
        Write-Host $script:RepairMessages.RecentCharacteristicCBSErrors -ForegroundColor Yellow
        Write-Host 'Get-Content -LiteralPath "$env:windir\Logs\CBS\CBS.log" -Tail 20000 | Select-String -Pattern "CSI Payload Corrupt","CBS_E_","Missing replacement","Failed to resolve","0x800f" | Select-Object -Last 30'
    }
    if ((Test-DismNeedsAlternative -Code $script:DiskResult) -and (-not $script:VolumeScheduled)) {
        Offer-InPlaceWindowsSetup -OsCaption $os.Caption -OsProfile $profile -IsServer $isServer -OsVersion $version
    } elseif (-not $isServer -and $version -ge [version]'10.0' -and
        $script:DiskResult -eq 0 -and $script:DismNoCorruptionDetected -and
        $script:SfcResult -eq 0 -and $null -eq $script:SelectedRepairImage -and
        -not $script:DismRebootRequired -and -not $script:HadError -and
        -not $script:VolumeScheduled -and -not $script:VolumeNeedsAttention -and
        @($script:VolumeChecks | Where-Object Status -eq 'Repaired').Count -eq 0) {
        # A clean DISM result does not rule out a persistent Windows problem.
        # Do not ask for ISO or an image index. Only offer Setup after a clean
        # SFC report and a uniquely verified installer are available.
        if ($script:SfcCleanConfirmed) {
            Write-Host ''
            Write-Host $script:RepairMessages.OptionalSetupIfProblemPersists -ForegroundColor Yellow
            $candidate = $null
            try { $candidate = Find-AvailableInPlaceSetup -OsProfile $profile }
            catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
            if ($null -ne $candidate) {
                $script:SelectedRepairImage = $candidate.Image
                $script:SelectedRepairIndex = $candidate.Index
                $script:SelectedRepairDetails = $candidate.Details
                try {
                    Offer-InPlaceWindowsSetup -OsCaption $os.Caption -OsProfile $profile -IsServer $isServer -OsVersion $version -Optional
                } finally {
                    if ($candidate.MountedISO -and -not $script:SetupLaunched) {
                        try { Dismount-DiskImage -ImagePath $candidate.MountedISO -ErrorAction Stop | Out-Null }
                        catch { if (Test-PSWinKitInterruption -ErrorRecord $_) { throw } }
                    }
                }
            }
        }
    }
    if ($script:VolumeScheduled) {
        Write-Host $script:RepairMessages.SaveYourFilesBefore
        $script:RestartRequested = (Read-PSWinKitChoice `
            -Prompt $script:RepairMessages.RestartTheComputerNow `
            -Choices @('Y', 'N') -Default 'N' `
            -Messages $utility.CommonMessages) -eq 'Y'
    }
    if ($script:RestartRequested) {
        try {
            Restart-Computer -ErrorAction Stop
            $script:RestartInitiated = $true
        } catch [System.Management.Automation.PipelineStoppedException] {
            throw
        } catch {
            if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
            Write-Host ($script:RepairMessages.CouldNotRestartThe + $_.Exception.Message) -ForegroundColor Red
            $script:HadError = $true
        }
    }
    $script:RepairRunHandled = $true
} catch {
    $script:RepairRunHandled = $true
    Set-PSWinKitInterruption -Utility $utility -ErrorRecord $_
    if (-not $utility.InterruptedByUser) {
        Write-Host ($script:RepairMessages.RepairWindowsError + $_.Exception.Message) -ForegroundColor Red
        $script:HadError = $true
    }
} finally {
    # Ctrl+C can bypass catch in Windows PowerShell 5.1. Do not treat a normal
    # error caught above as a cancellation, and never start repairs in finally.
    Set-PSWinKitInterruption -Utility $utility -BypassedCatch:(-not $script:RepairRunHandled)
    if ($script:TranscriptOn) {
        try { Stop-Transcript | Out-Null } catch { }
    }
    if ($script:RepairCatalogTouched -and -not $utility.InterruptedByUser) {
        try { Merge-PSWinKitImageCatalog }
        catch { Write-Host ($script:RepairMessages.ISOHistoryMergeFailed -f $_.Exception.Message) -ForegroundColor Yellow }
    }
    if ($script:RestartInitiated) { $utility.PauseOnExit = $false }
    Stop-Utility -Utility $utility
}
if ($script:HadError -or $utility.InterruptedByUser) { exit 1 } else { exit 0 }
