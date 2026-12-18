# Updates (docs/design.md -> Updates): whether a newer PSPhoenix is out, and how to get it. Nothing
# goes online unless the user asked: phx update checks once, when typed; phx update notify on lets
# a run - never an interactive command - check at most once a day, and the notice of a newer
# release reaches a new window (phx notices). The check is one HEAD request to the releases page:
# GitHub sees an IP address and a user agent, nothing else is sent. phx never replaces its own
# files: the package manager that put them there does.

$script:PhxProjectUrl = 'https://github.com/WizX20/PSPhoenix'
# Scoop refreshes its copy of a bucket only on a bare `scoop update` (or once the last one is a few
# hours old): right after a release, `scoop update psphoenix` alone still reads the old manifest.
$script:PhxScoopUpdate = 'scoop update; scoop update psphoenix'
# A run asks again a day after it last asked, at the soonest; a newer release is said once a week.
$script:PhxUpdateCheckEvery = [TimeSpan]::FromDays(1)
$script:PhxUpdateNoticeEvery = [TimeSpan]::FromDays(7)

function Get-PhxLatestRelease {
    # The newest release's version, read from where github.com/<repo>/releases/latest redirects
    # (.../releases/tag/v0.4.1): one HEAD request - no API, so no rate limit - with a short timeout.
    # $null when offline, blocked, or there is no release yet. The tests replace this function: it
    # is the one way PSPhoenix goes online.
    param([int]$TimeoutSeconds = 5)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    try {
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Head, "$script:PhxProjectUrl/releases/latest")
        $request.Headers.UserAgent.ParseAdd("PSPhoenix/$(Get-PhxVersion)")
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        try { return ConvertFrom-PhxReleaseUrl "$($response.Headers.Location)" } finally { $response.Dispose() }
    }
    catch { return $null }
    finally { $client.Dispose() }
}

function ConvertFrom-PhxReleaseUrl {
    # The version in a release's address (.../releases/tag/v0.4.1); nothing for any other address -
    # GitHub sends .../releases itself when there is no release yet.
    param([string]$Url)
    if ($Url -match '/releases/tag/v?(\d+\.\d+\.\d+)/?$') { [version]$Matches[1] }
}

function Get-PhxInstallMethod {
    # How this copy got here, from the module folder: Scoop (apps/psphoenix, or the modules
    # junction pointing there; a global install under SCOOP_GLOBAL), a checkout (src/PSPhoenix of a
    # git clone, junctioned by `task link` or imported by path), or anything else - a zip.
    param([string]$Root = (Split-Path -Parent $PSScriptRoot))
    $dir = $Root
    $item = Get-Item -LiteralPath $Root -Force -ErrorAction SilentlyContinue
    if ($item -and $item.LinkType -and $item.Target) { $dir = [string](@($item.Target)[0]) }
    $result = [pscustomobject]@{ Method = 'zip'; Path = $dir; Clone = $null; Global = $false }
    $slashed = $dir.Replace('\', '/')
    if ($slashed -match '(?i)/apps/psphoenix(/|$)') {
        $result.Method = 'scoop'
        $global = if ($env:SCOOP_GLOBAL) { $env:SCOOP_GLOBAL } else { Join-PhxPath ([Environment]::GetFolderPath('CommonApplicationData')) 'scoop' }
        $result.Global = $slashed.StartsWith($global.Replace('\', '/').TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)
        return $result
    }
    $parent = Split-Path -Parent $dir
    if ($parent -and (Split-Path -Leaf $parent) -eq 'src') {
        $clone = Split-Path -Parent $parent
        # .git is a folder in a clone and a file in a worktree of one: either will do.
        if ($clone -and (Test-Path -LiteralPath (Join-PhxPath $clone '.git'))) { $result.Method = 'checkout'; $result.Clone = $clone }
    }
    $result
}

function Get-PhxUpdateCommand {
    # What updates this copy, as a notice can say it in one line.
    param([Parameter(Mandatory)]$How)
    switch ($How.Method) {
        'scoop' { if ($How.Global) { "$script:PhxScoopUpdate --global (as administrator)" } else { $script:PhxScoopUpdate } }
        'checkout' { "git -C '$($How.Clone)' pull" }
        default { 'phx update' }
    }
}

function Test-PhxUpdateCheckDue {
    # Whether this run asks GitHub: only when the user opted in, and a day after the last time at
    # the soonest.
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config, [Parameter(Mandatory)][PSPhoenix.Engine.PhxState]$State, [datetime]$Now = [DateTime]::UtcNow)
    if ($Config.updates.notify -ne $true) { return $false }
    -not $State.UpdateCheckedAt -or ($Now - $State.UpdateCheckedAt) -ge $script:PhxUpdateCheckEvery
}

function Update-PhxLatestRelease {
    # Asks GitHub and records the answer - also when there is none (offline): the next check is a
    # day later all the same.
    param([Parameter(Mandatory)][PSPhoenix.Engine.PhxState]$State, [int]$TimeoutSeconds = 5, [datetime]$Now = [DateTime]::UtcNow)
    $latest = Get-PhxLatestRelease -TimeoutSeconds $TimeoutSeconds
    $State.UpdateCheckedAt = $Now
    if ($latest) { $State.LatestRelease = $latest.ToString() }
    $latest
}

function Get-PhxNewerRelease {
    # The latest release the state knows of, when it is newer than this PSPhoenix; else nothing.
    param([Parameter(Mandatory)][PSPhoenix.Engine.PhxState]$State)
    $latest = $null
    if ([version]::TryParse("$($State.LatestRelease)", [ref]$latest) -and $latest -gt (Get-PhxVersion)) { $latest }
}

function Invoke-PhxScoopUpdate {
    # In a child process: Scoop runs inside PowerShell, and its uninstall step would unload the very
    # module that is calling it. -EncodedCommand keeps the ';' in one piece.
    $exe = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script:PhxScoopUpdate))
    $process = Start-Process -FilePath $exe -ArgumentList "-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded" -NoNewWindow -Wait -PassThru
    $process.ExitCode
}

