[CmdletBinding()]
param([switch]$BuildOnly)

$ErrorActionPreference = 'Stop'
$subscriptionRoot = Split-Path -Parent $PSScriptRoot
$siteRoot = Join-Path $subscriptionRoot 'ytshortsalarm.kardsen.com'
$stateRoot = Join-Path $subscriptionRoot 'ytshortsalarm-deploy-state'
$project = Join-Path $PSScriptRoot 'YTShortsAlarm.Web\YTShortsAlarm.Web.csproj'
# The Plesk action can launch 32-bit PowerShell even though the SDK is 64-bit.
$dotnet = Join-Path $env:ProgramW6432 'dotnet\dotnet.exe'
$offline = Join-Path $siteRoot 'app_offline.htm'
$manifest = Join-Path $stateRoot 'published-files.json'

function Test-ProtectedPath([string]$Path) {
    return $Path -match '^(App_Data|logs)(\\|$)|^(app_offline\.htm|web\.config|appsettings(?:\..+)?\.json)$'
}

function Invoke-FileUpdate([scriptblock]$Update) {
    for ($attempt = 1; $attempt -le 10; $attempt++) {
        try {
            & $Update
            return
        } catch {
            if ($attempt -eq 10 -or $_.Exception.GetBaseException() -isnot [IO.IOException]) { throw }
            Start-Sleep -Seconds 2
        }
    }
}

function Enter-Maintenance {
    $marker = [IO.File]::Open($offline, [IO.FileMode]::CreateNew)
    try {
        $message = [Text.Encoding]::UTF8.GetBytes('<html><body>Shorts Alarm is updating. Please try again shortly.</body></html>')
        $marker.Write($message, 0, $message.Length)
    } catch {
        $marker.Dispose()
        [IO.File]::Delete($offline)
        throw
    } finally {
        $marker.Dispose()
    }
}

function Confirm-Site {
    $uri = 'https://ytshortsalarm.kardsen.com/?deployment=' + [guid]::NewGuid().ToString('N')
    for ($attempt = 1; $attempt -le 8; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 6 -MaximumRedirection 0
            if ($response.StatusCode -eq 200 -and $response.Content -match 'YT Shorts Alarm') { return }
        } catch {
            if ($attempt -eq 8) { throw }
        }
        Start-Sleep -Seconds 2
    }
    throw 'The live homepage did not return the expected page.'
}

if (!(Test-Path -LiteralPath (Join-Path $siteRoot 'web.config') -PathType Leaf)) {
    throw 'The existing IIS site could not be found next to the deployment directory.'
}

# Keep all build output and recovery files out of IIS and out of the Git export.
[void][IO.Directory]::CreateDirectory($stateRoot)
$lock = [IO.File]::Open((Join-Path $stateRoot 'deploy.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
$runRoot = Join-Path $stateRoot ([guid]::NewGuid().ToString('N'))
$stage = Join-Path $runRoot 'publish'
$backup = Join-Path $runRoot 'backup'
$retainRecoveryFiles = $false

try {
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    $env:DOTNET_NOLOGO = '1'
    # The host SDK defaults to an earlier .NET 9 patch for self-contained builds.
    & $dotnet publish $project --configuration Release --runtime win-x64 --self-contained true `
        -p:RuntimeFrameworkVersion=9.0.23 --artifacts-path (Join-Path $runRoot 'artifacts') --output $stage
    if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed with exit code $LASTEXITCODE." }

    foreach ($requiredFile in 'YTShortsAlarm.Web.exe', 'YTShortsAlarm.Web.dll', 'wwwroot\.well-known\assetlinks.json') {
        if (!(Test-Path -LiteralPath (Join-Path $stage $requiredFile) -PathType Leaf)) {
            throw "The published build is missing $requiredFile."
        }
    }
    if ($BuildOnly) { return }
    if (Test-Path -LiteralPath $offline) { throw 'The site is already in maintenance mode.' }

    $releaseFiles = @{}
    $updates = [Collections.Generic.List[string]]::new()
    $removals = [Collections.Generic.List[string]]::new()
    foreach ($file in Get-ChildItem -LiteralPath $stage -Recurse -Force -File) {
        $relative = $file.FullName.Substring($stage.Length + 1)
        if (Test-ProtectedPath $relative) { continue }
        $releaseFiles[$relative] = $file.FullName
        $destination = Join-Path $siteRoot $relative
        if (!(Test-Path -LiteralPath $destination -PathType Leaf) -or
            (Get-FileHash -LiteralPath $destination).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
            $updates.Add($relative)
        }
    }

    # Only remove files managed by a previous run of this publisher.
    if (Test-Path -LiteralPath $manifest -PathType Leaf) {
        foreach ($relative in (Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json)) {
            if ([IO.Path]::IsPathRooted($relative) -or ($relative -split '[\\/]') -contains '..') {
                throw 'A path in the deployment manifest is outside the site.'
            }
            if (!(Test-ProtectedPath $relative) -and !$releaseFiles.ContainsKey($relative) -and
                (Test-Path -LiteralPath (Join-Path $siteRoot $relative) -PathType Leaf)) {
                $removals.Add($relative)
            }
        }
    }

    $nextManifest = Join-Path $runRoot 'published-files.json'
    ConvertTo-Json -InputObject @($releaseFiles.Keys | Sort-Object) | Set-Content -LiteralPath $nextManifest -Encoding UTF8
    $affected = @($updates.ToArray()) + @($removals.ToArray())
    if ($affected.Count -eq 0) {
        Confirm-Site
        Move-Item -LiteralPath $nextManifest -Destination $manifest -Force
        Write-Output 'The live site is already up to date.'
        return
    }

    foreach ($relative in $affected) {
        $current = Join-Path $siteRoot $relative
        if (Test-Path -LiteralPath $current -PathType Leaf) {
            $saved = Join-Path $backup $relative
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $saved))
            [IO.File]::Copy($current, $saved)
        }
    }

    Enter-Maintenance
    $inMaintenance = $true
    try {
        foreach ($relative in $updates) {
            $destination = Join-Path $siteRoot $relative
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
            Invoke-FileUpdate { [IO.File]::Copy($releaseFiles[$relative], $destination, $true) }
        }
        foreach ($relative in $removals) {
            $destination = Join-Path $siteRoot $relative
            Invoke-FileUpdate { [IO.File]::Delete($destination) }
        }
        [IO.File]::Delete($offline)
        $inMaintenance = $false
        Confirm-Site
        Move-Item -LiteralPath $nextManifest -Destination $manifest -Force
        Write-Output "Published $($updates.Count) updated and $($removals.Count) removed files. The homepage returned HTTP 200."
    } catch {
        $publishError = $_
        try {
            if (!$inMaintenance) { Enter-Maintenance }
            foreach ($relative in $affected) {
                $destination = Join-Path $siteRoot $relative
                $saved = Join-Path $backup $relative
                if (Test-Path -LiteralPath $saved -PathType Leaf) {
                    Invoke-FileUpdate { [IO.File]::Copy($saved, $destination, $true) }
                } else {
                    Invoke-FileUpdate { [IO.File]::Delete($destination) }
                }
            }
            [IO.File]::Delete($offline)
            Confirm-Site
        } catch {
            $retainRecoveryFiles = $true
            throw "Publish failed: $publishError. Recovery failed: $_. Recovery files are in $runRoot."
        }
        throw "Publish failed and the previous site was restored: $publishError"
    }
} finally {
    if (!$retainRecoveryFiles -and (Test-Path -LiteralPath $runRoot -PathType Container)) {
        Remove-Item -LiteralPath $runRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    $lock.Dispose()
}
