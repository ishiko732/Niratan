$ErrorActionPreference = 'Stop'
[xml]$xml = & "$PSScriptRoot\service.ps1" install -WhatIf
if ($LASTEXITCODE -ne 0) { throw 'Task preview failed' }
if ($xml.Task.Triggers.BootTrigger.Delay -ne 'PT30S') { throw 'Missing delayed boot trigger' }
if ($xml.Task.Principals.Principal.LogonType -ne 'S4U') { throw 'Task must not store a password' }
if ($xml.Task.Principals.Principal.RunLevel -ne 'LeastPrivilege') { throw 'Task must not run elevated' }
if ($xml.Task.Settings.ExecutionTimeLimit -ne 'PT0S') { throw 'Long-running service must not expire' }
if ($xml.Task.Settings.MultipleInstancesPolicy -ne 'IgnoreNew') { throw 'Duplicate starts must not load another model' }
if ($xml.Task.Actions.Exec.WorkingDirectory -ne $PSScriptRoot) { throw 'Wrong deployment directory' }
if ($xml.Task.Actions.Exec.Command -ne "$PSScriptRoot\python\python.exe") { throw 'Task must directly own the Python process' }
if ($xml.Task.Actions.Exec.Arguments -ne "-I -u `"$PSScriptRoot\service_entry.py`"") { throw 'Wrong service entrypoint' }
Write-Output 'Task configuration checks passed.'
