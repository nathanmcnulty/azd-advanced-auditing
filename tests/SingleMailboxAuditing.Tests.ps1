BeforeAll {
  $script:runbook = Join-Path $PSScriptRoot '../runbooks/Enable-AdvancedAuditing.ps1'
  $script:exchangeGuid = '11111111-2222-4333-8444-555555555555'
  $script:directoryGuid = '66666666-7777-4888-8999-aaaaaaaaaaaa'

  function Invoke-SingleMailboxFixture {
    param([hashtable]$Arguments, [object[]]$Results = @(), [switch]$ProviderFailure, [switch]$WriteFailure)

    $calls = [pscustomobject]@{
      Connections = 0
      Disconnects = 0
      VariableReads = 0
      Reads = [System.Collections.Generic.List[object]]::new()
      Writes = [System.Collections.Generic.List[object]]::new()
    }

    function Get-AutomationVariable { $calls.VariableReads++; throw 'Unexpected Automation variable access.' }
    function Get-Module {
      param([string]$Name, [switch]$ListAvailable)
      [pscustomobject]@{ Version = [version]'3.10.1'; Path = 'synthetic-provider' }
    }
    function Import-Module { param([string]$Name, [switch]$Force) }
    function Connect-ExchangeOnline {
      param([switch]$ManagedIdentity, [string]$Organization, [switch]$ShowBanner)
      if (-not $ManagedIdentity -or $Organization -ne 'fixture.example.invalid') { throw 'Unexpected connection.' }
      $calls.Connections++
    }
    function Disconnect-ExchangeOnline { param([switch]$Confirm); $calls.Disconnects++ }
    function Get-Mailbox {
      [CmdletBinding()]
      param([string]$Identity, [string]$ResultSize, [string]$Filter)
      $calls.Reads.Add(@{ Identity = $Identity; Size = $ResultSize; Filter = $Filter })
      if ($ProviderFailure) { throw 'synthetic-provider@fixture.invalid' }
      $Results
    }
    function Set-Mailbox {
      [CmdletBinding()]
      param([string]$Identity, [bool]$AuditEnabled, [int]$AuditLogAgeLimit, $AuditAdmin, $AuditDelegate, $AuditOwner)
      $calls.Writes.Add(@{
        Identity = $Identity
        Enabled = $AuditEnabled
        Days = $AuditLogAgeLimit
        Actions = @($AuditAdmin.add.Count, $AuditDelegate.add.Count, $AuditOwner.add.Count)
      })
      if ($WriteFailure) { throw 'CmdletNeedsProxyException for synthetic-provider@fixture.invalid' }
      'synthetic-provider@fixture.invalid'
    }

    $output = [System.Collections.Generic.List[string]]::new()
    $failure = $null
    try {
      & $script:runbook -Organization 'fixture.example.invalid' @Arguments |
        ForEach-Object { $output.Add([string]$_) }
    } catch {
      $failure = $_.Exception.Message
    }
    [pscustomobject]@{ Calls = $calls; Output = $output -join "`n"; Failure = $failure }
  }

  function New-SyntheticMailbox {
    param($ExchangeGuid = $script:exchangeGuid, $Guid = $script:directoryGuid, $Type = 'UserMailbox')
    [pscustomobject]@{ ExchangeGuid = $ExchangeGuid; Guid = $Guid; RecipientTypeDetails = $Type }
  }
}

