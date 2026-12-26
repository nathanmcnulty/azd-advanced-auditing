Describe 'Advanced auditing template' {
  BeforeAll {
    $repoRoot = Split-Path -Path $PSScriptRoot -Parent
    $bicepPath = Join-Path $repoRoot 'infra\main.bicep'
    $parametersPath = Join-Path $repoRoot 'infra\main.parameters.json'
    $azureYamlPath = Join-Path $repoRoot 'azure.yaml'
    $validationRunbookPath = Join-Path $repoRoot 'runbooks\Validate-AdvancedAuditingConfiguration.ps1'

    $bicep = Get-Content -Path $bicepPath -Raw
    $parameters = Get-Content -Path $parametersPath -Raw | ConvertFrom-Json
    $azureYaml = Get-Content -Path $azureYamlPath -Raw
    $validationRunbook = Get-Content -Path $validationRunbookPath -Raw
  }

  It 'uses a supported PowerShell runtime for ExchangeOnlineManagement 3.10.1' {
    $bicep | Should -Match "version: '7\.6'"
    $bicep | Should -Match 'ExchangeOnlineManagement/3\.10\.1'
  }

  It 'maps all values prepared by preprovision into Bicep parameters' {
    $parameters.parameters.environmentName.value | Should -Be '${AZURE_ENV_NAME}'
    $parameters.parameters.automationAccountName.value | Should -Be '${AUTOMATION_ACCOUNT_NAME}'
    $parameters.parameters.deploymentTimestamp.value | Should -Be '${DEPLOYMENT_TIMESTAMP}'
    $parameters.parameters.jobScheduleId.value | Should -Be '${AUTOMATION_JOB_SCHEDULE_ID}'
  }

  It 'removes the resource lock before azd teardown' {
    $azureYaml | Should -Match '(?m)^  predown:'
    $azureYaml | Should -Match ([regex]::Escape('run: .\hooks\predown.ps1'))
  }

  It 'validates all mailboxes and audit bypass associations by default' {
    $validationRunbook | Should -Match '\[int\]\$SampleSize = 0'
    $validationRunbook | Should -Match 'if \(\$SampleSize -eq 0\) \{ ''Unlimited'' \}'
    $validationRunbook | Should -Match 'Get-MailboxAuditBypassAssociation -ResultSize Unlimited'
  }

  It 'keeps remediation and validation action lists aligned' {
    $enablePath = Join-Path $repoRoot 'runbooks\Enable-AdvancedAuditing.ps1'
    $enableContent = Get-Content -Path $enablePath -Raw

    foreach ($role in @('Admin', 'Delegate', 'Owner')) {
      $enablePattern = '(?s)\$audit{0}Actions = @\((?<values>.*?)\)' -f $role
      $validationPattern = '(?s)\$expected{0} = @\((?<values>.*?)\)' -f $role
      $enableMatch = [regex]::Match($enableContent, $enablePattern)
      $validationMatch = [regex]::Match($validationRunbook, $validationPattern)

      $enableMatch.Success | Should -BeTrue
      $validationMatch.Success | Should -BeTrue

      $enableValues = [regex]::Matches($enableMatch.Groups['values'].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }
      $validationValues = [regex]::Matches($validationMatch.Groups['values'].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }
      Compare-Object -ReferenceObject $enableValues -DifferenceObject $validationValues | Should -BeNullOrEmpty
    }
  }
}

