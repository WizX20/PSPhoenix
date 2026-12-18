# phx status (docs/design.md -> Commands): what PSPhoenix knows about this machine and what needs
# attention. Reads the config, the last scan and `gh auth status`; writes nothing but a probe file
# in the target, removed at once, and it removes notice.txt: what that said is on screen now. Only
# a config it cannot read stops it: any other problem is a warning line, counted at the end.

function Format-PhxRecipient {
    # An age recipient, shortened for a status line: age1qyqszqgp...3290gq.
    param([Parameter(Mandatory)][string]$Recipient)
    if ($Recipient.Length -le 24) { return $Recipient }
    "$($Recipient.Substring(0, 12))...$($Recipient.Substring($Recipient.Length - 6))"
}

function Format-PhxAge {
    # "just now", "1 minute ago", "3 hours ago", "2 days ago".
    param([Parameter(Mandatory)][datetime]$Since)
    $age = [DateTime]::UtcNow - $Since.ToUniversalTime()
    if ($age.TotalMinutes -lt 1) { return 'just now' }
    $count, $unit = if ($age.TotalHours -lt 1) { [Math]::Floor($age.TotalMinutes), 'minute' }
    elseif ($age.TotalDays -lt 2) { [Math]::Floor($age.TotalHours), 'hour' }
    else { [Math]::Floor($age.TotalDays), 'day' }
    '{0} {1}{2} ago' -f $count, $unit, $(if ($count -eq 1) { '' } else { 's' })
}

function Test-PhxWritableFolder {
    # True when a file can be created in the folder: a read-only share, a write-protected disk or a
    # folder without permission fails here rather than at the first backup.
    param([Parameter(Mandatory)][string]$Path)
    $probe = Join-PhxPath $Path ".phx-write-test-$([guid]::NewGuid().ToString('N'))"
    try {
        [IO.File]::Create($probe, 1, [IO.FileOptions]::DeleteOnClose).Dispose()
        $true
    }
    catch { $false }
}

function Get-PhxNeededAccount {
    # The accounts the scanned repositories need, per host: { Host, Login, Count }. Only a
    # repository cloned over https takes a token from gh; over SSH the key decides.
    param([object[]]$Records = @(), [System.Collections.IDictionary]$Accounts = @{})
    $Records | Where-Object { (Get-PhxIdentityOwner $_.identity) -and "$(Get-PhxCloneUrl $_)" -match '^https://' } | ForEach-Object {
        $login = Get-PhxRepoAccount -Record $_ -Accounts $Accounts
        if ($login) { [pscustomobject]@{ Host = $_.identity.Split('/')[0]; Login = $login } }
    } | Group-Object Host, Login | ForEach-Object {
        [pscustomobject]@{ Host = $_.Group[0].Host; Login = $_.Group[0].Login; Count = $_.Count }
    }
}

