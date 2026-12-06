# MaesterTimerTrigger/run.ps1
# Timer-triggered Azure Function entry point.
# Parameter signature strictly matches function.json bindings (Timer) plus worker metadata (TriggerMetadata).

param($Timer, $TriggerMetadata)

& (Join-Path $PSScriptRoot 'Invoke-MaesterRun.ps1') -Timer $Timer -TriggerMetadata $TriggerMetadata
