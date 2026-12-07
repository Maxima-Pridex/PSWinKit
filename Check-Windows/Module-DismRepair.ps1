#requires -Version 5.1
# Local DISM verification and bounded retries. No changes to servicing policies.
# Dot-sourced by Check-Windows after Start-Utility.

$script:DismVerificationState = 'NotRun'
$script:DismRebootRequired = $false
$script:DismScanCode = $null
$script:DismNoCorruptionDetected = $false
$script:DismMaxPasses = 5 # Automatic attempts per repair source; source selection is unchanged.
$script:DismCbsTailLimit = 16MB

function Reset-DismVerification {
    $script:DismVerificationState = 'NotRun'
    $script:DismRebootRequired = $false
    $script:DismScanCode = $null
    $script:DismNoCorruptionDetected = $false
}

function Open-DismCbsLog {
    param([string]$Path)
    return [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
}

function Read-DismCbsBytes {
    param([IO.Stream]$Stream, [long]$Offset, [int]$Count)
    $buffer = New-Object byte[] $Count
    $Stream.Position = $Offset
    $read = 0
    while ($read -lt $Count) {
        $n = $Stream.Read($buffer, $read, $Count - $read)
        if ($n -eq 0) { break }
        $read += $n
    }
    if ($read -ne $Count) { throw 'CBS.log changed while reading.' }
    # Return the byte array as one object (including an empty array).
    return ,$buffer
}

function New-DismCbsCursor {
    $path = Join-Path $env:SystemRoot 'Logs\CBS\CBS.log'
    $cursor = [pscustomobject]@{
        Path = $path; Stream = $null; Offset = [long]0; Anchor = ''; AnchorLength = 0; Usable = $false
    }
    try {
        if (-not [IO.File]::Exists($path)) {
            # A newly created log can be read from its beginning.
            $cursor.Usable = $true
            return $cursor
        }
        $cursor.Stream = Open-DismCbsLog -Path $path
        $cursor.Offset = $cursor.Stream.Length
        $cursor.AnchorLength = [int][Math]::Min(256, $cursor.Offset)
        if ($cursor.AnchorLength -gt 0) {
            $bytes = Read-DismCbsBytes -Stream $cursor.Stream `
                -Offset ($cursor.Offset - $cursor.AnchorLength) -Count $cursor.AnchorLength
            $cursor.Anchor = [Convert]::ToBase64String($bytes)
        }
        $cursor.Usable = $true
    } catch {
        if ($null -ne $cursor.Stream) { $cursor.Stream.Dispose(); $cursor.Stream = $null }
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        Write-Host ($script:RepairMessages.DISMRepairCbsUnavailable -f $_.Exception.Message) -ForegroundColor Yellow
    }
    return $cursor
}

function Test-DismCbsAnchor {
    param([IO.Stream]$Stream, $Cursor)
    if ($Stream.Length -lt $Cursor.Offset) { return $false }
    if ($Cursor.AnchorLength -eq 0) { return $false }
    $bytes = Read-DismCbsBytes -Stream $Stream `
        -Offset ($Cursor.Offset - $Cursor.AnchorLength) -Count $Cursor.AnchorLength
    return ([Convert]::ToBase64String($bytes) -ceq $Cursor.Anchor)
}

function Read-DismCbsTail {
    param([IO.Stream]$Stream, [long]$Offset)
    $length = $Stream.Length
    if ($length -le $Offset) { return '' }
    # Do not load gigabyte-sized logs. The CheckSUR report is near the end.
    $start = [Math]::Max($Offset, $length - $script:DismCbsTailLimit)
    $bytes = Read-DismCbsBytes -Stream $Stream -Offset $start -Count ([int]($length - $start))
    $body = [Text.Encoding]::UTF8.GetString($bytes)
    if ($start -gt $Offset) {
        # A capped window may start halfway through a UTF-8 character or line.
        $lineEnd = $body.IndexOf("`n")
        if ($lineEnd -lt 0) { return '' }
        $body = $body.Substring($lineEnd + 1)
    }
    return $body
}

function ConvertFrom-DismCbsReport {
    param([string]$Text)
    $reader = [IO.StringReader]::new($Text)
    $items = @{}
    $detected = $null
    $repaired = $null
    $latest = $null
    $awaitSession = $false
    $reportCount = 0
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            # Only (p) records from the current CheckSUR report are identities.
            # Other CSI/CBS errors are not a complete corruption inventory.
            if ($line -match '\bCBS\s+\(p\)\s+(?<kind>.+?)\s+\([a-z]\)\s+(?<item>.+?)\s*$') {
                $kind = $Matches['kind'].Trim()
                $item = $Matches['item'].Trim()
                if ($kind -match 'Corrupt|Missing|Mismatch|Invalid|Damaged') {
                    $items[($kind + '|' + $item)] = $true
                }
            } elseif ($line -match '\bCBS\s+Total Detected Corruption:\s*(\d+)') {
                $detected = [long]$Matches[1]
                $repaired = $null
            } elseif ($line -match '\bCBS\s+Total Repaired Corruption:\s*(\d+)') {
                $repaired = [long]$Matches[1]
            } elseif ($line -match '\bCBS\s+CheckSur:\s+hrStatus:\s*(0x[0-9a-f]+)') {
                $hr = $Matches[1]
                $reportCount++
                if ($null -ne $detected -and $null -ne $repaired) {
                    $latest = [pscustomobject]@{
                        Detected = $detected; Repaired = $repaired; HResult = $hr
                        CompleteItems = ($items.Count -eq $detected)
                        Items = @($items.Keys); RebootRequired = $false
                        DownloadResults = ''; RepairNeeded = $null
                        SessionHResult = $null; ReportCount = $reportCount
                    }
                    if ($line -match 'download results:\s*(.*)$') {
                        $latest.DownloadResults = $Matches[1].Trim()
                    }
                    $awaitSession = $true
                } else {
                    # Do not reuse a previous operation's summary if the last one is incomplete.
                    $latest = $null
                    $awaitSession = $false
                }
                $items = @{}
                $detected = $null
                $repaired = $null
            } elseif ($awaitSession -and $line -match '\bCBS\s+Session:.*?finalized\.\s+Reboot required:\s*(yes|no),\s*RepairNeeded:\s*(yes|no)') {
                $latest.RebootRequired = ($Matches[1] -eq 'yes')
                $latest.RepairNeeded = ($Matches[2] -eq 'yes')
                if ($line -match '\[HRESULT\s*=\s*(0x[0-9a-f]+)\b') {
                    $latest.SessionHResult = $Matches[1]
                }
                $awaitSession = $false
            }
        }
    } finally { $reader.Dispose() }
    # A trailing, incomplete report must not be mistaken for the current result.
    if ($null -ne $detected -or $null -ne $repaired -or $items.Count -gt 0) { return $null }
    return $latest
}

function Get-DismCbsReport {
    param($Cursor)
    if (-not $Cursor.Usable) { return $null }
    $current = $null
    try {
        # Keep the original open handle across log rotation, even when CBS.log
        # has been renamed. Read the new active log as well if it is different.
        if ([IO.File]::Exists($Cursor.Path)) { $current = Open-DismCbsLog -Path $Cursor.Path }
        $parts = @()
        $same = $false
        if ($null -ne $Cursor.Stream) {
            if ($null -ne $current) { $same = Test-DismCbsAnchor -Stream $current -Cursor $Cursor }
            if ($same) {
                $parts += Read-DismCbsTail -Stream $current -Offset $Cursor.Offset
            } else {
                if (Test-DismCbsAnchor -Stream $Cursor.Stream -Cursor $Cursor) {
                    $parts += Read-DismCbsTail -Stream $Cursor.Stream -Offset $Cursor.Offset
                } elseif ($Cursor.Offset -eq 0 -and $null -eq $current) {
                    $parts += Read-DismCbsTail -Stream $Cursor.Stream -Offset 0
                }
                if ($null -ne $current) { $parts += Read-DismCbsTail -Stream $current -Offset 0 }
            }
        } elseif ($null -ne $current) {
            $parts += Read-DismCbsTail -Stream $current -Offset 0
        }
        $report = ConvertFrom-DismCbsReport -Text ($parts -join "`n")
        return $report
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        Write-Host ($script:RepairMessages.DISMRepairCbsUnavailable -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    } finally {
        if ($null -ne $current) { $current.Dispose() }
    }
}

function Invoke-DismTrackedOperation {
    param([string]$Arguments, [switch]$Scan)
    $cursor = New-DismCbsCursor
    $lines = @()
    try {
        if ($Scan) {
            $code = Invoke-RepairExecutable -Executable $script:DismExe -Arguments $Arguments -ScanOutput ([ref]$lines)
        } else {
            $code = Invoke-RepairExecutable -Executable $script:DismExe -Arguments $Arguments
        }
        $report = Get-DismCbsReport -Cursor $cursor
        return [pscustomobject]@{ Code = $code; Report = $report; Output = @($lines) }
    } finally {
        if ($null -ne $cursor.Stream) { $cursor.Stream.Dispose() }
    }
}

function Write-DismCbsReport {
    param($Report)
    if ($null -eq $Report) {
        Write-Host $script:RepairMessages.DISMRepairCbsNoReport -ForegroundColor Yellow
        return
    }
    Write-Host ($script:RepairMessages.DISMRepairCbsCounts -f $Report.Detected, $Report.Repaired)
    if ($Report.DownloadResults -and $Report.DownloadResults -ne '<none>') {
        Write-Host ('CBS: ' + $Report.DownloadResults) -ForegroundColor DarkGray
    }
    if ($Report.HResult -notmatch '^0x0+$') {
        Write-Host ('CBS HRESULT: ' + $Report.HResult) -ForegroundColor Yellow
    }
}

function Get-DismScanState {
    param($Operation)
    if ($Operation.Code -ne 0) { return 'Unknown' }
    # ScanHealth exit code 0 means the scan ran successfully, not that the
    # component store is healthy. Parse its /English result independently of CBS.
    foreach ($line in $Operation.Output) {
        if ($line -match '^\s*No component store corruption detected\.?\s*$') { return 'Healthy' }
        if ($line -match '^\s*The component store is repairable\.?\s*$') { return 'Repairable' }
        if ($line -match '^\s*The component store (?:cannot be repaired|is not repairable)\.?\s*$') { return 'Unrepairable' }
    }
    # Older builds may use different wording; a coherent fresh CBS result is
    # sufficient only when the session explicitly says no repair is needed.
    $report = $Operation.Report
    if ($null -ne $report -and $report.HResult -match '^0x0+$') {
        if ($report.Detected -eq 0 -and $report.RepairNeeded -eq $false) { return 'Healthy' }
        if ($report.Detected -gt 0 -and $report.RepairNeeded -eq $true) { return 'Repairable' }
    }
    return 'Unknown'
}

function Test-DismCleanRestoreReport {
    param($Report)
    # Skip a redundant scan only for a complete, unambiguous clean CBS report.
    # An absent final session status or a failed download requires ScanHealth.
    if ($null -eq $Report -or $Report.ReportCount -ne 1 -or -not $Report.CompleteItems) { return $false }
    if ($null -eq $Report.Detected -or $null -eq $Report.Repaired -or
        $Report.Detected -ne 0 -or $Report.Repaired -ne 0) { return $false }
    if ($Report.HResult -notmatch '^0x0+$' -or $Report.SessionHResult -notmatch '^0x0+$' -or
        $Report.RepairNeeded -ne $false -or $Report.RebootRequired -ne $false) { return $false }
    $downloads = $Report.DownloadResults
    return ($downloads -eq '<none>' -or $downloads -match '^(?:[^:;]+:0x0+;)+(?:\s*)$')
}

function Test-DismRepairProgress {
    param($Before, $After, $Repair, [int]$Pass)
    if ($null -eq $After -or $After.Detected -le 0 -or $After.HResult -notmatch '^0x0+$') { return $false }
    $baseline = $Before
    # No preliminary ScanHealth: use the first RestoreHealth's report when
    # its detection inventory is available. If it is incomplete, confirmed
    # repairs are sufficient to permit one additional pass.
    if ($null -eq $baseline -and $Pass -eq 1) { $baseline = $Repair }
    if ($null -eq $baseline) { return $false }
    if ($After.Detected -lt $baseline.Detected) { return $true }
    if ($baseline.CompleteItems -and $After.CompleteItems -and $baseline.Detected -gt 0) {
        $remaining = @{}
        foreach ($item in $After.Items) { $remaining[$item] = $true }
        foreach ($item in $baseline.Items) {
            if (-not $remaining.ContainsKey($item)) { return $true }
        }
        # Even if RestoreHealth reported repairs, the complete previous set
        # is still present. Do not retry on the basis of its exit code alone.
        return $false
    }
    return ($Pass -eq 1 -and $null -ne $Repair -and $Repair.Repaired -gt 0)
}

function Get-DismReportFingerprint {
    param($Report)
    if ($null -eq $Report -or -not $Report.CompleteItems) { return $null }
    # Detect oscillating sets without retaining large strings for every pass.
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $text = ($Report.Items | Sort-Object) -join "`n"
        return [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text.ToLowerInvariant())))
    } finally { $sha.Dispose() }
}