function Get-PhxScoopInstalledVersion {
    # The version in apps/psphoenix/current: after an update, what Scoop really installed.
    param([Parameter(Mandatory)]$How)
    $app = $How.Path -replace '(?i)([\\/]apps[\\/]psphoenix)([\\/].*)?$', '$1'
    $manifest = Join-PhxPath (Join-PhxPath $app 'current') 'PSPhoenix.psd1'
    if (-not [IO.File]::Exists($manifest)) { return $null }
    try { [version](Import-PowerShellDataFile -LiteralPath $manifest).ModuleVersion } catch { $null }
}

function Save-PhxLatestRelease {
    # What phx update learnt, kept for phx status and the notices - unless a run holds the state
    # now: it would write its own over it, and the next check finds the same.
    param([Parameter(Mandatory)][scriptblock]$Ask)
    $lock = try { Open-PhxRunLock } catch { $null }
    if (-not $lock) { return & $Ask (New-PhxState) }
    try {
        $state = Read-PhxState -Quiet
        $latest = & $Ask $state
        Save-PhxState $state
        $latest
    }
    finally { $lock.Dispose() }
}

function Invoke-PhxUpdate {
    # phx update: ask GitHub now - typed, so asked for - and say, or do, what updates this copy.
    Write-Host 'asking GitHub for the latest release...' -ForegroundColor DarkGray
    $latest = Save-PhxLatestRelease { param($State) Update-PhxLatestRelease -State $State -TimeoutSeconds 10 }
    if (-not $latest) { Write-Host "could not reach GitHub, or there is no release yet - $script:PhxProjectUrl/releases" -ForegroundColor Yellow; return }
    $have = Get-PhxVersion
    if ($latest -eq $have) { Write-Host "PSPhoenix $have is the latest release" -ForegroundColor Green; return }
    if ($latest -lt $have) { Write-Host "PSPhoenix $have is newer than the latest release ($latest)" -ForegroundColor Green; return }
    Write-Host "PSPhoenix $latest is out (you have $have) - what changed: $script:PhxProjectUrl/releases" -ForegroundColor Cyan
    $how = Get-PhxInstallMethod
    switch ($how.Method) {
        'scoop' {
            if (-not $script:OnWindows) { Write-Host "this is the Scoop install of Windows - update it from a Windows shell: $script:PhxScoopUpdate" -ForegroundColor DarkGray; return }
            if ($how.Global) { Write-Host "this is a global Scoop install - from an elevated shell: $script:PhxScoopUpdate --global" -ForegroundColor DarkGray; return }
            $answer = Read-PhxAnswer -Prompt "Run '$script:PhxScoopUpdate' now? (y/N)" -Default 'n'
            if ($answer -notmatch '^(y|yes)$') { Write-Host "later: $script:PhxScoopUpdate" -ForegroundColor DarkGray; return }
            $code = Invoke-PhxScoopUpdate
            # Scoop's exit code says little ("latest version" is a success too): what is installed now?
            $now = Get-PhxScoopInstalledVersion $how
            if ($now -and $now -ge $latest) {
                Write-Host "updated to $now - the background run and new PowerShell windows have it; this window keeps $have until you open a new one" -ForegroundColor Green
            }
            elseif ($code -ne 0) { throw "'$script:PhxScoopUpdate' failed (exit code $code)" }
            else { Write-Host "Scoop still has $now installed, not $latest - try again in a minute: $script:PhxScoopUpdate" -ForegroundColor Yellow }
        }
        'checkout' { Write-Host "this copy is a git checkout - update it yourself: git -C '$($how.Clone)' pull, then task build" -ForegroundColor DarkGray }
        default {
            Write-Host "download PSPhoenix-$latest.zip from $script:PhxProjectUrl/releases/latest" -ForegroundColor DarkGray
            Write-Host "and put its PSPhoenix folder in place of $($how.Path)" -ForegroundColor DarkGray
        }
    }
}

