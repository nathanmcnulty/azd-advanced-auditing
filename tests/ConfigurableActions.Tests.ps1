#Requires -Version 7.6
BeforeAll {
  $script:actionRepoRoot = Split-Path $PSScriptRoot -Parent
  function Invoke-ActionRunbookFixture {
    param([switch]$Validate, [switch]$WhatIf, [switch]$MissingUpdate, [switch]$OnlyFolderPermissionAliases)
    $state = @{ setters=@(); queries=@(); connects=0; disconnects=0; output=@(); error=$null }
    function Get-Module {
      param($Name,[switch]$ListAvailable)
      [pscustomobject]@{Path='offline-eom-fixture';Version=[version]'3.10.1'}
    }
    function Import-Module { param($Name,[switch]$Force) }
    function Connect-ExchangeOnline { param([switch]$ManagedIdentity,$Organization,$ShowBanner) $state.connects++ }
    function Disconnect-ExchangeOnline { param($Confirm,$ErrorAction) $state.disconnects++ }
    function Get-MailboxAuditBypassAssociation { param($ResultSize) }
    function Get-Mailbox {
      param($Identity,$ResultSize,$Filter)
      $state.queries += @{identity=$Identity;resultSize=$ResultSize;filter=[string]$Filter}
      # Configurable sets with the canonical folder operation and no AttachmentAccess.
      $all = @('Update','Copy','Move','MoveToDeletedItems','SoftDelete','HardDelete','FolderBind',
        'SendAs','SendOnBehalf','MessageBind','Create','UpdateFolderPermissions','UpdateInboxRules',
        'UpdateCalendarDelegation','RecordDelete','ApplyRecord','MailItemsAccessed','UpdateComplianceTag',
        'Send','PriorityCleanupDelete','ApplyPriorityCleanup','PreservedMailItemProactively',
        'MailboxLogin','SearchQueryInitiated')
      if ($MissingUpdate) { $all = @($all | Where-Object { $_ -ne 'Update' }) }
      if ($OnlyFolderPermissionAliases) {
        $all = @($all | Where-Object { $_ -ne 'UpdateFolderPermissions' })
        $all += @('AddFolderPermissions','ModifyFolderPermissions','RemoveFolderPermissions')
      }
      foreach ($address in @('first@example.com','second@example.com')) {
        [pscustomobject]@{PrimarySmtpAddress=$address;AuditEnabled=$true;AuditLogAgeLimit=[timespan]::FromDays(365);AuditAdmin=$all;AuditDelegate=$all;AuditOwner=$all}
      }
    }
    function Set-Mailbox {
      param($Identity,$AuditEnabled,$AuditLogAgeLimit,$AuditAdmin,$AuditDelegate,$AuditOwner)
      foreach ($actions in @($AuditAdmin,$AuditDelegate,$AuditOwner)) {
        if ($actions.add -contains 'AttachmentAccess') { throw 'Service fixture rejects non-configurable AttachmentAccess.' }
      }
      $state.setters += @{identity=$Identity;enabled=$AuditEnabled;age=$AuditLogAgeLimit;admin=$AuditAdmin;delegate=$AuditDelegate;owner=$AuditOwner}
    }
    try {
      if ($Validate) { & (Join-Path $script:actionRepoRoot 'runbooks/Validate-AdvancedAuditingConfiguration.ps1') -Organization 'fixture.onmicrosoft.com' | Out-Null }
      else { $state.output = @(& (Join-Path $script:actionRepoRoot 'runbooks/Enable-AdvancedAuditing.ps1') -Organization 'fixture.onmicrosoft.com' -WhatIf:$WhatIf) }
    } catch { $state.error=$_.Exception.Message }
    return $state
  }
}
Describe 'Configurable mailbox audit actions' {
  It 'remediates every returned mailbox with the canonical configurable folder action' {
    $result=Invoke-ActionRunbookFixture
    $result.error | Should -BeNullOrEmpty
    $result.setters.Count | Should -Be 2
    @($result.setters.identity) | Should -Be @('first@example.com','second@example.com')
    foreach ($setter in $result.setters) {
      $setter.enabled | Should -BeTrue
      $setter.age | Should -Be 365
      foreach ($role in @('admin','delegate','owner')) {
        @($setter[$role].Keys) | Should -Be @('add')
        ($setter[$role].add -is [array]) | Should -BeTrue
        $setter[$role].add | Should -Contain 'Update'
        $setter[$role].add | Should -Contain 'UpdateFolderPermissions'
        $setter[$role].add | Should -Not -Contain 'AddFolderPermissions'
        $setter[$role].add | Should -Not -Contain 'ModifyFolderPermissions'
        $setter[$role].add | Should -Not -Contain 'RemoveFolderPermissions'
      }
    }
    @($result.queries | Where-Object { $_.resultSize -eq 'Unlimited' }).Count | Should -Be 1
    $result.queries[0].filter | Should -Match 'RecipientType -eq "UserMailbox" -and RecipientTypeDetails -ne "DiscoveryMailbox"'
    $result.disconnects | Should -Be 1
  }
  It 'previews the matching mailbox count without attempting updates' {
    $result=Invoke-ActionRunbookFixture -WhatIf
    $result.error | Should -BeNullOrEmpty
    $result.setters.Count | Should -Be 0
    $result.output | Should -Contain 'WhatIf preview identified 2 user mailboxes. No Set-Mailbox calls were made; server-side update validation was not performed.'
    $result.disconnects | Should -Be 1
  }
  It 'accepts configured audit lists with the canonical folder action and no redundant values' {
    $result=Invoke-ActionRunbookFixture -Validate
    $result.error | Should -BeNullOrEmpty
    $result.setters.Count | Should -Be 0
    $result.disconnects | Should -Be 1
  }
  It 'still rejects a missing configurable action' {
    $result=Invoke-ActionRunbookFixture -Validate -MissingUpdate
    $result.error | Should -Match 'missing expected AuditAdmin entries'
    $result.setters.Count | Should -Be 0
    $result.disconnects | Should -Be 1
  }
  It 'requires UpdateFolderPermissions even when the three redundant values are present' {
    $result=Invoke-ActionRunbookFixture -Validate -OnlyFolderPermissionAliases
    $result.error | Should -Match 'missing expected AuditAdmin entries'
    $result.error | Should -Match 'missing expected AuditDelegate entries'
    $result.error | Should -Match 'missing expected AuditOwner entries'
    $result.setters.Count | Should -Be 0
    $result.disconnects | Should -Be 1
  }
}