function Test-DismNeedsAlternative {
    param($Code)
    if ($null -eq $Code -or $Code -eq 3010 -or $script:DismRebootRequired) { return $false }
    return ($Code -ne 0 -or $script:DismVerificationState -in @('Repairable', 'Unrepairable'))
}

function Test-DismNeedsAttention {
    param($Code)
    if (Test-DismNeedsAlternative -Code $Code) { return $true }
    return ($null -ne $Code -and $Code -ne 3010 -and -not $script:DismRebootRequired -and
        $script:DismVerificationState -eq 'Unknown')
}

function Write-DismVerificationSummary {
    switch ($script:DismVerificationState) {
        'Healthy' { Write-Host $script:RepairMessages.DISMRepairHealthy -ForegroundColor Green }
        'CleanRestore' { Write-Host $script:RepairMessages.DISMRepairCleanRestore -ForegroundColor Green }
        'Repairable' { Write-Host $script:RepairMessages.DISMRepairRemaining -ForegroundColor Yellow }
        'Unrepairable' { Write-Host $script:RepairMessages.DISMRepairUnrepairable -ForegroundColor Red }
        'Unknown' { Write-Host $script:RepairMessages.DISMRepairNotConfirmed -ForegroundColor Yellow }
    }
}

function Invoke-DismRepairPasses {
    param([string]$Arguments)
    Reset-DismVerification
    $previous = $null
    $seen = @{}
    $code = 1
    for ($pass = 1; $pass -le $script:DismMaxPasses; $pass++) {
        if ($pass -gt 1) { Write-Host '' }
        Write-Host ($script:RepairMessages.DISMRepairPass -f $pass, $script:DismMaxPasses) -ForegroundColor Cyan
        $repair = Invoke-DismTrackedOperation -Arguments $Arguments
        $code = $repair.Code
        $color = if ($code -eq 0) { 'Green' } elseif ($code -eq 3010) { 'Yellow' } else { 'Red' }
        Write-Host ('DISM RestoreHealth: ' + (Format-RepairToolResult -Code $code -Dism)) -ForegroundColor $color
        Write-DismCbsReport -Report $repair.Report
        if ($code -eq 3010 -or ($null -ne $repair.Report -and $repair.Report.RebootRequired)) {
            $script:DismRebootRequired = $true
            $script:DismVerificationState = 'NotRun'
            break
        }
        # A failed repair should use the existing alternate-source workflow,
        # not repeat the same failed download or hide its actual exit code.
        if ($code -ne 0) { $script:DismVerificationState = 'Unknown'; break }
        # Never skip the verification of a previous repair pass.
        if ($pass -eq 1 -and (Test-DismCleanRestoreReport -Report $repair.Report)) {
            $script:DismNoCorruptionDetected = $true
            $script:DismVerificationState = 'CleanRestore'
            Write-DismVerificationSummary
            break
        }

        Write-Host ''
        Write-Host $script:RepairMessages.DISMRepairScan -ForegroundColor Cyan
        $scan = Invoke-DismTrackedOperation -Arguments '/English /Online /Cleanup-Image /ScanHealth' -Scan
        $script:DismScanCode = $scan.Code
        # ScanHealth does not repair: a report claiming repairs is not a
        # reliable inventory for this scan (another servicing session may run).
        if ($null -ne $scan.Report -and $scan.Report.Repaired -gt 0) { $scan.Report = $null }
        $script:DismVerificationState = Get-DismScanState -Operation $scan
        Write-Host ('DISM ScanHealth: ' + (Format-RepairToolResult -Code $scan.Code -Dism))
        Write-DismCbsReport -Report $scan.Report
        if ($scan.Code -eq 3010 -or ($null -ne $scan.Report -and $scan.Report.RebootRequired)) {
            $script:DismRebootRequired = $true
            break
        }
        # Treat conflicting native and CBS results as unconfirmed, not healthy.
        if ($script:DismVerificationState -eq 'Healthy' -and $null -ne $scan.Report -and $scan.Report.Detected -gt 0) {
            $script:DismVerificationState = 'Unknown'
        }
        # A clean verification after the very first RestoreHealth can also
        # establish that no repairs were needed, even if its report lacked
        # the final session marker needed to skip ScanHealth altogether.
        if ($pass -eq 1 -and $script:DismVerificationState -eq 'Healthy' -and
            $null -ne $repair.Report -and $repair.Report.ReportCount -eq 1 -and
            $repair.Report.CompleteItems -and $null -ne $repair.Report.Detected -and
            $null -ne $repair.Report.Repaired -and $repair.Report.Detected -eq 0 -and
            $repair.Report.Repaired -eq 0 -and $repair.Report.HResult -match '^0x0+$' -and
            $repair.Report.RepairNeeded -ne $true -and
            (-not $repair.Report.SessionHResult -or $repair.Report.SessionHResult -match '^0x0+$') -and
            ($repair.Report.DownloadResults -eq '<none>' -or
                $repair.Report.DownloadResults -match '^(?:[^:;]+:0x0+;)+(?:\s*)$')) {
            $script:DismNoCorruptionDetected = $true
        }
        Write-DismVerificationSummary
        if ($script:DismVerificationState -ne 'Repairable') { break }
        $fingerprint = Get-DismReportFingerprint -Report $scan.Report
        if ($fingerprint -and $seen.ContainsKey($fingerprint)) {
            Write-Host $script:RepairMessages.DISMRepairRepeatedSet -ForegroundColor Yellow
            break
        }
        if ($fingerprint) { $seen[$fingerprint] = $true }
        if (-not (Test-DismRepairProgress -Before $previous -After $scan.Report -Repair $repair.Report -Pass $pass)) {
            Write-Host $script:RepairMessages.DISMRepairNoProgress -ForegroundColor Yellow
            break
        }
        if ($pass -eq $script:DismMaxPasses) {
            Write-Host $script:RepairMessages.DISMRepairPassLimit -ForegroundColor Yellow
            break
        }
        $previous = $scan.Report
        Write-Host $script:RepairMessages.DISMRepairRetry -ForegroundColor Cyan
    }
    return $code
}

