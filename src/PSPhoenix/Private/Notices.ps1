# Notices (docs/design.md -> Notices): what needs attention, said where people look - a new
# PowerShell window - instead of only in phx status, which nobody types while the background run
# goes well, and that a newer PSPhoenix is out (Updates.ps1). Every run writes notice.txt next to
# the state, one notice a line as "<key><TAB><text>", and removes it when nothing is due. phx
# notices on puts a few lines in the
# profile that print the file and remove it: they never import this module - that would load the
# engine into every window (#98) - and never go online.

# A notice of the same thing again, at the soonest: once a day.
$script:PhxNoticeEvery = [TimeSpan]::FromDays(1)
# Something counts as failing from this many runs in a row on: one failure can be a passing glitch.
$script:PhxNoticeAfterRuns = 2
$script:PhxNoticesBegin = '# >>> PSPhoenix notices >>> (phx notices off removes this block)'
$script:PhxNoticesEnd = '# <<< PSPhoenix notices <<<'

function Get-PhxNoticePath { Join-PhxPath (Get-PhxStateDir) 'notice.txt' }

function Get-PhxProfilePath {
    # The profile of every PowerShell host of this user (profile.ps1): the console, Windows
    # Terminal and the editors' terminals alike. Its own function, so the tests point it elsewhere.
    $path = $PROFILE.CurrentUserAllHosts
    if ($path) { return $path }
    # A host without $PROFILE (pwsh -NoProfile sets it all the same, but not every host does).
    $dir = if ($script:OnWindows) { Join-PhxPath ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell' } else { Join-PhxPath (Get-PhxXdgDir 'XDG_CONFIG_HOME' '.config') 'powershell' }
    Join-PhxPath $dir 'profile.ps1'
}

function Format-PhxNoticeDate {
    # "4 Dec", or "4 Dec 2025" when it is not this year: short enough for one line.
    param([datetime]$Utc, [datetime]$Now = [DateTime]::UtcNow)
    $local = $Utc.ToLocalTime()
    $format = if ($local.Year -eq $Now.ToLocalTime().Year) { 'd MMM' } else { 'd MMM yyyy' }
    $local.ToString($format, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-PhxActiveNotice {
    # What needs attention now, each a key, a line of text and how often it may come back: a
    # provider - or the run itself - that failed $script:PhxNoticeAfterRuns runs in a row or more,
    # and - with -Updates (phx update notify on) - a newer PSPhoenix, once a week.
    param([Parameter(Mandatory)][PSPhoenix.Engine.PhxState]$State, [datetime]$Now = [DateTime]::UtcNow, [switch]$Updates)
    $newer = if ($Updates) { Get-PhxNewerRelease -State $State }
    if ($newer) {
        [pscustomobject]@{ Key = "update:$newer"; Text = "phx: PSPhoenix $newer is out (you have $(Get-PhxVersion)) - $(Get-PhxUpdateCommand (Get-PhxInstallMethod))"; Every = $script:PhxUpdateNoticeEvery }
    }
    foreach ($name in @($State.Failing.Keys | Sort-Object)) {
        $failure = $State.Failing[$name]
        if ($failure.Runs -lt $script:PhxNoticeAfterRuns) { continue }
        $since = Format-PhxNoticeDate -Utc $failure.Since -Now $Now
        $what = if ($name -eq 'run') { 'the backup run has' } else { "the backup of $name has" }
        [pscustomobject]@{ Key = "failed:$name"; Text = "phx: $what failed since $since ($($failure.Runs) runs in a row) - phx status"; Every = $script:PhxNoticeEvery }
    }
}

function Read-PhxNoticeFile {
    # The notices in notice.txt that nobody saw yet: key -> text.
    $notices = [ordered]@{}
    $path = Get-PhxNoticePath
    if (-not [IO.File]::Exists($path)) { return $notices }
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $key, $text = $line -split "`t", 2
        if ($key -and $text) { $notices[$key] = $text }
    }
    $notices
}

function Update-PhxNoticeFile {
    # After a run: notice.txt holds what needs attention and may be said now. A notice still in the
    # file stays (with its text brought up to date); one that is not is added when it was not
    # written in the last $_.Every; one that no longer applies goes, and so does its record in the
    # state, so the next failure is said at once. Nothing left: no file.
    param([Parameter(Mandatory)][PSPhoenix.Engine.PhxState]$State, [datetime]$Now = [DateTime]::UtcNow, [switch]$Updates)
    $active = @(Get-PhxActiveNotice -State $State -Now $Now -Updates:$Updates)
    $waiting = Read-PhxNoticeFile
    $lines = foreach ($notice in $active) {
        $written = [datetime]::MinValue
        $due = -not $State.Notices.TryGetValue($notice.Key, [ref]$written) -or ($Now - $written) -ge $notice.Every
        if (-not $waiting.Contains($notice.Key) -and -not $due) { continue }
        if (-not $waiting.Contains($notice.Key)) { $State.Notices[$notice.Key] = $Now }
        "$($notice.Key)`t$($notice.Text)"
    }
    foreach ($key in @($State.Notices.Keys)) {
        if ($active.Key -notcontains $key) { $State.Notices.Remove($key) | Out-Null }
    }
    $path = Get-PhxNoticePath
    if (@($lines).Count) { [PSPhoenix.Engine.AtomicFile]::WriteAllText($path, (@($lines) -join "`n") + "`n") }
    elseif ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
}

function Clear-PhxNoticeFile {
    # phx status shows everything: what notice.txt held counts as seen.
    $path = Get-PhxNoticePath
    if ([IO.File]::Exists($path)) { try { [IO.File]::Delete($path) } catch { $null = $_ } }
}

function Get-PhxNoticesBlock {
    # The lines phx notices on puts in the profile: print notice.txt in grey, without the keys, and
    # remove it - in a script block of their own, so no variable lands in the user's session.
    $path = (Get-PhxNoticePath).Replace("'", "''")
    @(
        $script:PhxNoticesBegin
        "& { `$f = '$path'; if (Test-Path -LiteralPath `$f) { Get-Content -LiteralPath `$f | ForEach-Object { Write-Host (`$_ -split ""``t"", 2)[-1] -ForegroundColor DarkGray }; Remove-Item -LiteralPath `$f -ErrorAction Ignore } }"
        $script:PhxNoticesEnd
    )
}

function Test-PhxNoticesOn {
    # Whether the profile holds the block. A profile it cannot read counts as without: phx status
    # must not stop on it.
    $path = Get-PhxProfilePath
    try { [IO.File]::Exists($path) -and ([IO.File]::ReadAllLines($path) -contains $script:PhxNoticesBegin) }
    catch { $false }
}

function Set-PhxNotices {
    # phx notices on|off: the block in the profile, added (or brought up to date) or removed. The
    # rest of the profile stays as it is, line endings included.
    param([Parameter(Mandatory)][bool]$On)
    $path = Get-PhxProfilePath
    $text = if ([IO.File]::Exists($path)) { [IO.File]::ReadAllText($path) } else { '' }
    $newline = if ($text -match "`r`n") { "`r`n" } elseif ($text -match "`n") { "`n" } else { [Environment]::NewLine }
    $lines = [Collections.Generic.List[string]]::new()
    $inside = $false
    foreach ($line in @($text -split '\r?\n')) {
        if ($line -eq $script:PhxNoticesBegin) { $inside = $true; continue }
        if ($inside) { if ($line -eq $script:PhxNoticesEnd) { $inside = $false }; continue }
        $lines.Add($line)
    }
    # The text ended in a newline: the split left an empty last line, which the join puts back.
    while ($lines.Count -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }
    if ($On) { foreach ($line in Get-PhxNoticesBlock) { $lines.Add($line) } }
    $result = if ($lines.Count) { ($lines -join $newline) + $newline } else { '' }
    if ($result -eq $text) { return }
    if (-not $result -and -not [IO.File]::Exists($path)) { return }
    [IO.Directory]::CreateDirectory((Split-Path -Parent $path)) | Out-Null
    [PSPhoenix.Engine.AtomicFile]::WriteAllText($path, $result)
}

function Invoke-PhxNotices {
    # phx notices [on|off].
    param([string]$Value)
    $path = Get-PhxProfilePath
    if (-not $Value) {
        $state = if (Test-PhxNoticesOn) { "on - a new PowerShell window shows what needs attention (the PSPhoenix block in $path)" } else { 'off - phx notices on shows what needs attention in a new PowerShell window' }
        Write-Host "notices $state"
        return
    }
    if ($Value -notin 'on', 'off') { throw "phx notices on|off - not '$Value'" }
    try { Set-PhxNotices -On ($Value -eq 'on') }
    catch [System.Management.Automation.MethodInvocationException] { throw $_.Exception.InnerException }
    if ($Value -eq 'on') { Write-Host "notices on: a new PowerShell window shows a line when a backup keeps failing - added to $path" -ForegroundColor Green }
    else { Write-Host "notices off: removed from $path" -ForegroundColor Green }
}