function Invoke-PhxUpdateCommand {
    # phx update [notify [on|off]].
    param([string]$Action, [string]$Value)
    if (-not $Action) { Invoke-PhxUpdate; return }
    if ($Action -ne 'notify') { throw "phx update [notify on|off] - not '$Action'" }
    $config = Read-PhxConfig
    if (-not $Value) {
        $state = switch ($config.updates.notify) {
            $true { 'on - a run asks GitHub for a newer PSPhoenix at most once a day' }
            $false { 'off - nothing goes online unless you type phx update' }
            default { 'not set - nothing goes online unless you type phx update; phx update notify on checks once a day' }
        }
        Write-Host "update notify $state"
        return
    }
    if ($Value -notin 'on', 'off') { throw "phx update notify on|off - not '$Value'" }
    if (-not [IO.File]::Exists((Get-PhxConfigPath))) { throw 'not set up yet - run: phx init' }
    $config.updates.notify = $Value -eq 'on'
    Save-PhxConfig $config
    if ($config.updates.notify) { Write-Host 'update notify on: a run asks GitHub for a newer PSPhoenix at most once a day, and a new window says when one is out (phx notices)' -ForegroundColor Green }
    else { Write-Host 'update notify off: nothing goes online unless you type phx update' -ForegroundColor Green }
}

function Show-PhxVersion {
    # phx version: the version, how it was installed, where it runs from, and what it knows of updates.
    $how = Get-PhxInstallMethod
    Write-Host "PSPhoenix $(Get-PhxVersion)"
    Write-Host "  installed  $($how.Method) - $($how.Path)" -ForegroundColor DarkGray
    # A config it cannot read is for phx status to explain: the version is said all the same.
    $update = try { Get-PhxUpdateLine } catch { 'unknown - phx status' }
    Write-Host "  update     $update" -ForegroundColor DarkGray
}

function Get-PhxUpdateLine {
    # One line on updates, for phx status and phx version: what is known, or how to know.
    param([System.Collections.IDictionary]$Config = (Read-PhxConfig), [PSPhoenix.Engine.PhxState]$State = (Read-PhxState -Quiet))
    $newer = Get-PhxNewerRelease -State $State
    if ($newer) { return "PSPhoenix $newer is out (you have $(Get-PhxVersion)) - phx update" }
    $checked = if ($State.UpdateCheckedAt) { "latest release, checked $(Format-PhxAge $State.UpdateCheckedAt)" } else { 'not checked yet' }
    switch ($Config.updates.notify) {
        $true { "$checked - a run checks once a day" }
        $false { "$checked - phx update checks now" }
        default { "$checked - phx update checks now, phx update notify on once a day" }
    }
}