# SFC can return zero after repairs as well as after a clean scan. Preserve its
# native console output and inspect only fresh, complete [SR] log records.
function Test-SfcCleanReport {
    param($Cursor)
    $current = $null
    try {
        if ($null -eq $Cursor -or -not $Cursor.Usable -or $null -eq $Cursor.Stream) { return $false }
        $current = Open-DismCbsLog -Path $Cursor.Path
        if (-not (Test-DismCbsAnchor -Stream $current -Cursor $Cursor)) { return $false }
        $length = $current.Length - $Cursor.Offset
        if ($length -le 0 -or $length -gt $script:DismCbsTailLimit) { return $false }
        $bytes = Read-DismCbsBytes -Stream $current -Offset $Cursor.Offset -Count ([int]$length)
        $body = [Text.Encoding]::UTF8.GetString($bytes)
        $verified = $false
        $verifyComplete = $false
        $repairZero = $false
        $repairComplete = $false
        foreach ($line in ($body -split '\r?\n')) {
            $entryMatch = [regex]::Match($line, '\[SR\]\s*(.+?)\s*$')
            if (-not $entryMatch.Success) { continue }
            $entry = $entryMatch.Groups[1].Value
            if ($entry -match '^Verifying [1-9][0-9]* components?\.?$') { $verified = $true }
            elseif ($entry -match '^Verify complete\.?$') { $verifyComplete = $true }
            elseif ($entry -match '^Repairing 0 components?\.?$') { $repairZero = $true; $repairComplete = $false }
            elseif ($entry -match '^Repair complete\.?$') { if ($repairZero) { $repairComplete = $true } }
            elseif ($entry -match '^Beginning Verify and Repair transaction\.?$') { }
            else { return $false } # actual repairs, failures, or unrecognized records
        }
        return ($verified -and $verifyComplete -and $repairZero -and $repairComplete)
    } catch {
        if (Test-PSWinKitInterruption -ErrorRecord $_) { throw }
        return $false
    } finally {
        if ($null -ne $current) { $current.Dispose() }
    }
}
