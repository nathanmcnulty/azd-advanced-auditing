#Requires -Version 7.6
<#
.SYNOPSIS
Configures advanced mailbox auditing.

.DESCRIPTION
The -WhatIf option performs a client-side inventory preview and reports only
the matching mailbox count. It does not call Set-Mailbox or validate whether
Exchange will accept the server-side updates. Optional retention telemetry is
read and emitted only when operational alerts are explicitly enabled and the
run is not a WhatIf preview. The deployment supplies ExpectedAutomationAccountId
independently of the stored observation. Absent or mismatched bindings yield
unknown and never expose the stored account ID.

After a normal run inventories mailboxes, it reports aggregate Set-Mailbox
invocation outcomes. A normal return measures command execution only.
Use separate configuration validation to check the observed mailbox settings.
Exchange failures report the failed operation and the known proxy class
without emitting provider messages or mailbox identities.

For a single-mailbox run, supply both -SingleMailbox and the intended user
mailbox's -MailboxExchangeGuid. The lookup must return exactly one matching
mailbox before an update can occur. Use -WhatIf to check targeting without a
write.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$Organization = '',

  [Parameter(Mandatory = $false)]
  [bool]$OperationalAlertsEnabled = $false,

  [Parameter(Mandatory = $false)]
  [switch]$WhatIf,

  [switch]$SingleMailbox,

  [string]$MailboxExchangeGuid,

  [string]$ExpectedAutomationAccountId = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Azure Automation does not publish runbook parameter sets. An explicitly bound
# selector input still opts into the guarded path, even when its value is empty.
$isSingleMailbox = $PSBoundParameters.ContainsKey('SingleMailbox') -or $PSBoundParameters.ContainsKey('MailboxExchangeGuid')
if ($isSingleMailbox) {
  if (-not $SingleMailbox.IsPresent -or $MailboxExchangeGuid -notmatch '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z' -or
      [guid]$MailboxExchangeGuid -eq [guid]::Empty) {
    throw 'Single-mailbox mode requires -SingleMailbox and a non-empty canonical -MailboxExchangeGuid.'
  }
  $targetExchangeGuid = [guid]$MailboxExchangeGuid
}

