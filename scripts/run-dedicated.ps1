param(
    [ValidateSet('Host', 'Join', 'Status', 'Stop', 'Cleanup')]
    [string]$Action = 'Host',

    [string]$GamePath = '',
    [string]$ModulePath = '',
    [string]$CliExe = '',
    [string]$Credentials = '',
    [ValidateSet('reuse', 'refresh')]
    [string]$LicenseMode = '',
    [string]$DenuvoToken = '',
    [switch]$CredentiallessHost,
    [string]$ServerAddress = '',
    [string]$ServerName = '',
    [int]$ServerPort = 0,
    [string]$ExpectedSession = '',
    [switch]$Discover,
    [int]$ServerInterfacePort = 0,
    [int]$ClientInterfacePort = 0,
    [int]$MaxPlayers = 0,
    [string]$Map = '',
    [string]$Mode = '',
    [string]$ServerPassword = '',
    [string]$RawMods = '',
    [string]$CollectionFile = '',
    [string]$CollectionModsDirectory = '',
    [string]$ModFolder = '',
    [string]$StartupCommands = '',
    [string[]]$GameArgs = @(),
    [int]$ReadyTimeoutSeconds = 120,
    [int]$LogStallTimeoutSeconds = 0,
    [switch]$ShowConsole,
    [switch]$CleanupOrphans,
    [switch]$ValidateOnly
)

$ErrorActionPreference = 'Stop'

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$LogDirectory = if (Test-Path -LiteralPath (Join-Path $Root 'CLI') -PathType Container) {
    Join-Path $Root 'CLI\dev_build\one_click_logs'
} else {
    Join-Path $Root 'logs'
}
$PidFile = Join-Path $LogDirectory 'dedicated_host.pid'
$LatestStdoutPath = Join-Path $LogDirectory 'latest.stdout.path'
$LatestStderrPath = Join-Path $LogDirectory 'latest.stderr.path'
$DedicatedShutdownTimeoutSeconds = 10
$DefaultCliExe = Join-Path $Root 'cli_bundle\bundle\bin\kyber_cli.exe'
if (!(Test-Path -LiteralPath $DefaultCliExe -PathType Leaf)) {
    $DefaultCliExe = Join-Path $Root 'CLI\dev_build\cli_bundle\bundle\bin\kyber_cli.exe'
}
if (!(Test-Path -LiteralPath $DefaultCliExe -PathType Leaf)) {
    $DefaultCliExe = Join-Path $Root 'CLI\build\cli\windows_x64\bundle\bin\kyber_cli.exe'
}

$DefaultModulePath = Join-Path $Root 'module_runtime'
if (!(Test-Path -LiteralPath $DefaultModulePath -PathType Container)) {
    $DefaultModulePath = Join-Path $Root 'CLI\dev_build\module_runtime'
}

function Get-Setting {
    param(
        [string]$Value,
        [string]$EnvName,
        [string]$Default
    )

    if (![string]::IsNullOrWhiteSpace($Value)) {
        return $Value.Trim()
    }

    $envValue = [Environment]::GetEnvironmentVariable($EnvName)
    if (![string]::IsNullOrWhiteSpace($envValue)) {
        return $envValue.Trim()
    }

    return $Default
}

function Get-IntSetting {
    param(
        [int]$Value,
        [string]$EnvName,
        [int]$Default
    )

    if ($Value -gt 0) {
        return $Value
    }

    $envValue = [Environment]::GetEnvironmentVariable($EnvName)
    if (![string]::IsNullOrWhiteSpace($envValue)) {
        $parsed = 0
        if (![int]::TryParse($envValue, [ref]$parsed) -or $parsed -le 0) {
            throw "$EnvName must be a positive integer, got '$envValue'."
        }

        return $parsed
    }

    return $Default
}

function Get-BoolSetting {
    param(
        [bool]$Explicit,
        [string]$EnvName
    )

    if ($Explicit) {
        return $true
    }

    $envValue = [Environment]::GetEnvironmentVariable($EnvName)
    if ([string]::IsNullOrWhiteSpace($envValue)) {
        return $false
    }

    switch ($envValue.Trim().ToLowerInvariant()) {
        '1' { return $true }
        'true' { return $true }
        'yes' { return $true }
        '0' { return $false }
        'false' { return $false }
        'no' { return $false }
        default { throw "$EnvName must be 1 or 0, got '$envValue'." }
    }
}

function Require-File {
    param([string]$Path, [string]$Label)

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "$Label does not exist: $Path"
    }
}

function Require-Directory {
    param([string]$Path, [string]$Label)

    if (!(Test-Path -LiteralPath $Path -PathType Container)) {
        throw "$Label does not exist: $Path"
    }
}

function Resolve-ExistingPath {
    param([string]$Path)

    return (Resolve-Path -LiteralPath $Path).Path
}