Describe 'Validation runbook output privacy' {
  BeforeAll {
    $repoRoot = Split-Path -Path $PSScriptRoot -Parent
    $managedIdentityRunbookPath = Join-Path $repoRoot 'runbooks\Validate-ExchangeManagedIdentity.ps1'
    $configurationRunbookPath = Join-Path $repoRoot 'runbooks\Validate-AdvancedAuditingConfiguration.ps1'
    $tokens = $null
    $parseErrors = $null
    $configurationAst = [Management.Automation.Language.Parser]::ParseFile(
      $configurationRunbookPath,
      [ref]$tokens,
      [ref]$parseErrors
    )
    if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }

    $helperAsts = @($configurationAst.FindAll({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in @('Test-ContainsAll', 'Get-AdvancedAuditingFailureSummary')
    }, $true))
    $containsAllAst = $helperAsts | Where-Object Name -eq 'Test-ContainsAll' | Select-Object -First 1
    $summaryAst = $helperAsts | Where-Object Name -eq 'Get-AdvancedAuditingFailureSummary' | Select-Object -First 1
    if (-not $containsAllAst -or -not $summaryAst) { throw 'Validation summary helpers were not found.' }
    $script:validationSummaryHelpers = [scriptblock]::Create(
      $containsAllAst.Extent.Text + [Environment]::NewLine + $summaryAst.Extent.Text
    )
  }

  It 'does not include mailbox identifiers in the managed identity success message' {
    $source = Get-Content -Path $managedIdentityRunbookPath -Raw

    $source | Should -Match "Managed identity connection succeeded; a user mailbox was returned\."
    $source | Should -Not -Match 'PrimarySmtpAddress'
  }

  It 'summarizes configuration failures using bounded counts instead of identifiers' {
    . $script:validationSummaryHelpers
    $mailboxes = @(
      [pscustomobject]@{
        PrimarySmtpAddress = 'private.first@example.invalid'
        AuditEnabled = $false
        AuditLogAgeLimit = [timespan]::FromDays(30)
        AuditAdmin = @()
        AuditDelegate = @()
        AuditOwner = @()
      }
      [pscustomobject]@{
        PrimarySmtpAddress = 'private.second@example.invalid'
        AuditEnabled = $false
        AuditLogAgeLimit = [timespan]::FromDays(90)
        AuditAdmin = @()
        AuditDelegate = @()
        AuditOwner = @()
      }
    )
    $bypassAssociations = @(
      [pscustomobject]@{ Identity = 'private.bypass@example.invalid'; AuditBypassEnabled = $true }
    )
    $summary = @(Get-AdvancedAuditingFailureSummary -Mailboxes $mailboxes -BypassAssociations $bypassAssociations `
      -ExpectedAdmin @('AdminAction') -ExpectedDelegate @('DelegateAction') -ExpectedOwner @('OwnerAction'))
    $summaryText = $summary -join '; '

    $summaryText | Should -Match 'Mailbox audit bypass enabled for 1 association\(s\)'
    $summaryText | Should -Match 'AuditEnabled=false for 2 user mailbox\(es\)'
    $summaryText | Should -Match 'AuditLogAgeLimit below 365 days for 2 user mailbox\(es\)'
    $summaryText | Should -Match 'Missing expected AuditAdmin entries for 2 user mailbox\(es\)'
    $summaryText | Should -Match 'Missing expected AuditDelegate entries for 2 user mailbox\(es\)'
    $summaryText | Should -Match 'Missing expected AuditOwner entries for 2 user mailbox\(es\)'
    $summaryText | Should -Not -Match 'private\.(first|second|bypass)@example\.invalid'
  }

  It 'returns no failure categories for compliant mailbox settings' {
    . $script:validationSummaryHelpers
    $mailboxes = @(
      [pscustomobject]@{
        AuditEnabled = $true
        AuditLogAgeLimit = [timespan]::FromDays(365)
        AuditAdmin = @('AdminAction')
        AuditDelegate = @('DelegateAction')
        AuditOwner = @('OwnerAction')
      }
    )
    $summary = @(Get-AdvancedAuditingFailureSummary -Mailboxes $mailboxes -BypassAssociations @() `
      -ExpectedAdmin @('AdminAction') -ExpectedDelegate @('DelegateAction') -ExpectedOwner @('OwnerAction'))

    $summary.Count | Should -Be 0
  }

  It 'formats validation errors without mailbox or bypass identity interpolation' {
    $source = Get-Content -Path $configurationRunbookPath -Raw

    $source | Should -Match 'Advanced auditing validation failed for \$\(\$mailboxes\.Count\) user mailbox'
    $source | Should -Not -Match '\$mailbox\.PrimarySmtpAddress'
    $source | Should -Not -Match '\$bypassAssociation\.(Identity|Name)'
  }
}

