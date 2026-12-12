#Requires -Version 7.6
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

Import-Module Pester -RequiredVersion 6.2.0 -Force -ErrorAction Stop
$pester = @(Get-Module Pester)
if ($pester.Count -ne 1 -or $pester[0].Version -ne [version]'6.2.0') {
  throw 'Repository validation requires exactly Pester 6.2.0 to be selected.'
}
Write-Host "PowerShell $($PSVersionTable.PSVersion); Pester $($pester[0].Version)"
$result = Invoke-Pester -Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'tests') -CI -PassThru
if ($null -eq $result -or $result.Result -ne 'Passed' -or $result.PassedCount -eq 0 -or
    $result.FailedCount -gt 0 -or $result.FailedBlocksCount -gt 0 -or $result.FailedContainersCount -gt 0 -or
    $result.InconclusiveCount -gt 0 -or $result.NotRunCount -gt 0) {
  throw 'Repository validation requires a passing Pester suite with no failures, inconclusive tests or unexecuted tests.'
}