function ConvertTo-AuditRetentionSetupSignal {
  param([AllowNull()][string]$RawState, [string]$ExpectedAccountId, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
  $status='unknown'
  $observedAt=$null
  try {
    if ([string]::IsNullOrWhiteSpace($RawState) -or $RawState.Length -gt 2048) { throw 'Invalid state' }
    $state=$RawState | ConvertFrom-Json -NoEnumerate -DateKind String -ErrorAction Stop
    if ($state -isnot [pscustomobject] -or $state.accountId -isnot [string] -or
      -not [string]::Equals($state.accountId, $ExpectedAccountId, [StringComparison]::OrdinalIgnoreCase) -or
      $state.kind -isnot [string] -or $state.schemaVersion -isnot [string] -or $state.setupState -isnot [string] -or
      @($state.PSObject.Properties.Name | Where-Object { $_ -notin @('kind','schemaVersion','accountId','observedAt','setupState') }).Count -or
      $state.kind -cne 'advancedAuditing.retentionSetup' -or $state.schemaVersion -cne '1.0' -or
      $state.accountId -notmatch '\A/subscriptions/[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}/resourceGroups/[A-Za-z0-9_.()-]+/providers/Microsoft\.Automation/automationAccounts/[A-Za-z0-9_-]+\z' -or
      $state.setupState -cnotin @('setupVerified','setupUnavailable','setupFailed') -or $state.observedAt -isnot [string]) { throw 'Invalid state' }
    $stamp=[DateTimeOffset]::Parse($state.observedAt,[Globalization.CultureInfo]::InvariantCulture)
    if ($stamp -gt $Now.AddMinutes(5)) { throw 'Invalid state' }
    $observedAt=$stamp.ToUniversalTime().ToString('o')
    $status=if($stamp -lt $Now.AddDays(-7)){'stale'}elseif($state.setupState -eq 'setupVerified'){'bootstrapVerified'}else{'degraded'}
  } catch { $status='unknown'; $observedAt=$null }
  # Azure Monitor binds the stream to the configured Automation account _ResourceId.
  # Keep the full identifier inside the state record; never echo it into JobStreams.
  [ordered]@{kind='advancedAuditing.retentionSetup';schemaVersion='1.0';status=$status;observedAt=$observedAt;recordedAt=$Now.ToUniversalTime().ToString('o');evidenceScope='bootstrapOnly'} | ConvertTo-Json -Compress
}

function Write-AuditRetentionSetupSignal {
  [CmdletBinding()]
  param(
    [bool]$OperationalAlertsEnabled = $false,
    [string]$ExpectedAccountId,
    [switch]$WhatIf
  )

  if (-not $OperationalAlertsEnabled -or $WhatIf.IsPresent) { return }

  # Keep provider messages out of Automation streams, even in verbose sessions.
  $WarningPreference = 'Ignore'
  $VerbosePreference = 'SilentlyContinue'
  $DebugPreference = 'SilentlyContinue'
  $InformationPreference = 'Ignore'
  $ProgressPreference = 'SilentlyContinue'
  $retentionSetupState = $null
  try { $retentionSetupState = [string](Get-AutomationVariable -Name 'AuditRetentionSetupState' -ErrorAction Stop 3>$null 4>$null 5>$null 6>$null) } catch { }
  Write-Output (ConvertTo-AuditRetentionSetupSignal -RawState $retentionSetupState -ExpectedAccountId $ExpectedAccountId)
}

function Get-ExchangeOrganization {
  param([Parameter(Mandatory = $false)][AllowEmptyString()][string]$ConfiguredValue)

  if (-not [string]::IsNullOrWhiteSpace($ConfiguredValue)) {
    return $ConfiguredValue.Trim()
  }

  try {
    $automationValue = Get-AutomationVariable -Name 'ExchangeOrganization' -ErrorAction Stop
    if (-not [string]::IsNullOrWhiteSpace([string]$automationValue)) {
      return [string]$automationValue
    }
  }
  catch {
    Write-Verbose "Could not read Automation variable ExchangeOrganization: $($_.Exception.Message)"
  }

  throw "Exchange organization was not provided and Automation variable 'ExchangeOrganization' is empty."
}

$exchangeOrganization = Get-ExchangeOrganization -ConfiguredValue $Organization
if (-not $isSingleMailbox) {
  Write-AuditRetentionSetupSignal -OperationalAlertsEnabled $OperationalAlertsEnabled -ExpectedAccountId $ExpectedAutomationAccountId -WhatIf:$WhatIf.IsPresent
}
$minimumExchangeOnlineManagementVersion = [version]'3.10.1'
$exchangeOnlineManagementModule = Get-Module -ListAvailable -Name 'ExchangeOnlineManagement' |
  Where-Object { $_.Version -ge $minimumExchangeOnlineManagementVersion } |
  Sort-Object Version -Descending |
  Select-Object -First 1

if (-not $exchangeOnlineManagementModule) {
  throw "ExchangeOnlineManagement version $minimumExchangeOnlineManagementVersion or newer is not available in the Automation runtime."
}

Import-Module -Name $exchangeOnlineManagementModule.Path -Force
Write-Output "Using ExchangeOnlineManagement $($exchangeOnlineManagementModule.Version)."

$auditAdminActions = @(
  'Update', 'Copy', 'Move', 'MoveToDeletedItems', 'SoftDelete', 'HardDelete', 'FolderBind',
  'SendAs', 'SendOnBehalf', 'MessageBind', 'Create', 'UpdateFolderPermissions',
  'UpdateInboxRules', 'UpdateCalendarDelegation', 'RecordDelete', 'ApplyRecord',
  'MailItemsAccessed', 'UpdateComplianceTag', 'Send',
  'PriorityCleanupDelete', 'ApplyPriorityCleanup', 'PreservedMailItemProactively'
)

$auditDelegateActions = @(
  'Update', 'Move', 'MoveToDeletedItems', 'SoftDelete', 'HardDelete', 'FolderBind',
  'SendAs', 'SendOnBehalf', 'Create', 'UpdateFolderPermissions', 'UpdateInboxRules', 'RecordDelete',
  'ApplyRecord', 'MailItemsAccessed', 'UpdateComplianceTag',
  'PriorityCleanupDelete', 'ApplyPriorityCleanup', 'PreservedMailItemProactively'
)

$auditOwnerActions = @(
  'Update', 'Move', 'MoveToDeletedItems', 'SoftDelete', 'HardDelete', 'Create', 'MailboxLogin',
  'UpdateFolderPermissions', 'UpdateInboxRules', 'UpdateCalendarDelegation', 'RecordDelete',
  'ApplyRecord', 'MailItemsAccessed', 'UpdateComplianceTag', 'Send', 'SearchQueryInitiated',
  'PriorityCleanupDelete', 'ApplyPriorityCleanup',
  'PreservedMailItemProactively'
)

# Hosted PowerShell can collect diagnostic streams even when their rendered output is redirected.
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$InformationPreference = 'Ignore'
$ProgressPreference = 'SilentlyContinue'

$processingCompleted = $false
try {
  try {
    Connect-ExchangeOnline -ManagedIdentity -Organization $exchangeOrganization -ShowBanner:$false *> $null
  } catch {
    throw 'Connect-ExchangeOnline failed.'
  }

  if ($isSingleMailbox) {
    try {
      $mailboxes = @(Get-Mailbox -ResultSize 2 -Filter "ExchangeGuid -eq '$targetExchangeGuid' -and RecipientTypeDetails -eq 'UserMailbox'" -ErrorAction Stop 2>$null 3>$null 4>$null 5>$null 6>$null)
    } catch {
      throw 'Single-mailbox lookup failed.'
    }

    $selectionError = 'Single-mailbox lookup must return exactly one matching user mailbox with a valid directory GUID.'
    if ($mailboxes.Count -ne 1 -or $null -eq $mailboxes[0]) { throw $selectionError }
    $mailbox = $mailboxes[0]
    $returnedExchangeGuid = [guid]::Empty
    $directoryGuid = [guid]::Empty
    if ($mailbox.PSObject.Properties['RecipientTypeDetails']?.Value -ne 'UserMailbox' -or
        -not [guid]::TryParseExact([string]$mailbox.PSObject.Properties['ExchangeGuid']?.Value, 'D', [ref]$returnedExchangeGuid) -or
        $returnedExchangeGuid -ne $targetExchangeGuid -or
        -not [guid]::TryParseExact([string]$mailbox.PSObject.Properties['Guid']?.Value, 'D', [ref]$directoryGuid) -or
        $directoryGuid -eq [guid]::Empty) {
      throw $selectionError
    }
  }
  else {
    try {
      $mailboxes = @(Get-Mailbox -ResultSize Unlimited -Filter { RecipientType -eq "UserMailbox" -and RecipientTypeDetails -ne "DiscoveryMailbox" } 2>$null 3>$null 4>$null 5>$null 6>$null)
    } catch {
      throw 'Get-Mailbox inventory failed.'
    }
  }

  if ($WhatIf.IsPresent) {
    Write-Output "WhatIf preview identified $($mailboxes.Count) user mailboxes. No Set-Mailbox calls were made; server-side update validation was not performed."
  }
  else {
    Write-Output "Processing $($mailboxes.Count) user mailboxes."

    $attempted = 0
    $returned = 0
    try {
      if (-not $isSingleMailbox -and $mailboxes.Count -gt 0) {
        try {
          Get-Mailbox -Identity $mailboxes[0].PrimarySmtpAddress.ToString() *> $null
        } catch {
          throw 'Get-Mailbox preflight lookup failed.'
        }
      }

      foreach ($mailbox in $mailboxes) {
        $identity = if ($isSingleMailbox) { $directoryGuid.ToString('D') } else { $mailbox.PrimarySmtpAddress.ToString() }

        $setMailboxParams = @{
          Identity        = $identity
          AuditEnabled    = $true
          AuditLogAgeLimit = 365
          AuditAdmin      = @{ add = $auditAdminActions }
          AuditDelegate   = @{ add = $auditDelegateActions }
          AuditOwner      = @{ add = $auditOwnerActions }
        }

        $attempted++
        try {
          Set-Mailbox @setMailboxParams *> $null
        } catch {
          $message = if ($isSingleMailbox) { 'Single-mailbox audit update failed' } else { 'Set-Mailbox audit update failed' }
          if ($_.Exception.ToString() -match '\bCmdletNeedsProxyException\b') {
            $message += ' (CmdletNeedsProxyException)'
          }
          throw "$message."
        }
        $returned++
      }
    }
    finally {
      $unresolved = $attempted - $returned
      $unattempted = $mailboxes.Count - $attempted
      Write-Output ("Set-Mailbox invocation summary (matched=$($mailboxes.Count), attempted=$attempted, " +
        "returned=$returned, unresolved=$unresolved, unattempted=$unattempted). Mailbox configuration was not verified.")
    }
  }
  $processingCompleted = $true
}
finally {
  try {
    Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue *> $null
  } catch {
    if ($processingCompleted) { throw 'Disconnect-ExchangeOnline failed.' }
    Write-Warning 'Disconnect-ExchangeOnline failed.' -WarningAction Continue
  }
}
