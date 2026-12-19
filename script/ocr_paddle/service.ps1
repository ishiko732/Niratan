[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('install', 'start', 'stop', 'status')]
    [string]$Action
)

$ErrorActionPreference = 'Stop'
trap {
    Write-Host $_.InvocationInfo.PositionMessage
    Write-Host $_.Exception.Message
    exit 1
}
$taskName = 'NiratanPaddleOCR'
$python = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$User = $identity.Name
$destination = Join-Path $env:ProgramData 'NiratanPaddleOCR'

if ($Action -eq 'install' -and -not $WhatIfPreference) {
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run install once from an Administrator PowerShell. start/stop/status need no elevation.'
    }
    Write-Host "Installing as elevated $($identity.Name), service account $User"
    if ($PSScriptRoot -ne $destination) {
        # Copy code and Python into a protected directory; never run another user's writable code.
        $sid = $identity.User.Value
        $sshSid = (New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\codexssh")).Translate([Security.Principal.SecurityIdentifier]).Value
        if (Test-Path $destination) { throw "Destination already exists: $destination. Inspect the existing installation before replacing it." }
        New-Item -ItemType Directory $destination | Out-Null
        & icacls.exe $destination /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*${sid}:(OI)(CI)M" "*${sshSid}:(OI)(CI)RX" /Q
        if ($LASTEXITCODE -ne 0) { throw 'Cannot secure the service directory.' }
        foreach ($name in @('server.py', 'service_entry.py', 'test_server.py', 'pyproject.toml', 'uv.lock', 'service.ps1', 'service.cmd', 'test_service.ps1', 'README.md')) {
            Copy-Item (Join-Path $PSScriptRoot $name) $destination -Force
        }
        $homeLine = Get-Content (Join-Path $PSScriptRoot '.venv\pyvenv.cfg') | Select-String '^home = (.+)$'
        if (-not $homeLine) { throw 'Cannot find the uv Python runtime directory.' }
        $runtime = $homeLine.Matches[0].Groups[1].Value
        New-Item -ItemType Directory -Force "$destination\python", "$destination\tools" | Out-Null
        Copy-Item "$runtime\*" "$destination\python" -Recurse -Force
        Copy-Item "$PSScriptRoot\tools\uv.exe" "$destination\tools\uv.exe" -Force
        Copy-Item "$PSScriptRoot\hf" $destination -Recurse -Force
        Push-Location $destination
        try {
            $env:UV_PROJECT_ENVIRONMENT = "$destination\.venv"
            if (-not (Test-Path '.venv\Scripts\python.exe')) {
                & .\tools\uv.exe venv --python "$destination\python\python.exe"
                if ($LASTEXITCODE -ne 0) { throw 'Cannot create the protected Python environment.' }
            }
            & .\tools\uv.exe sync --frozen --offline --cache-dir "$PSScriptRoot\uv-cache" --link-mode copy
            if ($LASTEXITCODE -ne 0) { throw 'Cannot install the protected environment from the prepared cache.' }
            & .\.venv\Scripts\python.exe -m unittest -v
            if ($LASTEXITCODE -ne 0) { throw 'Protected environment tests failed.' }
        } finally { Pop-Location }
        & "$destination\service.ps1" install
        exit $LASTEXITCODE
    }
}

$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$folder = $scheduler.GetFolder('\')

if ($Action -eq 'install') {
    if (-not (Test-Path $python)) { throw "Missing uv environment: $python" }
    $sid = (New-Object Security.Principal.NTAccount($User)).Translate([Security.Principal.SecurityIdentifier]).Value
    $definition = $scheduler.NewTask(0)
    $definition.RegistrationInfo.Description = 'PaddleOCR-VL 1.6 CUDA on 100.77.59.20:19086'
    $definition.Principal.UserId = $User
    $definition.Principal.LogonType = 2 # S4U: no stored password, local model files only.
    $definition.Principal.RunLevel = 0
    $definition.Settings.ExecutionTimeLimit = 'PT0S'
    $definition.Settings.MultipleInstances = 2 # Ignore a start while already running.
    $definition.Settings.DisallowStartIfOnBatteries = $false
    $definition.Settings.StopIfGoingOnBatteries = $false
    $definition.Settings.RestartInterval = 'PT1M'
    $definition.Settings.RestartCount = 3
    $trigger = $definition.Triggers.Create(8) # Boot; allow Tailscale time to acquire its address.
    $trigger.Delay = 'PT30S'
    $command = $definition.Actions.Create(0)
    $command.Path = Join-Path $PSScriptRoot 'python\python.exe'
    $command.Arguments = '-I -u "{0}"' -f (Join-Path $PSScriptRoot 'service_entry.py')
    $command.WorkingDirectory = $PSScriptRoot
    if ($WhatIfPreference) { $definition.XmlText }
    if ($PSCmdlet.ShouldProcess($taskName, 'Register boot task and start OCR')) {
        & "$env:ProgramFiles\Tailscale\tailscale.exe" set --unattended=true
        if ($LASTEXITCODE -ne 0) { throw 'Cannot enable Tailscale unattended mode.' }
        $sshSid = (New-Object Security.Principal.NTAccount("$env:COMPUTERNAME\codexssh")).Translate([Security.Principal.SecurityIdentifier]).Value
        # SSH may inspect the task; only its running account and admins may control it.
        $acl = "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;$sid)(A;;GR;;;$sshSid)"
        Write-Host 'Registering boot task...'
        $task = $folder.RegisterTaskDefinition($taskName, $definition, 6, $User, $null, 2, $acl)
        Write-Host 'Starting registered task...'
        $task.Run($null) | Out-Null
    }
    exit 0
}

$task = $folder.GetTask($taskName)
switch ($Action) {
    'start' { if ($PSCmdlet.ShouldProcess($taskName, 'Start OCR')) { $task.Run($null) | Out-Null } }
    'stop' {
        if ($PSCmdlet.ShouldProcess($taskName, 'Stop OCR')) {
            $task.Stop(0)
            $deadline = (Get-Date).AddSeconds(15)
            while ($task.State -in @(2, 4)) {
                if ((Get-Date) -ge $deadline) { throw 'Task did not stop within 15 seconds.' }
                Start-Sleep -Milliseconds 200
            }
        }
    }
    'status' {
        [pscustomobject]@{ Task = $taskName; State = @('Unknown', 'Disabled', 'Queued', 'Ready', 'Running')[[int]$task.State]; LastResult = $task.LastTaskResult }
        try { Invoke-RestMethod 'http://100.77.59.20:19086/health' -TimeoutSec 5 | ConvertTo-Json -Compress }
        catch { Write-Output 'HTTP health unavailable (stopped, warming up, or inference busy).' }
    }
}