function Quote-PowerShellArgument {
    param([string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

function Test-IsAdministrator {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Copy-FileElevated {
    param(
        [string]$Source,
        [string]$Destination
    )

    $tempScript = Join-Path ([IO.Path]::GetTempPath()) "kyber-install-vivox-$PID.ps1"
    @'
param(
    [string]$Source,
    [string]$Destination
)

$ErrorActionPreference = 'Stop'
Copy-Item -LiteralPath $Source -Destination $Destination -Force
'@ | Set-Content -LiteralPath $tempScript -Encoding UTF8

    try {
        $argumentList = @(
            '-NoProfile',
            '-ExecutionPolicy',
            'Bypass',
            '-File',
            (Quote-PowerShellArgument $tempScript),
            '-Source',
            (Quote-PowerShellArgument $Source),
            '-Destination',
            (Quote-PowerShellArgument $Destination)
        ) -join ' '

        $process = Start-Process `
            -FilePath 'powershell.exe' `
            -ArgumentList $argumentList `
            -Verb RunAs `
            -Wait `
            -PassThru

        if ($process.ExitCode -ne 0) {
            throw "elevated copy exited with code $($process.ExitCode)"
        }
    } finally {
        Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-BfiiVivoxRuntime {
    param(
        [string]$GamePath,
        [string]$ModulePath
    )

    $source = Join-Path $ModulePath 'vivoxsdk.dll'
    $target = Join-Path (Split-Path -Parent $GamePath) 'vivoxsdk.dll'

    if (Test-Path -LiteralPath $target -PathType Leaf) {
        Write-Host "BFII Vivox runtime: present at $target"
        return
    }

    Write-Host "BFII Vivox runtime: missing at $target"
    Write-Host 'Installing BFII Vivox runtime dependency before host startup...'

    try {
        Copy-Item -LiteralPath $source -Destination $target -Force
        Write-Host "Installed BFII Vivox runtime: $target"
        return
    } catch {
        if (Test-IsAdministrator) {
            throw "Failed to install BFII Vivox runtime to $target. $($_.Exception.Message)"
        }
    }

    Write-Host 'BFII install directory requires administrator permission. Requesting UAC for one-time runtime install...' -ForegroundColor Yellow
    try {
        Copy-FileElevated -Source $source -Destination $target
    } catch {
        Exit-WithError "Failed to install BFII Vivox runtime to $target. Approve the UAC prompt, run Kyber Launcher as Administrator once, or install BFII outside Program Files. $($_.Exception.Message)"
    }

    if (!(Test-Path -LiteralPath $target -PathType Leaf)) {
        Exit-WithError "BFII Vivox runtime was not installed: $target"
    }

    Write-Host "Installed BFII Vivox runtime: $target"
}

function Require-Port {
    param([int]$Port, [string]$Label)

    if ($Port -le 0 -or $Port -gt 65535) {
        throw "$Label must be between 1 and 65535, got $Port."
    }
}

function Add-ValueArgument {
    param(
        [System.Collections.Generic.List[string]]$Arguments,
        [string]$Name,
        [string]$Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return
    }

    $Arguments.Add($Name)
    $Arguments.Add($Value)
}

function Add-FlagArgument {
    param(
        [System.Collections.Generic.List[string]]$Arguments,
        [string]$Name,
        [bool]$Enabled
    )

    if ($Enabled) {
        $Arguments.Add($Name)
    }
}

function Add-GameArgs {
    param(
        [System.Collections.Generic.List[string]]$Arguments,
        [string[]]$Values
    )

    foreach ($value in $Values) {
        if ([string]::IsNullOrWhiteSpace($value)) {
            continue
        }

        $Arguments.Add('--game-args')
        $Arguments.Add($value.Trim())
    }
}

function Quote-Argument {
    param([string]$Value)

    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }

    return $Value
}

function Join-CommandLine {
    param([string[]]$Arguments)

    return ($Arguments | ForEach-Object { Quote-Argument $_ }) -join ' '
}

function Get-LogByteCount {
    param([string[]]$Paths)

    $total = 0
    foreach ($path in $Paths) {
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
            continue
        }

        $item = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
        if ($item) {
            $total += $item.Length
        }
    }

    return $total
}

function Get-LastNonEmptyLogLine {
    param([string[]]$Paths)

    foreach ($path in $Paths) {
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) {
            continue
        }

        $lines = Get-Content -LiteralPath $path -Tail 20 -ErrorAction SilentlyContinue |
            Where-Object { ![string]::IsNullOrWhiteSpace($_) }
        if ($lines) {
            return ($lines | Select-Object -Last 1)
        }
    }

    return ''
}

function Get-StartupFailureSummary {
    param([string]$StderrPath)

    if (Test-Path -LiteralPath $StderrPath -PathType Leaf) {
        $lines = Get-Content -LiteralPath $StderrPath -Tail 100 -Encoding UTF8
        foreach ($line in $lines) {
            if ($line -match '\b(EA_LICENSE_(?:CERTIFICATE|NETWORK|HTTP_\d{3}))\b') { return $Matches[1] }
            if ($line -match 'tls handshake eof|connection reset by peer') { return 'EA_LICENSE_NETWORK' }
            if ($line -match 'UnknownIssuer|invalid peer certificate') { return 'EA_LICENSE_CERTIFICATE' }
        }
        $last = $lines | Where-Object { $_ -match '\[error\]' } | Select-Object -Last 1
        if ($last -and $last -notmatch 'https?://|token|password|machinehash|authorization|nonce|eyJ') {
            return $last.Substring(0, [Math]::Min($last.Length, 240))
        }
    }
    return 'Dedicated server process exited before readiness.'
}

function Get-MaximaServiceBinaryPath {
    $output = & sc.exe qc MaximaBackgroundService 2>$null
    if ($LASTEXITCODE -ne 0) {
        return ''
    }

    foreach ($line in $output) {
        if ($line -match '^\s*BINARY_PATH_NAME\s*:\s*(.+)$') {
            return $matches[1].Trim().Trim('"')
        }
    }

    return ''
}

function Show-MaximaServicePreflight {
    param([string]$CliBinDirectory)

    $expectedPath = [System.IO.Path]::GetFullPath((Join-Path $CliBinDirectory 'maxima-service.exe'))
    $installedPath = Get-MaximaServiceBinaryPath
    if ([string]::IsNullOrWhiteSpace($installedPath)) {
        Write-Host 'Maxima service is not installed; startup will install it and may show a Windows UAC prompt.'
        return
    }

    $installedPath = [System.IO.Path]::GetFullPath($installedPath)
    if ($installedPath -ieq $expectedPath) {
        Write-Host "Maxima service path matches current runtime: $expectedPath"
        return
    }

    Write-Host 'Maxima service path does not match the current runtime.' -ForegroundColor Yellow
    Write-Host "Installed service: $installedPath"
    Write-Host "Current runtime:    $expectedPath"
    Write-Host 'Startup will repair the service through Maxima. Accept the Windows UAC prompt, or run Kyber Launcher as Administrator once.'
}

function Exit-WithError {
    param([string]$Message)

    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Select-HostPort {
    param([int]$Preferred, [switch]$Udp, [int[]]$Exclude = @(), [int[]]$Pool = @())
    $type = if ($Udp) { 'Dgram' } else { 'Stream' }
    $protocol = if ($Udp) { 'Udp' } else { 'Tcp' }
    # Probe an exclusive bind: listener enumeration misses reserved Windows ports.
    $ports = if ($Pool.Count) { $Pool } else {
        # Keep alternate ports stable so the same tunnel slots can be reused.
        $Preferred
        for ($i = 1; $i -le 16; $i++) {
            $next = $Preferred + $i
            if ($next -le 65535 -and $next -notin @(25246,25247,25248,25249)) { $next }
        }
        0
    }
    foreach ($candidate in $ports) {
        if ($candidate -in $Exclude) { continue }
        $socket = [Net.Sockets.Socket]::new('InterNetwork', $type, $protocol)
        try {
            $socket.ExclusiveAddressUse = $true
            $socket.Bind([Net.IPEndPoint]::new([Net.IPAddress]::Any, $candidate))
            if (!$Udp) { $socket.Listen(1) }
            return $socket.LocalEndPoint.Port
        } catch [Net.Sockets.SocketException] {
            if ($_.Exception.NativeErrorCode -notin @(10013,10048)) { throw }
        } finally { $socket.Dispose() }
    }
    throw "No available $protocol host port"
}

function Write-HostPorts {
    param($Record)
    Write-Host "Server UDP port: $($Record.port)"
    if ($Record.interfacePort) { Write-Host "Interface port: $($Record.interfacePort)" }
    if ($Record.discoveryPort) { Write-Host "Discovery UDP port: $($Record.discoveryPort)" }
    if ($Record.modSync) {
        Write-Host 'Mod sync: enabled'
        if ($Record.modSyncPort) { Write-Host "Mod sync TCP port: $($Record.modSyncPort)" }
    }
}

function Get-DedicatedRecord {
    $marker = Read-SessionFile $PidFile
    if (!$marker) { return }
    if ($marker.schema -ne 'kyber_dedicated_pid_v2' -or !$marker.cli.StartTimeUtc) {
        throw 'Invalid dedicated session record.'
    }
    if (!$marker.game) {
        $gameIdentity = Read-SessionFile (Get-GameMarkerPath $marker)
        if ($gameIdentity) { $marker | Add-Member -NotePropertyName game -NotePropertyValue $gameIdentity -Force }
    }
    return $marker
}

function Read-SessionFile {
    param([string]$Path)
    try {
        $file = [IO.File]::Open($Path, 'Open', 'Read', [IO.FileShare]'Read, Delete')
    } catch [IO.FileNotFoundException] { return }
    try {
        $reader = [IO.StreamReader]::new($file, [Text.Encoding]::UTF8)
        try { return ($reader.ReadToEnd() | ConvertFrom-Json) }
        finally { $reader.Dispose() }
    } finally { $file.Dispose() }
}

function Get-SessionId {
    param($Record)
    return "$($Record.cli.Id)-$(([datetime]$Record.cli.StartTimeUtc).ToUniversalTime().Ticks)"
}

function Get-GameMarkerPath {
    param($Record)
    return "$PidFile.$(Get-SessionId $Record).game"
}

function Get-InstanceProcess {
    param([int]$Port, [string]$Role)
    $marker = Get-DedicatedRecord
    if (!$marker -or $marker.port -ne $Port) { return }
    $identity = $marker.$Role
    if ($Role -eq 'game' -and !$identity -and $marker.stdout) {
        return Get-LoggedGame $marker
    }
    if (!$identity) { return }
    if (!$identity.StartTimeUtc -or !$identity.ExecutablePath) {
        throw "Incomplete dedicated $Role identity."
    }
    $expectedName = if ($Role -eq 'game') { 'kyber_starwarsbattlefrontii' } else { 'kyber_cli' }
    if ($identity.ProcessName -ne $expectedName) { throw "Unexpected dedicated $Role identity." }
    $process = Get-Process -Id $identity.Id -ErrorAction SilentlyContinue
    # Pin the process handle before checking identity and keep it through Kill().
    if ($process) { $null = $process.Handle }
    if ($process -and (Test-DedicatedProcessIdentity $process $identity)) { return $process }
}

# The CLI can exit between writing the PID and the next readiness poll.
function Get-LoggedGame {
    param($Record, [System.Diagnostics.Process]$LaunchingCli)
    $log = Get-Item -LiteralPath $Record.stdout -ErrorAction SilentlyContinue
    if (!$log) { return }
    $content = Get-Content -LiteralPath $log.FullName -Raw
    if ($content -notmatch '(?:Dedicated BFII host process resolved through Maxima: PID |BFII launch pending LSX, PID: |BFII host-server process started with PID: )(\d+)') { return }
    $game = Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
    if (!$game) { return }
    $null = $game.Handle
    $log.Refresh()
    $started = $game.StartTime.ToUniversalTime()
    if ($game.ProcessName -eq 'kyber_starwarsbattlefrontii' -and
        (Get-ProcessPathSafe $game) -ieq $Record.gamePath -and
        $started -ge ([datetime]$Record.cli.StartTimeUtc).ToUniversalTime() -and
        (($LaunchingCli -and !$LaunchingCli.HasExited) -or $started -le $log.LastWriteTimeUtc)) { return $game }
}

function Get-DedicatedServerProcess {
    param([int]$Port)
    $game = Get-InstanceProcess $Port 'game'
    if (!$game -or !(Get-InstanceProcess $Port 'cli')) { return }
    $listener = Get-NetUDPEndpoint -LocalPort $Port -OwningProcess $game.Id -ErrorAction SilentlyContinue
    if ($listener) { return $game }
}

function Get-ProcessPathSafe {
    param([System.Diagnostics.Process]$Process)

    try {
        return $Process.MainModule.FileName
    } catch {
        return ''
    }
}

function Write-DedicatedPidMarker {
    param($Record)
    # Publish each identity once. Registering BFII must not replace the live CLI record.
    $path = $PidFile
    $identity = $Record
    if ($Record.game) {
        $path = Get-GameMarkerPath $Record
        $identity = $Record.game
    }
    $temp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $identity | ConvertTo-Json -Compress | Set-Content -LiteralPath $temp -Encoding UTF8
        [IO.File]::Move($temp, $path)
    } catch {
        throw "HOST_SESSION_WRITE: $($_.Exception.GetBaseException().Message)"
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Remove-DedicatedRecord {
    param($Record)
    # Only called while holding the host lock and after both processes are gone.
    try {
        [IO.File]::Delete($PidFile)
        [IO.File]::Delete((Get-GameMarkerPath $Record))
    } catch {
        throw "HOST_SESSION_WRITE: $($_.Exception.GetBaseException().Message)"
    }
}

function Format-ProcessSummary {
    param([System.Diagnostics.Process]$Process)

    $path = Get-ProcessPathSafe -Process $Process
    if ([string]::IsNullOrWhiteSpace($path)) {
        return "PID=$($Process.Id) name=$($Process.ProcessName)"
    }

    return "PID=$($Process.Id) name=$($Process.ProcessName) path=$path"
}

function Get-OwnedDedicatedProcesses {
    param([int]$Port)
    Get-InstanceProcess $Port 'game'
    Get-InstanceProcess $Port 'cli'
}

function New-DedicatedProcessIdentity {
    param([System.Diagnostics.Process]$Process)

    $startTimeUtc = $Process.StartTime.ToUniversalTime().ToString('o')

    return [pscustomobject]@{
        Id = $Process.Id
        ProcessName = $Process.ProcessName
        ExecutablePath = Get-ProcessPathSafe -Process $Process
        StartTimeUtc = $startTimeUtc
    }
}

function Test-DedicatedProcessIdentity {
    param(
        [System.Diagnostics.Process]$Process,
        [psobject]$Identity
    )

    if ($Process.ProcessName -ne [string]$Identity.ProcessName) {
        return $false
    }

    if ($null -ne $Identity.StartTimeUtc) {
        try {
            $actualStart = $Process.StartTime.ToUniversalTime()
            if ($actualStart -ne ([DateTime]$Identity.StartTimeUtc).ToUniversalTime()) {
                return $false
            }
        } catch {
            return $false
        }
    }

    $expectedPath = [string]$Identity.ExecutablePath
    $actualPath = Get-ProcessPathSafe -Process $Process
    if ([string]::IsNullOrWhiteSpace($expectedPath) -or [string]::IsNullOrWhiteSpace($actualPath)) { return $false }
    if (
        !([IO.Path]::GetFullPath($expectedPath)).Equals([IO.Path]::GetFullPath($actualPath), [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    return $true
}

function Get-RemainingDedicatedShutdownProcesses {
    param(
        [int]$Port,
        [object[]]$TrackedProcesses
    )

    $byId = @{}
    foreach ($identity in $TrackedProcesses) {
        $process = Get-Process -Id ([int]$identity.Id) -ErrorAction SilentlyContinue
        if ($process -and (Test-DedicatedProcessIdentity -Process $process -Identity $identity)) {
            $byId[$process.Id] = $process
        }
    }

    foreach ($process in @(Get-OwnedDedicatedProcesses -Port $Port)) {
        if ($process) {
            $byId[$process.Id] = $process
        }
    }

    return @($byId.Values | Sort-Object Id)
}

function Wait-ForDedicatedShutdown {
    param(
        [int]$Port,
        [object[]]$TrackedProcesses,
        [int]$TimeoutSeconds
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $remaining = @(
            Get-RemainingDedicatedShutdownProcesses `
                -Port $Port `
                -TrackedProcesses $TrackedProcesses
        )
        if ($remaining.Count -eq 0) {
            return @()
        }
        if ([DateTime]::UtcNow -ge $deadline) {
            return $remaining
        }

        Start-Sleep -Milliseconds 250
    } while ($true)
}

function Show-DedicatedStatus {
    param([int]$Port)

    $record = Get-DedicatedRecord
    if ($Discover -and $record) { $Port = $record.port }
    if ($record -and $record.port -eq $Port) {
        Write-Host "Dedicated session: $(Get-SessionId $record)"
        Write-HostPorts $record
    }
    $process = Get-DedicatedServerProcess -Port $Port
    if ($process) {
        Write-Host "Dedicated host process: running (PID: $($process.Id), name: $($process.ProcessName))"
    } elseif ($remaining = @(Get-OwnedDedicatedProcesses -Port $Port)) {
        Write-Host "Dedicated host process: partial (PID: $($remaining[0].Id), name: $($remaining[0].ProcessName))"
    } else {
        Write-Host 'Dedicated host process: not running'
    }


    if (Test-Path -LiteralPath $LatestStdoutPath -PathType Leaf) {
        Write-Host "stdout: $((Get-Content -LiteralPath $LatestStdoutPath -Raw).Trim())"
    }
    if (Test-Path -LiteralPath $LatestStderrPath -PathType Leaf) {
        Write-Host "stderr: $((Get-Content -LiteralPath $LatestStderrPath -Raw).Trim())"
    }
}

function Stop-DedicatedServer {
    param(
        [int]$Port,
        [int]$TimeoutSeconds = $DedicatedShutdownTimeoutSeconds
    )

    $record = Get-DedicatedRecord
    if ($ExpectedSession -and $record -and
        ($record.port -ne $Port -or (Get-SessionId $record) -ne $ExpectedSession)) {
        throw 'Dedicated session changed; refusing to stop another instance.'
    }
    $ownedProcesses = @(Get-OwnedDedicatedProcesses -Port $Port)
    if (!$ownedProcesses.Count) {
        if ($record -and $record.port -eq $Port) { Remove-DedicatedRecord $record }
        return $true
    }
    $shutdownProcesses = @{}
    foreach ($process in $ownedProcesses) {
        $shutdownProcesses[$process.Id] = $process
    }
    $trackedProcesses = @(
        foreach ($process in $shutdownProcesses.Values) {
            New-DedicatedProcessIdentity -Process $process
        }
    )

    foreach ($process in $ownedProcesses) {
        Write-Host ("Stopping owned dedicated process: " + (Format-ProcessSummary -Process $process))
        if (!$process.HasExited) { $process.Kill() }
    }

    $remaining = @(
        Wait-ForDedicatedShutdown `
            -Port $Port `
            -TrackedProcesses $trackedProcesses `
            -TimeoutSeconds $TimeoutSeconds
    )
    if ($remaining.Count -gt 0) {
        Write-Host "ERROR: Dedicated shutdown timed out after $TimeoutSeconds seconds; owned process(es) remain:" -ForegroundColor Red
        foreach ($process in $remaining) {
            Write-Host ("  " + (Format-ProcessSummary -Process $process)) -ForegroundColor Red
        }
        return $false
    }

    Remove-DedicatedRecord $record
    Write-Host 'Dedicated host process: stopped'
    return $true
}

function Get-HostJoinAddresses {
    try {
        return Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object {
                $_.IPAddress -notlike '127.*' -and
                $_.IPAddress -notlike '169.254.*' -and
                $_.PrefixOrigin -ne 'WellKnown'
            } |
            Select-Object -ExpandProperty IPAddress
    } catch {
        return @()
    }
}

function Ensure-LanRule {
    param([string]$Program, [string]$Protocol, [int]$Port)
    $name = "KyberCN LAN $Protocol $Port"
    try {
        $existing = Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue |
            Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue |
            Where-Object { $_.Program -eq $Program }
        if ($existing) { return }
        New-NetFirewallRule -DisplayName $name -Direction Inbound -Action Allow `
            -Program $Program -Protocol $Protocol -LocalPort $Port `
            -Profile Private,Domain -RemoteAddress LocalSubnet | Out-Null
    } catch {
        Write-Host "LAN_RULE_UNCONFIRMED: $Protocol $Port"
    }
}

function Assert-NoInitialGameProcess {
    param(
        [string]$RequestedRole,
        [int]$Port,
        [bool]$AllowCleanup
    )

    $existing = Get-Process -Name 'starwarsbattlefrontii','kyber_starwarsbattlefrontii' -ErrorAction SilentlyContinue
    if (!$existing) {
        return
    }

    if ($RequestedRole -eq 'player client' -and $ServerAddress -in @('localhost','127.0.0.1')) {
        $localHostProcess = Get-DedicatedServerProcess $Port
        if ($localHostProcess -and @($existing).Count -eq 1 -and $localHostProcess.Id -eq $existing.Id) {
            return
        }
    }
    Exit-WithError "Battlefront II is already running. Close the other player or use the room panel to join the local host."
}

function Configure-CliRuntime {
    param([string]$ExecutablePath)

    $script:CliBinDirectory = Split-Path -Parent $ExecutablePath
    $script:CliBundleDirectory = Split-Path -Parent $script:CliBinDirectory
    $script:CliLibDirectory = Join-Path $script:CliBundleDirectory 'lib'

    Require-Directory $script:CliLibDirectory 'CLI runtime library directory'
    Require-File (Join-Path $script:CliLibDirectory 'rust_lib.dll') 'rust_lib.dll'

    $runtimePaths = @($script:CliBinDirectory, $script:CliLibDirectory)
    $existingPaths = $env:Path -split ';' | Where-Object {
        $_ -and ($runtimePaths -notcontains $_)
    }
    $env:Path = (($runtimePaths + $existingPaths) -join ';')
}

function Invoke-KyberCli {
    param([string[]]$Arguments)

    Push-Location $script:CliBinDirectory
    try {
        & $script:CliExe @Arguments | Out-Host
        return $LASTEXITCODE
    } finally {
        Pop-Location
    }
}

function Build-ServerArguments {
    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('--skip-updates')
    $arguments.Add('start_server')
    $arguments.Add('--offline')
    Add-FlagArgument $arguments '--show-console' $ShowConsole.IsPresent
    Add-ValueArgument $arguments '--server-name' $script:ServerName
    Add-ValueArgument $arguments '--game-path' $script:GamePath
    Add-ValueArgument $arguments '--module-path' $script:ModulePath
    Add-ValueArgument $arguments '--server-port' ($script:ServerPort).ToString()
    Add-ValueArgument $arguments '--max-players' ($script:MaxPlayers).ToString()
    Add-ValueArgument $arguments '--map' $script:Map
    Add-ValueArgument $arguments '--mode' $script:Mode
    Add-ValueArgument $arguments '--interface-port' ($script:ServerInterfacePort).ToString()
    Add-ValueArgument $arguments '--license-mode' $script:LicenseMode
    Add-ValueArgument $arguments '--raw-mods' $script:RawMods
    Add-ValueArgument $arguments '--collection-file' $script:CollectionFile
    Add-ValueArgument $arguments '--collection-mods-directory' $script:CollectionModsDirectory
    Add-ValueArgument $arguments '--mod-folder' $script:ModFolder
    Add-ValueArgument $arguments '--startup-commands' $script:StartupCommands
    Add-FlagArgument $arguments '--credentialless-host' $script:CredentiallessHost
    Add-GameArgs $arguments $script:GameArgs
    return $arguments.ToArray()
}

function Build-ClientArguments {
    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('--skip-updates')
    $arguments.Add('start_game')
    Add-FlagArgument $arguments '--show-console' $ShowConsole.IsPresent
    Add-ValueArgument $arguments '--server-address' $script:ServerAddress
    Add-ValueArgument $arguments '--server-port' ($script:ServerPort).ToString()
    Add-ValueArgument $arguments '--game-path' $script:GamePath
    Add-ValueArgument $arguments '--module-path' $script:ModulePath
    Add-ValueArgument $arguments '--interface-port' ($script:ClientInterfacePort).ToString()
    Add-ValueArgument $arguments '--raw-mods' $script:RawMods
    Add-GameArgs $arguments $script:GameArgs
    return $arguments.ToArray()
}

function Wait-ForDedicatedReady {
    param(
        [System.Diagnostics.Process]$Process,
        $Record,
        [string]$StdoutPath,
        [string]$StderrPath,
        [int]$TimeoutSeconds,
        [int]$StallTimeoutSeconds
    )

    Write-Host "Waiting for dedicated server readiness. Log: $StdoutPath"
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $lastProgress = Get-Date
    $lastLogChange = Get-Date
    $game = $null
    $lastLogBytes = -1
    $logPaths = @($StdoutPath, $StderrPath)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        if (((Get-Date) - $lastProgress).TotalSeconds -ge 10) {
            Write-Host 'Still waiting for dedicated server ready marker...'
            $lastProgress = Get-Date
        }

        if (!$game) {
            $game = Get-LoggedGame $Record $Process
            if ($game) {
                $Record.game = New-DedicatedProcessIdentity $game
                Write-DedicatedPidMarker $Record
            }
        }
        if ($Process.HasExited) {
            throw (Get-StartupFailureSummary -StderrPath $StderrPath)
        }

        $currentLogBytes = Get-LogByteCount -Paths $logPaths
        if ($currentLogBytes -ne $lastLogBytes) {
            $lastLogBytes = $currentLogBytes
            $lastLogChange = Get-Date
        }

        if (((Get-Date) - $lastLogChange).TotalSeconds -ge $StallTimeoutSeconds) {
            $lastLine = Get-LastNonEmptyLogLine -Paths $logPaths
            if ($lastLine -match '\[maxima\] - Installing service') {
                throw "Maxima service installation stalled for $StallTimeoutSeconds seconds. Accept the Windows UAC prompt, run Kyber Launcher as Administrator once, or stop the stale MaximaBackgroundService before retrying. See $StdoutPath and $StderrPath."
            }

            throw "Dedicated server startup stalled for $StallTimeoutSeconds seconds with no new log output. See $StdoutPath and $StderrPath."
        }

        if (!(Test-Path -LiteralPath $StdoutPath)) {
            continue
        }

        $content = Get-Content -LiteralPath $StdoutPath -Raw -ErrorAction SilentlyContinue
        if ($env:KYBER_CANCEL_FILE -and (Test-Path -LiteralPath $env:KYBER_CANCEL_FILE)) {
            # If Maxima is spawning BFII, wait for the matching PID before releasing the CLI.
            if ($game -or $content -notmatch 'Initiating game launch with') { throw 'Dedicated startup cancelled.' }
        }
        if ($game -and $game.HasExited) { throw 'Game process exited before readiness.' }
        if ($game -and (Get-Process -Name ActivationUI -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -eq 'Error' })) {
            $activation = Get-CimInstance Win32_Process -Filter "Name='ActivationUI.exe' AND ParentProcessId=$($game.Id)"
            if ($activation) { throw 'EA activation failed. Check the EA error dialog and repair the game in the EA app.' }
        }
        if ($content -match 'Dedicated server ready:' -and (Get-DedicatedServerProcess $ServerPort)) {
            return
        }

        if ($content -match 'Invalid Cipher|Invalid license') {
            throw "BFII/EA license validation failed during startup. Sign in through the normal EA OAuth/Maxima session, verify the account owns Battlefront II, then retry. See $StdoutPath and $StderrPath."
        }

        if ($content -match 'Kyber unloaded|Destroying Kyber') {
            throw "BFII closed or rejected the injected host session before the server became ready. If an EA license dialog is visible, sign in through the normal EA OAuth/Maxima session and verify the account owns Battlefront II. See $StdoutPath and $StderrPath."
        }

        if ($content -match 'Dedicated server did not become ready|Failed to start Maxima runtime|Maxima service installation timed out|Maxima service startup timed out|Maxima service installation did not produce a valid service|module-path is missing|required runtime file|Game process exited before') {
            throw "Dedicated server failed during startup. See $StdoutPath and $StderrPath."
        }
    }

    throw "Dedicated server was not ready after $TimeoutSeconds seconds. See $StdoutPath and $StderrPath."
}

function Start-DedicatedServerProcess {
    param(
        [string[]]$Arguments,
        [string]$LogPrefix
    )

    $logDirectory = $LogDirectory
    New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss_fffffff'
    $stdoutPath = Join-Path $logDirectory "$LogPrefix`_$timestamp.stdout.log"
    $stderrPath = Join-Path $logDirectory "$LogPrefix`_$timestamp.stderr.log"

    $process = Start-Process `
        -FilePath $CliExe `
        -ArgumentList (Join-CommandLine $Arguments) `
        -WorkingDirectory $script:CliBinDirectory `
        -RedirectStandardOutput $stdoutPath `
        -RedirectStandardError $stderrPath `
        -PassThru `
        -WindowStyle Hidden

    return [pscustomobject]@{
        Process = $process
        Stdout = $stdoutPath
        Stderr = $stderrPath
    }
}

$GamePath = Get-Setting $GamePath 'KYBER_GAME_PATH' ''
$ModulePath = Get-Setting $ModulePath 'KYBER_MODULE_DIR' $DefaultModulePath
$CliExe = Get-Setting $CliExe 'KYBER_CLI_EXE' $DefaultCliExe
$Credentials = Get-Setting $Credentials 'KYBER_DEDICATED_CREDENTIALS' ''
$LicenseMode = Get-Setting $LicenseMode 'KYBER_DEDICATED_LICENSE_MODE' 'refresh'
$DenuvoToken = Get-Setting $DenuvoToken 'KYBER_DEDICATED_DENUVO_TOKEN' ''
$CredentiallessHost = Get-BoolSetting $CredentiallessHost.IsPresent 'KYBER_CREDENTIALLESS_HOST'
$ServerAddress = Get-Setting $ServerAddress 'KYBER_SERVER_ADDRESS' ''
$ServerName = Get-Setting $ServerName 'KYBER_SERVER_NAME' 'LAN Dedicated Test'
$Map = Get-Setting $Map 'KYBER_SERVER_MAP' 'S5_1/Levels/MP/Geonosis_01/Geonosis_01'
$Mode = Get-Setting $Mode 'KYBER_SERVER_MODE' 'HeroesVersusVillains'
if ($PSBoundParameters.ContainsKey('ServerPort')) { Require-Port $ServerPort 'ServerPort' }
$ServerPort = Get-IntSetting $ServerPort 'KYBER_SERVER_PORT' 25200
$ServerInterfacePort = Get-IntSetting $ServerInterfacePort 'KYBER_SERVER_INTERFACE_PORT' 19103
$ClientInterfacePort = Get-IntSetting $ClientInterfacePort 'KYBER_CLIENT_INTERFACE_PORT' 19104
$MaxPlayers = Get-IntSetting $MaxPlayers 'KYBER_SERVER_MAX_PLAYERS' 2
$LogStallTimeoutSeconds = Get-IntSetting $LogStallTimeoutSeconds 'KYBER_DEDICATED_LOG_STALL_TIMEOUT_SECONDS' 35

Require-Port $ServerPort 'ServerPort'
Require-Port $ServerInterfacePort 'ServerInterfacePort'
Require-Port $ClientInterfacePort 'ClientInterfacePort'
if ($Action -eq 'Host' -and $ServerPort -eq 25249) { throw 'UDP 25249 is reserved for LAN discovery.' }
if ($ValidateOnly -and $Action -notin @('Host','Join')) { throw 'ValidateOnly requires Host or Join.' }
New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null

if ($Action -eq 'Status') {
    if (!$PSBoundParameters.ContainsKey('ServerPort')) { $Discover = $true }
    Show-DedicatedStatus -Port $ServerPort
    exit 0
}

if ($Action -in @('Stop','Cleanup')) {
    $lock = [IO.File]::Open("$PidFile.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        if (!$PSBoundParameters.ContainsKey('ServerPort')) {
            $current = Get-DedicatedRecord
            if ($current) { $ServerPort = $current.port }
        }
        $stopSucceeded = Stop-DedicatedServer -Port $ServerPort
    } finally {
        $lock.Dispose()
    }
    if (!$stopSucceeded) {
        exit 1
    }
    exit 0
}

if ($Action -eq 'Host' -and $CredentiallessHost -and ![string]::IsNullOrWhiteSpace($Credentials)) {
    Exit-WithError 'Host cannot combine -CredentiallessHost with -Credentials.'
}

if ($Action -eq 'Host' -and ![string]::IsNullOrWhiteSpace($Credentials)) {
    Exit-WithError 'Direct EA/Maxima password login is not supported by this shipping build. Sign in through the normal EA OAuth/Maxima session, clear KYBER_DEDICATED_CREDENTIALS, then retry.'
}

if ($Action -eq 'Host' -and $LicenseMode -notin @('reuse', 'refresh')) {
    Exit-WithError "LicenseMode must be reuse or refresh, got '$LicenseMode'."
}

Require-File $CliExe 'kyber_cli.exe'
$CliExe = Resolve-ExistingPath $CliExe
Configure-CliRuntime $CliExe
Require-File $GamePath 'Battlefront II executable'
$GamePath = Resolve-ExistingPath $GamePath
Require-Directory $ModulePath 'Kyber module directory'
$ModulePath = Resolve-ExistingPath $ModulePath
Require-File (Join-Path $ModulePath 'Kyber.dll') 'Kyber.dll'
Require-File (Join-Path $ModulePath 'vivoxsdk.dll') 'vivoxsdk.dll'

if ($Action -eq 'Join' -and [string]::IsNullOrWhiteSpace($ServerAddress)) {
    Exit-WithError 'ServerAddress is required for Join. Run the dedicated server on another PC/VPS, then pass -ServerAddress <host-or-ip>.'
}

if ($Action -eq 'Join') {
    if (![string]::IsNullOrWhiteSpace($ModFolder) -or
        ![string]::IsNullOrWhiteSpace($CollectionFile) -or
        ![string]::IsNullOrWhiteSpace($CollectionModsDirectory)) {
        throw 'One-click Join only supports -RawMods for shared mod loading. start_game does not support -ModFolder or -CollectionModsDirectory.'
    }
}

if (![string]::IsNullOrWhiteSpace($RawMods)) {
    Require-File $RawMods 'Raw mods manifest'
    $RawMods = Resolve-ExistingPath $RawMods
}
if (![string]::IsNullOrWhiteSpace($CollectionFile)) {
    Require-File $CollectionFile 'Collection file'
    $CollectionFile = Resolve-ExistingPath $CollectionFile
}
if (![string]::IsNullOrWhiteSpace($CollectionModsDirectory)) {
    Require-Directory $CollectionModsDirectory 'Collection mods directory'
    $CollectionModsDirectory = Resolve-ExistingPath $CollectionModsDirectory
}
if (![string]::IsNullOrWhiteSpace($ModFolder)) {
    Require-Directory $ModFolder 'Mod folder'
    $ModFolder = Resolve-ExistingPath $ModFolder
}
if (![string]::IsNullOrWhiteSpace($StartupCommands)) {
    Require-File $StartupCommands 'Startup commands file'
    $StartupCommands = Resolve-ExistingPath $StartupCommands
}

if ($Action -eq 'Join') {
    if (!$ValidateOnly) {
        $ClientInterfacePort = Select-HostPort -Preferred $ClientInterfacePort
        if ($ServerAddress -in @('localhost','127.0.0.1')) {
            $localRoom = Get-DedicatedRecord
            if ($localRoom -and (Get-DedicatedServerProcess $localRoom.port)) {
                $ServerPort = $localRoom.port
            }
        }
    }
    $clientArguments = Build-ClientArguments
}

Write-Host "Kyber dedicated one-click action: $Action"
Write-Host "CLI: $CliExe"
Write-Host "Game: $GamePath"
Write-Host "Module: $ModulePath"
if ($Action -eq 'Join') {
    Write-Host "Server: $ServerAddress`:$ServerPort"
} else {
    Write-Host "Requested server port: $ServerPort"
    Write-Host "License mode: $LicenseMode"
    if (![string]::IsNullOrWhiteSpace($DenuvoToken)) {
        Write-Host 'Denuvo token override: configured'
    }
    Show-MaximaServicePreflight -CliBinDirectory $script:CliBinDirectory
}

if ($ValidateOnly) {
    Write-Host 'Validation succeeded.'
    if ($Action -eq 'Host') {
        $serverArguments = Build-ServerArguments
        Write-Host ('Server command: ' + $CliExe + ' ' + (Join-CommandLine $serverArguments))
    }
    if ($Action -eq 'Join') {
        Write-Host ('Client command: ' + $CliExe + ' ' + (Join-CommandLine $clientArguments))
    }
    exit 0
}

if (![string]::IsNullOrWhiteSpace($ServerPassword)) { $env:KYBER_SERVER_PASSWORD = $ServerPassword }

if ($Action -eq 'Host') {
    $lock = [IO.File]::Open("$PidFile.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $existingDedicated = Get-DedicatedServerProcess -Port $ServerPort
        if ($existingDedicated) {
            $existingRecord = Get-DedicatedRecord
            Write-Host "Dedicated session: $(Get-SessionId $existingRecord)"
            Write-HostPorts $existingRecord
            Write-Host "Dedicated server already running. PID: $($existingDedicated.Id)"
            Write-Host "Listening on UDP 0.0.0.0:$ServerPort"
            Write-Host 'Use Join in the room panel to play on this computer.'
            exit 0
        }
        Assert-NoInitialGameProcess 'dedicated server' -Port $ServerPort -AllowCleanup $CleanupOrphans.IsPresent
        Ensure-BfiiVivoxRuntime -GamePath $GamePath -ModulePath $ModulePath
    } finally {
        $lock.Dispose()
    }
} elseif ($Action -eq 'Join') {
    Assert-NoInitialGameProcess 'player client' -Port $ServerPort -AllowCleanup $CleanupOrphans.IsPresent
}

$env:KYBER_BYPASS_DOCKER_I_REALLY_KNOW_WHAT_I_AM_DOING = '1'
$env:KYBER_ONLINE_MODE = '0'
if ($ShowConsole.IsPresent) {
    [Environment]::SetEnvironmentVariable('KYBER_HIDE_CONSOLE', $null, 'Process')
} else {
    $env:KYBER_HIDE_CONSOLE = '1'
}

if ($Action -eq 'Host') {
    Write-Host 'Starting dedicated server in the background...'
    $env:KYBER_DEDICATED_READY_TIMEOUT_SECONDS = $ReadyTimeoutSeconds.ToString()
    $env:KYBER_DEDICATED_LICENSE_MODE = $LicenseMode
    if ($LicenseMode -eq 'refresh') {
        $env:MAXIMA_FORCE_LICENSE_REFRESH = '1'
    } else {
        [Environment]::SetEnvironmentVariable('MAXIMA_FORCE_LICENSE_REFRESH', $null, 'Process')
    }
    if (![string]::IsNullOrWhiteSpace($DenuvoToken)) {
        $env:KYBER_DEDICATED_DENUVO_TOKEN = $DenuvoToken
        $env:MAXIMA_DENUVO_TOKEN = $DenuvoToken
    } else {
        [Environment]::SetEnvironmentVariable('KYBER_DEDICATED_DENUVO_TOKEN', $null, 'Process')
        [Environment]::SetEnvironmentVariable('MAXIMA_DENUVO_TOKEN', $null, 'Process')
    }
    [Environment]::SetEnvironmentVariable('KYBER_DEDICATED_CREDENTIALS', $null, 'Process')
    [Environment]::SetEnvironmentVariable('KYBER_BFII_HOST_CREDENTIALS', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MAXIMA_CREDENTIALS', $null, 'Process')
    $server = $null
    $ExpectedSession = ''
    $lock = [IO.File]::Open("$PidFile.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $prior = Get-DedicatedRecord
        if ($prior.port -and @(Get-OwnedDedicatedProcesses -Port $prior.port).Count) {
            throw "A dedicated session already exists on port $($prior.port)."
        }
        if ($prior) { Remove-DedicatedRecord $prior }
        if ($env:KYBER_CANCEL_FILE -and (Test-Path -LiteralPath $env:KYBER_CANCEL_FILE)) { exit 2 }
        $ServerPort = Select-HostPort -Preferred $ServerPort -Udp
        $discoveryPort = Select-HostPort -Udp -Pool @(25249,25248,25247,25246) -Exclude $ServerPort
        $ServerInterfacePort = Select-HostPort -Preferred $ServerInterfacePort -Exclude $ClientInterfacePort
        $env:KYBER_LAN_DISCOVERY_PORT = "$discoveryPort"
        $syncPort = 0
        if ($env:KYBER_SERVER_MOD_SYNC_ENABLED -eq '1') {
            $syncPort = Select-HostPort -Preferred 26212 -Exclude $ServerInterfacePort
            $env:KYBER_MOD_SYNC_PORT = "$syncPort"
        }
        $serverArguments = Build-ServerArguments
        $server = Start-DedicatedServerProcess -Arguments $serverArguments -LogPrefix 'host_server'
        $record = [ordered]@{
            schema = 'kyber_dedicated_pid_v2'
            cli = [ordered]@{
                Id = $server.Process.Id
                ProcessName = [IO.Path]::GetFileNameWithoutExtension($CliExe)
                ExecutablePath = $CliExe
                StartTimeUtc = $server.Process.StartTime.ToUniversalTime().ToString('o')
            }
            game = $null
            gamePath = Join-Path (Split-Path -Parent $GamePath) 'kyber_starwarsbattlefrontii.exe'
            stdout = $server.Stdout
            port = $ServerPort
            interfacePort = $ServerInterfacePort
            discoveryPort = $discoveryPort
            modSyncPort = $syncPort
            modSync = ($env:KYBER_SERVER_MOD_SYNC_ENABLED -eq '1')
        }
        Write-DedicatedPidMarker $record
        $ExpectedSession = Get-SessionId $record
        Write-HostPorts $record
        Write-Host "Dedicated session created: $ExpectedSession"
        Set-Content -LiteralPath $LatestStdoutPath -Value $server.Stdout -Encoding UTF8
        Set-Content -LiteralPath $LatestStderrPath -Value $server.Stderr -Encoding UTF8
        Wait-ForDedicatedReady `
            -Process $server.Process `
            -Record $record `
            -StdoutPath $server.Stdout `
            -StderrPath $server.Stderr `
            -TimeoutSeconds $ReadyTimeoutSeconds `
            -StallTimeoutSeconds $LogStallTimeoutSeconds
        $joinAddresses = @(Get-HostJoinAddresses)
        $activeGame = Get-DedicatedServerProcess $ServerPort
        if (!$activeGame) { throw 'Game stopped before startup completed.' }
        Ensure-LanRule $activeGame.Path UDP $ServerPort
        Ensure-LanRule $activeGame.Path UDP $discoveryPort
        if ($syncPort) { Ensure-LanRule $CliExe TCP $syncPort }
    } catch {
        $reason = $_.Exception.Message
        [Console]::Error.WriteLine("HOST_ERROR: $reason")
        if ($server) {
            if (!$server.Process.HasExited) {
                $server.Process.Kill()
                if (!$server.Process.WaitForExit(5000)) { throw 'Dedicated CLI did not terminate.' }
            }
            if ($ExpectedSession -and !(Stop-DedicatedServer -Port $ServerPort)) {
                throw 'Dedicated startup cleanup failed.'
            }
        }
        exit 1
    } finally {
        $lock.Dispose()
    }

    Write-Host "Dedicated server ready. PID: $($activeGame.Id)"
    foreach ($address in $joinAddresses) {
        Write-Host "Join address: $address`:$ServerPort"
    }
    Write-Host "Server log: $($server.Stdout)"
    Write-Host 'Leave the server running while players join.'
    exit 0
}

if ($Action -eq 'Join') {
    Write-Host 'Starting direct-connect client in this console...'
    exit (Invoke-KyberCli $clientArguments)
}