Describe 'Single-mailbox auditing selector' {
  It 'exposes one input parameter set for Azure Automation publication' {
    $parameterSets = (Get-Command $script:runbook -ErrorAction Stop).ParameterSets
    @($parameterSets).Count | Should -Be 1
    $parameterSets[0].Parameters.Name | Should -Contain 'SingleMailbox'
    $parameterSets[0].Parameters.Name | Should -Contain 'MailboxExchangeGuid'
  }

  It 'fails before connecting for <Name>' -ForEach @(
    @{ Name = 'missing GUID'; Arguments = @{ SingleMailbox = $true } }
    @{ Name = 'GUID without opt-in'; Arguments = @{ MailboxExchangeGuid = '11111111-2222-4333-8444-555555555555' } }
    @{ Name = 'false opt-in'; Arguments = @{ SingleMailbox = $false; MailboxExchangeGuid = '11111111-2222-4333-8444-555555555555' } }
    @{ Name = 'empty GUID'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = '' } }
    @{ Name = 'null GUID'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = $null } }
    @{ Name = 'whitespace'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = ' ' } }
    @{ Name = 'wildcard'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = '*' } }
    @{ Name = 'filter syntax'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = "' -or '1' -eq '1" } }
    @{ Name = 'zero GUID'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = '00000000-0000-0000-0000-000000000000' } }
    @{ Name = 'noncanonical format'; Arguments = @{ SingleMailbox = $true; MailboxExchangeGuid = '{11111111-2222-4333-8444-555555555555}' } }
  ) {
    $result = Invoke-SingleMailboxFixture -Arguments $Arguments
    $result.Failure | Should -Match 'requires -SingleMailbox and a non-empty canonical -MailboxExchangeGuid'
    $result.Calls.Connections | Should -Be 0
    $result.Calls.Reads.Count | Should -Be 0
    $result.Calls.Writes.Count | Should -Be 0
  }

  It 'rejects <Name> without reading or writing another target' -ForEach @(
    @{ Name = 'no result'; MakeResults = { @() } }
    @{ Name = 'ambiguous results'; MakeResults = { New-SyntheticMailbox; New-SyntheticMailbox } }
    @{ Name = 'a mismatched Exchange GUID'; MakeResults = { New-SyntheticMailbox -ExchangeGuid 'cccccccc-2222-4333-8444-555555555555' } }
    @{ Name = 'a missing directory GUID'; MakeResults = { New-SyntheticMailbox -Guid $null } }
    @{ Name = 'a malformed directory GUID'; MakeResults = { New-SyntheticMailbox -Guid '*' } }
    @{ Name = 'an empty directory GUID'; MakeResults = { New-SyntheticMailbox -Guid ([guid]::Empty) } }
    @{ Name = 'a non-user mailbox'; MakeResults = { New-SyntheticMailbox -Type 'SharedMailbox' } }
    @{ Name = 'a discovery mailbox'; MakeResults = { New-SyntheticMailbox -Type 'DiscoveryMailbox' } }
    @{ Name = 'an incomplete result'; MakeResults = { [pscustomobject]@{ Guid = $script:directoryGuid } } }
  ) {
    $result = Invoke-SingleMailboxFixture -Arguments @{ SingleMailbox = $true; MailboxExchangeGuid = $script:exchangeGuid } -Results @(& $MakeResults)
    $result.Failure | Should -Match 'exactly one matching user mailbox with a valid directory GUID'
    $result.Calls.Reads.Count | Should -Be 1
    $result.Calls.Reads[0].Filter | Should -Be "ExchangeGuid -eq '$script:exchangeGuid' -and RecipientTypeDetails -eq 'UserMailbox'"
    $result.Calls.Reads[0].Size | Should -Be '2'
    $result.Calls.Reads[0].Identity | Should -BeNullOrEmpty
    $result.Calls.Writes.Count | Should -Be 0
    $result.Calls.Disconnects | Should -Be 1
    ($result.Output + $result.Failure) | Should -Not -Match $script:exchangeGuid
  }

  It 'does not retry or enumerate when the bounded provider read fails' {
    $result = Invoke-SingleMailboxFixture -Arguments @{ SingleMailbox = $true; MailboxExchangeGuid = $script:exchangeGuid } -ProviderFailure
    $result.Failure | Should -Be 'Single-mailbox lookup failed.'
    $result.Calls.Reads.Count | Should -Be 1
    $result.Calls.Writes.Count | Should -Be 0
    $result.Calls.Disconnects | Should -Be 1
  }

  It 'previews a single verified mailbox with zero writes' {
    $result = Invoke-SingleMailboxFixture -Arguments @{ SingleMailbox = $true; MailboxExchangeGuid = $script:exchangeGuid; WhatIf = $true } -Results @(New-SyntheticMailbox)
    $result.Failure | Should -BeNullOrEmpty
    $result.Output | Should -Match 'preview identified 1 user mailboxes'
    $result.Calls.Reads.Count | Should -Be 1
    $result.Calls.Writes.Count | Should -Be 0
    $result.Calls.Disconnects | Should -Be 1
  }

  It 'writes once using the verified directory GUID and the existing audit settings' {
    $result = Invoke-SingleMailboxFixture -Arguments @{ SingleMailbox = $true; MailboxExchangeGuid = $script:exchangeGuid; OperationalAlertsEnabled = $true } -Results @(New-SyntheticMailbox -ExchangeGuid ([guid]$script:exchangeGuid))
    $result.Failure | Should -BeNullOrEmpty
    $result.Calls.Reads.Count | Should -Be 1
    $result.Calls.Writes.Count | Should -Be 1
    $result.Calls.Writes[0].Identity | Should -Be $script:directoryGuid
    $result.Calls.Writes[0].Enabled | Should -BeTrue
    $result.Calls.Writes[0].Days | Should -Be 365
    $result.Calls.Writes[0].Actions | Should -Be @(22, 18, 19)
    $result.Calls.Disconnects | Should -Be 1
    $result.Calls.VariableReads | Should -Be 0
    $result.Output | Should -Match 'matched=1, attempted=1, returned=1, unresolved=0, unattempted=0'
    $result.Output | Should -Not -Match "fixture.invalid|$script:exchangeGuid|$script:directoryGuid"
  }

  It 'reports the proxy signature without exposing the provider message or retrying' {
    $result = Invoke-SingleMailboxFixture -Arguments @{ SingleMailbox = $true; MailboxExchangeGuid = $script:exchangeGuid } -Results @(New-SyntheticMailbox) -WriteFailure
    $result.Failure | Should -Be 'Single-mailbox audit update failed (CmdletNeedsProxyException).'
    $result.Calls.Writes.Count | Should -Be 1
    $result.Calls.Reads.Count | Should -Be 1
    $result.Calls.Disconnects | Should -Be 1
    $result.Output | Should -Match 'matched=1, attempted=1, returned=0, unresolved=1, unattempted=0'
  }
}