function Show-PhxStatus {
    $configPath = Get-PhxConfigPath
    Write-Host "PSPhoenix $(Get-PhxVersion)"
    if (-not [IO.File]::Exists($configPath)) {
        Write-Host 'not set up yet - run: phx init' -ForegroundColor Yellow
        return
    }
    $config = Read-PhxConfig
    $warnings = [Collections.Generic.List[string]]::new()
    $line = { param($Label, $Text, [switch]$Warn)
        $text = '  {0,-10} {1}' -f $Label, $Text
        if ($Warn) { Write-Host $text -ForegroundColor Yellow; $warnings.Add($Label) } else { Write-Host $text }
    }

    & $line 'config' "$configPath (format $($config.version))"
    if (-not $config.target -or -not $config.target.path) { & $line 'target' 'not set - phx init' -Warn }
    elseif (-not [IO.Directory]::Exists($config.target.path)) { & $line 'target' "$($config.target.path) - folder not found (a disconnected drive? phx init changes it)" -Warn }
    elseif (-not (Test-PhxWritableFolder $config.target.path)) { & $line 'target' "$($config.target.path) - cannot write there (read-only, full, or no permission)" -Warn }
    else { & $line 'target' $config.target.path }
    if ($config.target -and $config.target.path) {
        $snapshot = Get-PhxSnapshotPath $config
        $problem = Get-PhxSnapshotProblem -Path $snapshot -Id $config.machine.id
        if ($problem) { & $line 'machine' $problem -Warn }
        else { & $line 'machine' "$(Get-PhxMachineName $config)   snapshot in $snapshot" }
    }
    & $line 'interval' $config.interval
    $schedule = try { Get-PhxScheduleLine -Config $config } catch { [pscustomobject]@{ Text = "cannot read the task: $($_.Exception.Message)"; Warn = $true } }
    & $line 'schedule' $schedule.Text -Warn:$schedule.Warn

    $roots = @($config.roots | Where-Object { $_ })
    $cache = Read-PhxRepoCache
    if (-not $roots) { & $line 'roots' 'none - phx roots add <path>, or phx init' -Warn }
    $unscanned = 0
    foreach ($root in $roots) {
        # A root the last scan did not cover (added since) is "not scanned", not "0 repositories".
        $found = Get-PhxRootRepoCount -Cache $cache -Root $root.path
        $missing = -not [IO.Directory]::Exists($root.path)
        if ($null -eq $found -and -not $missing) { $unscanned++ }
        $count = if ($missing) { 'folder not found' } elseif ($null -eq $found) { 'not scanned' } else { "$found repositories" }
        & $line 'root' "$($root.path)   depth $($root.depth)   $count" -Warn:$missing
    }
    if (-not $cache) { & $line 'scan' 'not scanned yet - phx scan' -Warn }
    elseif ($unscanned) { & $line 'scan' "$unscanned root(s) not scanned yet - phx scan" -Warn }
    else {
        $scanned = ConvertTo-PhxDateTime $cache.scannedAt
        if ($scanned) { & $line 'scan' "$(Format-PhxAge $scanned) - phx scan refreshes it" }
        else { & $line 'scan' 'time unknown - phx scan refreshes it' -Warn }
    }

    # Each provider says what it knows.
    $context = New-PhxContext -Provider 'status' -Config $config
    foreach ($provider in @(Get-PhxProvider)) {
        $lines = @(try { & $provider.Status $context } catch { "status failed: $($_.Exception.Message)" })
        for ($i = 0; $i -lt $lines.Count; $i++) { & $line $(if ($i) { '' } else { $provider.Name }) $lines[$i] }
    }

    # Restore stops when gh lacks an account a repository needs - better to know now.
    if ($cache) {
        $needed = @(Get-PhxNeededAccount -Records @(Get-PhxScannedRecord -Cache $cache -Config $config) -Accounts $config.accounts)
        if ($needed) {
            $logins = @(Get-PhxGhAccount)
            foreach ($need in $needed) {
                $known = @($logins | Where-Object { $_.Host -eq $need.Host -and $_.Login -eq $need.Login })[0]
                if ($known.Verified -eq $false) { & $line 'account' "$($need.Login) on $($need.Host) ($($need.Count) repositories) - logged in to gh, not checked (gh could not reach $($need.Host))" }
                elseif ($known) { & $line 'account' "$($need.Login) on $($need.Host) ($($need.Count) repositories) - logged in to gh" }
                else { & $line 'account' "$($need.Login) on $($need.Host) ($($need.Count) repositories) - not logged in to gh: gh auth login --hostname $($need.Host)" -Warn }
            }
        }
    }

    $state = Read-PhxState -Quiet
    $last = $state.LastRun
    $at = if ($last) { ConvertTo-PhxDateTime $last.at }
    if (-not $at) { & $line 'last run' 'none yet - phx run' }
    elseif (@($last.failed).Count) { & $line 'last run' "$(Format-PhxAge $at) - failed: $(@($last.failed) -join ', ') - log: $($last.log)" -Warn }
    else { & $line 'last run' "$(Format-PhxAge $at) - $(@($last.providers).Count) provider(s), all fine" }
    # What failed more than the last run: since when, and why the last time.
    foreach ($name in @($state.Failing.Keys | Sort-Object)) {
        $failure = $state.Failing[$name]
        if ($failure.Runs -lt $script:PhxNoticeAfterRuns) { continue }
        $what = if ($name -eq 'run') { 'the run' } else { $name }
        & $line 'failing' "$what - $($failure.Runs) runs in a row since $(Format-PhxNoticeDate -Utc $failure.Since): $($failure.Message)" -Warn
    }
    $profilePath = Get-PhxProfilePath
    if (Test-PhxNoticesOn) { & $line 'notices' "on - a new PowerShell window says when a backup keeps failing ($profilePath)" }
    else { & $line 'notices' 'off - phx notices on: a new PowerShell window says when a backup keeps failing' }
    # What it knows of a newer PSPhoenix - it does not ask GitHub itself.
    & $line 'update' (Get-PhxUpdateLine -Config $config -State $state) -Warn:([bool](Get-PhxNewerRelease -State $state))
    # Everything a notice would say is on this screen: it counts as seen.
    Clear-PhxNoticeFile
    # Secrets: encrypted to the age key in the config. Without one, a file with a secret is held
    # back - not in the snapshot - and the last run's list says which.
    $recipient = $config.secrets.recipient
    if ($recipient) {
        $copy = if (-not $config.target -or -not $config.target.path) { '' }
        elseif ([IO.File]::Exists((Get-PhxKeyCopyPath $config))) { " - a passphrase-protected copy of the key is $(Split-Path -Leaf (Get-PhxKeyCopyPath $config)) in the snapshot" }
        else { ' - no copy of the key in the snapshot: keep the key phx init showed you safe' }
        & $line 'secrets' "encrypted to $(Format-PhxRecipient $recipient)$copy"
    }
    $held = @(foreach ($name in @($state.Providers.Keys | Sort-Object)) { foreach ($entry in @($state.Providers[$name].Withheld)) { "$name/$entry" } })
    if ($held.Count) {
        $shown = ($held | Select-Object -First 3) -join '; '
        $rest = if ($held.Count -gt 3) { "; and $($held.Count - 3) more" } else { '' }
        $why = if ($recipient) { 'until the next run encrypts them' } else { 'a secret is only stored encrypted, and there is no age key yet - phx init' }
        & $line 'secrets' "$($held.Count) file(s) held back, not in the snapshot - ${why}: $shown$rest" -Warn
    }
    elseif (-not $recipient) { & $line 'secrets' 'no age key yet - phx init sets one up; until then a file with a secret is held back' }
    # Gitignored files nobody decided on are not backed up: worth a warning.
    $files = Get-PhxRepoFilesPending
    $waiting = @($files.repositories | Where-Object { $_ })
    $count = [int]($waiting | ForEach-Object { @($_.files).Count } | Measure-Object -Sum).Sum
    if (-not $files) { & $line 'review' 'gitignored files not looked at yet - phx review, or the next phx run lists them' }
    elseif ($count) { & $line 'review' "$count gitignored file(s) in $($waiting.Count) repositories wait for a decision, not backed up until then - phx review" -Warn }
    else { & $line 'review' 'every gitignored file is decided on' }
    & $line 'wip' 'local-only work - arrives with M4'
    if ($warnings.Count) { Write-Host "$($warnings.Count) thing(s) need attention" -ForegroundColor Yellow }
    else { Write-Host 'nothing needs attention' -ForegroundColor Green }
}