Describe 'Remediation runbook output privacy' {
  BeforeAll {
    $script:runbookPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'runbooks\Enable-AdvancedAuditing.ps1'
    $script:runbookHarness = @'
$ErrorActionPreference = 'Stop'
$ConfirmPreference = 'None'
$VerbosePreference = 'Continue'
$DebugPreference = 'Continue'
$InformationPreference = 'Continue'
$global:fixtureMailboxes = if ($env:AA_TEST_MODE -ne 'Empty') {
  @('one', 'two', 'three') | ForEach-Object {
    [pscustomobject]@{
      PrimarySmtpAddress = "private.$_@example.invalid"
      AuditEnabled = $false
      ExchangeGuid = '11111111-2222-4333-8444-555555555555'
      Guid = '66666666-7777-4888-8999-aaaaaaaaaaaa'
      RecipientTypeDetails = 'UserMailbox'
    }
  }
}
$global:setMailboxInvocations = 0
$global:setMailboxExecutions = 0
$global:inventoryCalls = 0
$global:lookupCalls = 0
$global:disconnectCalls = 0
$global:fixtureFailure = [InvalidOperationException]::new('fixture provider failure with private.two@example.invalid')
$terminalError = $null
$terminalException = $null

function Write-FixtureProviderStreams {
  $message = 'provider output for private.two@example.invalid'
  Write-Output $message
  Write-Error $message -ErrorAction Continue
  Write-Warning $message
  Write-Verbose $message
  Write-Debug $message
  Write-Information $message
  Write-Host $message
  Write-Progress -Activity $message
}

function Get-Module {
  [CmdletBinding()]
  param([string]$Name, [switch]$ListAvailable)
  if ($Name -eq 'ExchangeOnlineManagement' -and $ListAvailable.IsPresent) {
    return [pscustomobject]@{ Version = [version]'3.10.1'; Path = 'offline-fixture-module' }
  }
  throw "Unexpected module lookup: $Name"
}
function Import-Module {
  [CmdletBinding()]
  param([string]$Name, [switch]$Force)
}
function Connect-ExchangeOnline {
  [CmdletBinding()]
  param([switch]$ManagedIdentity, [string]$Organization, [switch]$ShowBanner)
  if (-not $ManagedIdentity.IsPresent -or $Organization -ne 'fixture.example.invalid') {
    throw 'Unexpected Exchange connection arguments.'
  }
  if ($env:AA_TEST_MODE -eq 'ConnectFailure') {
    Write-FixtureProviderStreams
    throw $global:fixtureFailure
  }
}
function Get-Mailbox {
  [CmdletBinding()]
  param([string]$Identity, [string]$ResultSize, [string]$Filter)
  if ($PSBoundParameters.ContainsKey('Identity')) {
    $global:lookupCalls++
    if ($env:AA_TEST_MODE -eq 'LookupFailure') { throw $global:fixtureFailure }
    return $global:fixtureMailboxes[0]
  }
  $global:inventoryCalls++
  if ($env:AA_TEST_MODE -eq 'InventoryFailure') { throw $global:fixtureFailure }
  if ($ResultSize -eq '2') { return $global:fixtureMailboxes[0] }
  return $global:fixtureMailboxes
}
function Set-Mailbox {
  [CmdletBinding(SupportsShouldProcess = $true)]
  param(
    [string]$Identity,
    [bool]$AuditEnabled,
    [int]$AuditLogAgeLimit,
    [hashtable]$AuditAdmin,
    [hashtable]$AuditDelegate,
    [hashtable]$AuditOwner
  )
  $global:setMailboxInvocations++
  if ($PSCmdlet.ShouldProcess($Identity, 'Update mailbox auditing settings')) {
    $global:setMailboxExecutions++
    if ($env:AA_TEST_MODE -in 'ProxyDefault', 'ProxySingle') {
      Write-FixtureProviderStreams
      $inner = [InvalidOperationException]::new('CmdletNeedsProxyException for private.two@example.invalid')
      throw [InvalidOperationException]::new('Exchange rejected private.two@example.invalid', $inner)
    }
    if ($env:AA_TEST_MODE -eq 'UpdateAndDisconnectFailure') { throw $global:fixtureFailure }
    if ($env:AA_TEST_MODE -eq 'FirstFailure') { throw $global:fixtureFailure }
    if ($env:AA_TEST_MODE -eq 'AppliedThenFailed' -and $global:setMailboxInvocations -eq 2) {
      $mailbox = $global:fixtureMailboxes | Where-Object PrimarySmtpAddress -eq $Identity
      $mailbox.AuditEnabled = $AuditEnabled
      throw $global:fixtureFailure
    }
    [pscustomobject]@{ ResultIdentity = $Identity; SyntheticResult = 'offline Exchange stub' }
  }
}
function Disconnect-ExchangeOnline {
  [CmdletBinding()]
  param([switch]$Confirm)
  $global:disconnectCalls++
  if ($env:AA_TEST_MODE -in 'DisconnectFailure', 'UpdateAndDisconnectFailure') {
    Write-FixtureProviderStreams
    throw $global:fixtureFailure
  }
}

switch ($env:AA_TEST_MODE) {
  'ProviderStreamProbe' {
    Write-FixtureProviderStreams
  }
  'NativeWhatIfProbe' {
    Set-Mailbox -Identity $global:fixtureMailboxes[0].PrimarySmtpAddress -WhatIf
  }
  'WhatIf' {
    & $env:AA_TEST_RUNBOOK -Organization 'fixture.example.invalid' -WhatIf
  }
  default {
    try {
      $runbookArguments = @{ Organization = 'fixture.example.invalid' }
      if ($env:AA_TEST_MODE -in 'BoundRetention','ForeignRetention') {
        $runbookArguments.OperationalAlertsEnabled = $true
        $runbookArguments.ExpectedAutomationAccountId = '/subscriptions/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/resourceGroups/fixture-rg/providers/Microsoft.Automation/automationAccounts/fixture-account'
        function Get-AutomationVariable {
          param($Name, $ErrorAction)
          if ($Name -ne 'AuditRetentionSetupState') { throw 'Unexpected variable' }
          Write-Warning 'fixture-account'
          $storedId = $runbookArguments.ExpectedAutomationAccountId.ToLowerInvariant()
          if ($env:AA_TEST_MODE -eq 'ForeignRetention') { $storedId = $storedId.Replace('fixture-account','foreign-account') }
          @{kind='advancedAuditing.retentionSetup';schemaVersion='1.0';accountId=$storedId;observedAt=[DateTimeOffset]::UtcNow.ToString('o');setupState='setupVerified'} | ConvertTo-Json -Compress
        }
      }
      if ($env:AA_TEST_MODE -eq 'ProxySingle') {
        $runbookArguments.SingleMailbox = $true
        $runbookArguments.MailboxExchangeGuid = $global:fixtureMailboxes[0].ExchangeGuid
      }
      & $env:AA_TEST_RUNBOOK @runbookArguments
    }
    catch {
      $terminalError = $_.Exception.Message
      $terminalException = $_.Exception.ToString()
    }
  }
}

$summary = [pscustomobject]@{
  Mode = $env:AA_TEST_MODE
  SetMailboxInvocations = $global:setMailboxInvocations
  SetMailboxExecutions = $global:setMailboxExecutions
  SimulatedChanges = @($global:fixtureMailboxes | Where-Object AuditEnabled).Count
  InventoryCalls = $global:inventoryCalls
  LookupCalls = $global:lookupCalls
  DisconnectCalls = $global:disconnectCalls
  TerminalError = $terminalError
  TerminalException = $terminalException
}
Write-Output ('FIXTURE_SUMMARY=' + ($summary | ConvertTo-Json -Compress))
'@

    function Invoke-RunbookHarness {
      param(
        [Parameter(Mandatory)]
        [ValidateSet('BoundRetention','ForeignRetention','NativeWhatIfProbe', 'WhatIf', 'Empty', 'AllReturned', 'FirstFailure', 'AppliedThenFailed', 'LookupFailure',
          'ProviderStreamProbe', 'ProxyDefault', 'ProxySingle', 'ConnectFailure', 'InventoryFailure', 'DisconnectFailure', 'UpdateAndDisconnectFailure')]
        [string]$Mode,
        [switch]$CaptureStreams
      )

      $previousRunbookPath = $env:AA_TEST_RUNBOOK
      $previousMode = $env:AA_TEST_MODE
      try {
        $env:AA_TEST_RUNBOOK = $script:runbookPath
        $env:AA_TEST_MODE = $Mode
        if ($CaptureStreams) {
          $powershell = [powershell]::Create()
          try {
            $null = $powershell.AddScript($script:runbookHarness)
            $output = @($powershell.Invoke())
            return [ordered]@{
              Output = $output -join "`n"
              Error = @($powershell.Streams.Error | ForEach-Object { $_.ToString() }) -join "`n"
              Warning = @($powershell.Streams.Warning | ForEach-Object Message) -join "`n"
              Verbose = @($powershell.Streams.Verbose | ForEach-Object Message) -join "`n"
              Debug = @($powershell.Streams.Debug | ForEach-Object Message) -join "`n"
              Information = @($powershell.Streams.Information | ForEach-Object MessageData) -join "`n"
              Progress = @($powershell.Streams.Progress | ForEach-Object Activity) -join "`n"
            }
          }
          finally {
            $powershell.Dispose()
          }
        }
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script:runbookHarness))
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new((Get-Command pwsh -ErrorAction Stop).Source)
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        foreach ($argument in @('-NoLogo', '-NoProfile', '-EncodedCommand', $encodedCommand)) {
          $startInfo.ArgumentList.Add($argument)
        }

        $process = [System.Diagnostics.Process]::Start($startInfo)
        try {
          $stdoutTask = $process.StandardOutput.ReadToEndAsync()
          $stderrTask = $process.StandardError.ReadToEndAsync()
          $process.WaitForExit()
          [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $stdoutTask.GetAwaiter().GetResult()
            StdErr = $stderrTask.GetAwaiter().GetResult()
          }
        }
        finally {
          $process.Dispose()
        }
      }
      finally {
        if ($null -eq $previousRunbookPath) { Remove-Item Env:AA_TEST_RUNBOOK -ErrorAction SilentlyContinue }
        else { $env:AA_TEST_RUNBOOK = $previousRunbookPath }
        if ($null -eq $previousMode) { Remove-Item Env:AA_TEST_MODE -ErrorAction SilentlyContinue }
        else { $env:AA_TEST_MODE = $previousMode }
      }
    }
  }

  It 'captures native ShouldProcess WhatIf target output from the child process' {
    $result = Invoke-RunbookHarness -Mode NativeWhatIfProbe
    $combinedOutput = $result.StdOut + [Environment]::NewLine + $result.StdErr
    $summaryLine = @($result.StdOut -split '\r?\n' | Where-Object { $_ -like 'FIXTURE_SUMMARY=*' } | Select-Object -Last 1)

    $result.ExitCode | Should -Be 0 -Because $combinedOutput
    $combinedOutput | Should -Match 'What if:.*private\.one@example\.invalid'
    $summaryLine.Count | Should -Be 1 -Because $combinedOutput
    $summary = ($summaryLine[0] -replace '^FIXTURE_SUMMARY=', '') | ConvertFrom-Json
    $summary.SetMailboxInvocations | Should -Be 1
    $summary.SetMailboxExecutions | Should -Be 0
  }

  It 'uses a count-only client WhatIf preview without leaking native ShouldProcess output' {
    $result = Invoke-RunbookHarness -Mode WhatIf
    $combinedOutput = $result.StdOut + [Environment]::NewLine + $result.StdErr
    $summaryLine = @($result.StdOut -split '\r?\n' | Where-Object { $_ -like 'FIXTURE_SUMMARY=*' } | Select-Object -Last 1)

    $result.ExitCode | Should -Be 0 -Because $combinedOutput
    $result.StdOut | Should -Match 'WhatIf preview identified 3 user mailboxes\.'
    $result.StdOut | Should -Match 'No Set-Mailbox calls were made; server-side update validation was not performed\.'
    $summaryLine.Count | Should -Be 1 -Because $combinedOutput
    $summary = ($summaryLine[0] -replace '^FIXTURE_SUMMARY=', '') | ConvertFrom-Json
    $summary.SetMailboxInvocations | Should -Be 0
    $summary.SetMailboxExecutions | Should -Be 0
    $summary.InventoryCalls | Should -Be 1
    $summary.LookupCalls | Should -Be 0
    $summary.DisconnectCalls | Should -Be 1
    $combinedOutput | Should -Not -Match 'What if:|private\..+@example\.invalid|ResultIdentity|SyntheticResult|Set-Mailbox invocation summary'
  }

  It 'reports bounded invocation outcomes for <Mode>' -ForEach @(
    @{ Mode = 'Empty'; Matched = 0; Attempted = 0; Returned = 0; Unresolved = 0; Unattempted = 0; Changed = 0; Lookups = 0; Throws = $false }
    @{ Mode = 'AllReturned'; Matched = 3; Attempted = 3; Returned = 3; Unresolved = 0; Unattempted = 0; Changed = 0; Lookups = 1; Throws = $false }
    @{ Mode = 'FirstFailure'; Matched = 3; Attempted = 1; Returned = 0; Unresolved = 1; Unattempted = 2; Changed = 0; Lookups = 1; Throws = $true }
    @{ Mode = 'AppliedThenFailed'; Matched = 3; Attempted = 2; Returned = 1; Unresolved = 1; Unattempted = 1; Changed = 1; Lookups = 1; Throws = $true }
    @{ Mode = 'LookupFailure'; Matched = 3; Attempted = 0; Returned = 0; Unresolved = 0; Unattempted = 3; Changed = 0; Lookups = 1; Throws = $true }
  ) {
    $result = Invoke-RunbookHarness -Mode $Mode
    $combinedOutput = $result.StdOut + [Environment]::NewLine + $result.StdErr
    $summaryLine = @($result.StdOut -split '\r?\n' | Where-Object { $_ -like 'FIXTURE_SUMMARY=*' } | Select-Object -Last 1)

    $result.ExitCode | Should -Be 0 -Because $combinedOutput
    $summaryLine.Count | Should -Be 1 -Because $combinedOutput
    $summary = ($summaryLine[0] -replace '^FIXTURE_SUMMARY=', '') | ConvertFrom-Json
    $summary.SetMailboxInvocations | Should -Be $Attempted
    $summary.SetMailboxExecutions | Should -Be $Attempted
    $summary.SimulatedChanges | Should -Be $Changed
    $summary.InventoryCalls | Should -Be 1
    $summary.LookupCalls | Should -Be $Lookups
    $summary.DisconnectCalls | Should -Be 1
    (-not [string]::IsNullOrEmpty($summary.TerminalError)) | Should -Be $Throws
    $combinedOutput | Should -Not -Match 'private\..+@example\.invalid|fixture provider failure|ResultIdentity|SyntheticResult'

    $outcomes = @($result.StdOut -split '\r?\n' | Where-Object { $_ -like 'Set-Mailbox invocation summary*' })
    $outcomes.Count | Should -Be 1 -Because $combinedOutput
    $outcomes[0] | Should -BeExactly "Set-Mailbox invocation summary (matched=$Matched, attempted=$Attempted, returned=$Returned, unresolved=$Unresolved, unattempted=$Unattempted). Mailbox configuration was not verified."
    $combinedOutput | Should -Not -Match 'Completed auditing configuration'
  }

  It 'binds retention to the deployed account across the full runbook for <Mode>' -ForEach @(
    @{Mode='BoundRetention';Expected='bootstrapVerified'}
    @{Mode='ForeignRetention';Expected='unknown'}
  ) {
    $streams = Invoke-RunbookHarness -Mode $Mode -CaptureStreams
    foreach ($value in $streams.Values) {
      $value | Should -Not -Match '/subscriptions/|fixture-account|foreign-account'
    }
    $signals = @($streams.Output -split '\r?\n' | Where-Object { $_ -match 'advancedAuditing\.retentionSetup' })
    $signals.Count | Should -Be 1
    ($signals[0] | ConvertFrom-Json).status | Should -BeExactly $Expected
    $streams.Output | Should -Match 'Set-Mailbox invocation summary'
  }

  It 'observes the synthetic provider marker on each PowerShell stream in the control' {
    $streams = Invoke-RunbookHarness -Mode ProviderStreamProbe -CaptureStreams
    foreach ($name in $streams.Keys) {
      $streams[$name] | Should -Match 'private\.two@example\.invalid' -Because "the fixture must exercise the $name stream"
    }
  }

  It 'sanitizes <Mode> across PowerShell streams while retaining terminating failure and cleanup' -ForEach @(
    @{ Mode = 'ProxyDefault'; ErrorText = 'Set-Mailbox audit update failed (CmdletNeedsProxyException).'; Matched = 3; Attempted = 1; Returned = 0; Unresolved = 1; Unattempted = 2 }
    @{ Mode = 'ProxySingle'; ErrorText = 'Single-mailbox audit update failed (CmdletNeedsProxyException).'; Matched = 1; Attempted = 1; Returned = 0; Unresolved = 1; Unattempted = 0 }
    @{ Mode = 'ConnectFailure'; ErrorText = 'Connect-ExchangeOnline failed.'; Matched = $null; Attempted = 0 }
    @{ Mode = 'InventoryFailure'; ErrorText = 'Get-Mailbox inventory failed.'; Matched = $null; Attempted = 0 }
    @{ Mode = 'DisconnectFailure'; ErrorText = 'Disconnect-ExchangeOnline failed.'; Matched = 3; Attempted = 3; Returned = 3; Unresolved = 0; Unattempted = 0 }
    @{ Mode = 'UpdateAndDisconnectFailure'; ErrorText = 'Set-Mailbox audit update failed.'; Matched = 3; Attempted = 1; Returned = 0; Unresolved = 1; Unattempted = 2 }
  ) {
    $streams = Invoke-RunbookHarness -Mode $Mode -CaptureStreams
    foreach ($name in $streams.Keys) {
      $streams[$name] | Should -Not -Match 'private\..+@example\.invalid' -Because "$name must exclude the provider marker"
    }
    $summary = ($streams.Output -split '\r?\n' | Where-Object { $_ -like 'FIXTURE_SUMMARY=*' }) -replace '^FIXTURE_SUMMARY=', '' |
      ConvertFrom-Json -ErrorAction Stop
    $summary.TerminalError | Should -BeExactly $ErrorText
    $summary.SetMailboxInvocations | Should -Be $Attempted
    $summary.SetMailboxExecutions | Should -Be $Attempted
    $summary.DisconnectCalls | Should -Be 1
    if ($null -eq $Matched) {
      $streams.Output | Should -Not -Match 'Set-Mailbox invocation summary'
    }
    else {
      $outcome = "Set-Mailbox invocation summary (matched=$Matched, attempted=$Attempted, returned=$Returned, unresolved=$Unresolved, unattempted=$Unattempted). Mailbox configuration was not verified."
      @($streams.Output -split '\r?\n' | Where-Object { $_ -like 'Set-Mailbox invocation summary*' }) | Should -Be @($outcome)
    }
    if ($Mode -eq 'UpdateAndDisconnectFailure') {
      $streams.Warning | Should -BeExactly 'Disconnect-ExchangeOnline failed.'
    }
  }
}

Describe 'Automation runbook publication' {
  BeforeAll {
    $commonPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'hooks/Common.ps1'
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($commonPath, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }
    $publisher = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Publish-AutomationRunbookContent'
    }, $true)
    if (-not $publisher) { throw 'Runbook publisher was not found.' }
    $publisherDefinition = [scriptblock]::Create($publisher.Extent.Text)
  }

  It 'stops after <Name> fails' -ForEach @(
    @{ Name = 'show'; ExpectedCalls = 1; ErrorText = 'inspect' }
    @{ Name = 'replace-content'; ExpectedCalls = 2; ErrorText = 'replace content' }
    @{ Name = 'publish'; ExpectedCalls = 3; ErrorText = 'publish' }
  ) {
    & {
      . $publisherDefinition
      function Assert-AuditAutomationWrite { param($Context, $SubscriptionId, $ResourceGroupName, $AutomationAccountName) }
      $filePath = Join-Path $TestDrive 'runbook.ps1'
      Set-Content -LiteralPath $filePath -Value 'Write-Output "fixture"'
      $script:publisherCalls = [System.Collections.Generic.List[string]]::new()
      $failedCommand = $Name
      function az {
        $commandName = [string]$args[2]
        $script:publisherCalls.Add($commandName)
        $global:LASTEXITCODE = if ($commandName -eq $failedCommand) { 7 } else { 0 }
      }
      try {
        {
          Publish-AutomationRunbookContent -SubscriptionId 'test-subscription' -ResourceGroupName 'test-group' `
            -AutomationAccountName 'test-automation' -RunbookName 'test-runbook' -FilePath $filePath
        } | Should -Throw "*$ErrorText*"
        $script:publisherCalls.Count | Should -Be $ExpectedCalls
      }
      finally {
        $global:LASTEXITCODE = 0
      }
    }
  }
}
