#Requires -Version 7.6
# Private helpers for the manual Automation caller. Never return a provider DTO.
function New-AuditJobBinding {
  param([string]$RunbookName, [hashtable]$Parameters)

  $binding = @{
    Runbook = $RunbookName
    HasRunbook = $false
    HasResourceId = $false
    ServiceId = $null
    Mode = $null
    SampleSize = 0
    Single = $false
    ModeVerified = $true
    StartStatus = ''
    HasException = $false
    Diagnostic = $null
    ConflictingDiagnostics = $false
  }
  if ($null -eq $Parameters) { $Parameters = @{} }
  foreach ($value in $Parameters.Values) {
    if ($value -isnot [string] -and $value -isnot [bool] -and $value -isnot [int] -and $value -isnot [long]) {
      $binding.ModeVerified = $false
    }
  }
  if ([string]::Equals($RunbookName, 'Enable-AdvancedAuditing', [StringComparison]::OrdinalIgnoreCase)) {
    $binding.Mode = 'Remediation'
    if ($Parameters.ContainsKey('WhatIf')) {
      $preview = $false
      if (-not [bool]::TryParse([string]$Parameters.WhatIf, [ref]$preview)) { $binding.ModeVerified = $false }
      if ($preview) { $binding.Mode = 'Preview' }
    }
    if ($Parameters.ContainsKey('SingleMailbox') -or $Parameters.ContainsKey('MailboxExchangeGuid')) {
      $binding.Single = $true
      $selector = [guid]::Empty
      if (-not [string]::Equals([string]$Parameters['SingleMailbox'], 'true', [StringComparison]::OrdinalIgnoreCase) -or
          -not [guid]::TryParseExact([string]$Parameters['MailboxExchangeGuid'], 'D', [ref]$selector) -or
          $selector -eq [guid]::Empty) { $binding.ModeVerified = $false }
    }
  }
  elseif ([string]::Equals($RunbookName, 'Validate-AdvancedAuditingConfiguration', [StringComparison]::OrdinalIgnoreCase)) {
    $binding.Mode = 'FullValidation'
    if ($Parameters.ContainsKey('SampleSize')) {
      $size = [string]$Parameters.SampleSize
      if ($size -cnotmatch '\A(?:0|[1-9][0-9]{0,6})\z' -or [int]$size -gt 1000000) { $binding.ModeVerified = $false }
      elseif ([int]$size -gt 0) {
        $binding.Mode = 'SampleValidation'
        $binding.SampleSize = [int]$size
      }
    }
  }
  if ($binding.Mode) {
    $allowed = if ($binding.Mode -in @('FullValidation','SampleValidation')) {
      @('Organization','SampleSize')
    } else {
      @('Organization','OperationalAlertsEnabled','ExpectedAutomationAccountId','WhatIf','SingleMailbox','MailboxExchangeGuid')
    }
    foreach ($key in $Parameters.Keys) {
      if ($key -isnot [string] -or $key -notin $allowed) { $binding.ModeVerified = $false }
    }
  }
  return $binding
}

function Update-AuditJobBinding {
  param($Job, [hashtable]$Binding, [hashtable]$Parameters)

  # The CLI flattens ARM properties. Check every representation supplied on
  # creation and on every poll, retaining the service GUID separately.
  if ($Job.PSObject.Properties['id']?.Value) { $Binding.HasResourceId = $true }
  $sources = @($Job)
  $nested = $Job.PSObject.Properties['properties']?.Value
  if ($null -ne $nested) {
    if ($nested -isnot [pscustomobject]) { throw 'Automation job properties must be an object.' }
    foreach ($key in 'id','name') {
      $field = $nested.PSObject.Properties[$key]
      if ($field -and ($field.Value -isnot [string] -or
          -not [string]::Equals($field.Value, $Job.PSObject.Properties[$key]?.Value, [StringComparison]::OrdinalIgnoreCase))) {
        throw 'Automation job resource fields disagree.'
      }
    }
    $sources += $nested
  }
  foreach ($source in $sources) {
    foreach ($key in 'runbook','runbookName') {
      $field = $source.PSObject.Properties[$key]
      if (-not $field) { continue }
      $name = $field.Value
      if ($key -eq 'runbook') {
        if ($name -isnot [pscustomobject]) { throw 'Invalid Automation job runbook.' }
        $name = $name.PSObject.Properties['name']?.Value
      }
      if ($name -isnot [string] -or -not [string]::Equals($name, $Binding.Runbook, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Automation job does not match the requested runbook.'
      }
      $Binding.HasRunbook = $true
    }
    $service = $source.PSObject.Properties['jobId']
    if ($service) {
      $guid = [guid]::Empty
      if ($service.Value -isnot [string] -or $service.Value.Length -ne 36 -or
          -not [guid]::TryParseExact($service.Value, 'D', [ref]$guid) -or $guid -eq [guid]::Empty -or
          ($Binding.ServiceId -and $Binding.ServiceId -ne $guid.ToString('D'))) {
        throw 'Automation job service GUID is invalid or inconsistent.'
      }
      $Binding.ServiceId = $guid.ToString('D')
    }

    # Reconcile flat and nested exceptions across start and readback. Keep
    # only reconstructed diagnostics, never the raw exception or its fields.
    $exception = $source.PSObject.Properties['exception']?.Value
    if ($null -ne $exception -and ($exception -isnot [string] -or $exception.Length)) {
      $Binding.HasException = $true
      $message = Get-AutomationRunbookDiagnostic $exception
      if ($message) {
        if ($Binding.Diagnostic -and $Binding.Diagnostic -cne $message) { $Binding.ConflictingDiagnostics = $true }
        $Binding.Diagnostic = $message
      }
      elseif ($exception -is [string] -and $exception -cmatch '\AAdvanced auditing validation failed') {
        $Binding.ConflictingDiagnostics = $true
      }
    }

    # Dispatch arguments establish mode. Returned parameters may contradict
    # that selection, but must never select a different mode for presentation.
    $actual = $source.PSObject.Properties['parameters']?.Value
    if ($null -eq $actual) { continue }
    if ($actual -isnot [pscustomobject]) { $Binding.ModeVerified = $false; continue }
    foreach ($field in $actual.PSObject.Properties) {
      if ($field.Name -notin @('WhatIf','SingleMailbox','MailboxExchangeGuid','SampleSize','Organization')) { continue }
      if ($null -eq $Parameters -or -not $Parameters.ContainsKey($field.Name) -or
          $field.Value -isnot [string] -or
          -not [string]::Equals($field.Value, [string]$Parameters[$field.Name], [StringComparison]::OrdinalIgnoreCase)) {
        $Binding.ModeVerified = $false
      }
    }
  }
}

function ConvertFrom-AuditJobSummary {
  param($Text)
  if ($Text -isnot [string] -or $Text.Length -gt 640) { return }
  $count = '(0|[1-9][0-9]{0,9})'
  if ($Text -cmatch "\ASet-Mailbox invocation summary \(matched=$count, attempted=$count, returned=$count, unresolved=$count, unattempted=$count\)\. Mailbox configuration was not verified\.\z") {
    $matched, $attempted, $returned, $unresolved, $unattempted = 1..5 | ForEach-Object { [long]$Matches[$_] }
    if ($matched -gt [int]::MaxValue -or $returned -gt $attempted -or $attempted -gt $matched -or
        $unresolved -ne $attempted - $returned -or $unattempted -ne $matched - $attempted -or
        $unresolved -gt 1) { return }
    return [pscustomobject]@{
      Kind = 'Remediation'; Matched = [int]$matched; Attempted = [int]$attempted; Returned = [int]$returned
      Unresolved = [int]$unresolved; Unattempted = [int]$unattempted
    }
  }
  if ($Text -cmatch "\AWhatIf preview identified $count user mailboxes\. No Set-Mailbox calls were made; server-side update validation was not performed\.\z") {
    if ([long]$Matches[1] -le [int]::MaxValue) {
      return [pscustomobject]@{ Kind = 'Preview'; Matched = [int]$Matches[1] }
    }
  }
  if ($Text -cmatch "\AValidated complete advanced auditing settings on $count user mailboxes; no audit bypass associations were enabled\.\z") {
    if ([long]$Matches[1] -gt 0 -and [long]$Matches[1] -le [int]::MaxValue) {
      return [pscustomobject]@{ Kind = 'Validation'; Checked = [int]$Matches[1]; EnabledBypassAssociations = 0 }
    }
  }
}

function Get-AutomationRunbookDiagnostic {
  param($Text)
  if ($Text -isnot [string] -or $Text.Length -gt 640) { return }
  if ($Text -cmatch '\AAdvanced auditing validation failed for ([1-9][0-9]{0,9}) user mailbox\(es\): (.+)\.\z') {
    $total = [long]$Matches[1]
    if ($total -gt [int]::MaxValue) { return }
    $categories = @('AuditEnabled=false','AuditLogAgeLimit below 365 days','Missing expected AuditAdmin entries',
      'Missing expected AuditDelegate entries','Missing expected AuditOwner entries')
    $seen = @{}
    $parts = [Collections.Generic.List[string]]::new()
    foreach ($part in ($Matches[2] -csplit '; ')) {
      if ($part -cmatch '\AMailbox audit bypass enabled for ([1-9][0-9]{0,9}) association\(s\)\z') {
        # Associations come from a separate, unbounded query.
        $n = [long]$Matches[1]
        if ($n -gt [int]::MaxValue -or $seen.ContainsKey('Bypass')) { return }
        $seen.Bypass = $true
        $parts.Add("Mailbox audit bypass enabled for $n association(s)")
      }
      elseif ($part -cmatch '\A(.+) for ([1-9][0-9]{0,9}) user mailbox\(es\)\z') {
        $index = [array]::IndexOf($categories, $Matches[1])
        $n = [long]$Matches[2]
        if ($index -lt 0 -or $n -gt $total -or $seen.ContainsKey($index)) { return }
        $seen[$index] = $true
        $parts.Add("$($categories[$index]) for $n user mailbox(es)")
      }
      else { return }
    }
    return "Advanced auditing validation failed for $total user mailbox(es): $($parts -join '; ')."
  }
  switch -CaseSensitive -Regex ($Text) {
    '\A(?:Set-Mailbox audit update failed|Single-mailbox audit update failed) \(CmdletNeedsProxyException\)\.\z' {
      return 'Set-Mailbox audit update failed (CmdletNeedsProxyException).'
    }
    '\A(?:Set-Mailbox audit update failed|Single-mailbox audit update failed)\.\z' {
      return 'Set-Mailbox audit update failed.'
    }
  }
  foreach ($message in @('Connect-ExchangeOnline failed.', 'Disconnect-ExchangeOnline failed.', 'Single-mailbox lookup failed.',
      'Get-Mailbox inventory failed.', 'Get-Mailbox preflight lookup failed.', 'No user mailboxes were returned during validation.')) {
    if ([string]::Equals($Text, $message, [StringComparison]::Ordinal)) { return $message }
  }
}

function Invoke-AuditJobCli {
  param([string[]]$Arguments)

  # Hosted runspaces can collect diagnostics even when output is redirected.
  $WarningPreference = 'Ignore'
  $VerbosePreference = 'SilentlyContinue'
  $DebugPreference = 'SilentlyContinue'
  $InformationPreference = 'Ignore'
  $ProgressPreference = 'SilentlyContinue'
  $lines = & az @Arguments 2>$null 3>$null 4>$null 5>$null 6>$null
  if ($LASTEXITCODE -ne 0) { throw 'Automation CLI request failed.' }
  $text = $lines -join [Environment]::NewLine
  if ($text.Length -gt 4194304) { throw 'Oversized Automation response.' }
  # ConvertFrom-Json alone keeps the last occurrence of duplicate keys.
  $options = [System.Text.Json.JsonDocumentOptions]::new()
  $options.AllowDuplicateProperties = $false
  $document = [System.Text.Json.JsonDocument]::Parse($text, $options)
  $document.Dispose()
  ConvertFrom-Json -InputObject $text -DateKind String -NoEnumerate -Depth 64 -ErrorAction Stop
}

function Get-AuditStreamIdentity {
  param($Row, [string]$Collection)
  $key = $null
  foreach ($source in @($Row, $Row.properties)) {
    $truncated = $source.PSObject.Properties['isTruncated']
    if ($truncated -and ($truncated.Value -isnot [bool] -or $truncated.Value)) { throw 'Truncated stream.' }
    $id = $source.PSObject.Properties['id']
    if (-not $id) { continue }
    $prefix = "$Collection/"
    if ($id.Value -isnot [string] -or -not $id.Value.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Unbound stream.'
    }
    $child = $id.Value.Substring($prefix.Length)
    if ($null -ne $key -and -not [string]::Equals($key, $child, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Conflicting stream paths.'
    }
    $key = $child
  }
  foreach ($field in @($Row.PSObject.Properties['name'], $Row.PSObject.Properties['jobStreamId'],
      $Row.properties.PSObject.Properties['jobStreamId'])) {
    if (-not $field) { continue }
    if ($field.Value -isnot [string] -or ($null -ne $key -and
        -not [string]::Equals($key, $field.Value, [StringComparison]::OrdinalIgnoreCase))) {
      throw 'Conflicting stream identity.'
    }
    $key = $field.Value
  }
  if ($null -ne $key -and $key -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,255}\z') { throw 'Invalid stream identity.' }
  return $key
}

function Get-AuditNextStreamPage {
  param($Next, [string]$Endpoint)
  # Require the literal ARM collection, with no alternate host, path escapes,
  # dot segments, fragments or new filters. Never dispatch the supplied URL.
  $prefix = "${Endpoint}?"
  if ($Next -isnot [string] -or $Next.Length -gt 4096 -or
      -not $Next.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'Invalid continuation.' }
  $token = $null
  $version = $false
  foreach ($part in $Next.Substring($prefix.Length).Split('&')) {
    if ($part -ceq 'api-version=2023-11-01' -and -not $version) { $version = $true }
    elseif (-not $token -and $part -match '\A(?:(?:\$|%24)?skiptoken|continuationToken)=(?:[a-z0-9._~+/=-]|%[0-9a-f]{2})+\z') {
      $token = $part
    }
    else { throw 'Unexpected continuation query.' }
  }
  if (-not $token) { throw 'Missing continuation token.' }
  return "${Endpoint}?api-version=2023-11-01&$token"
}

function Resolve-AuditJobFailure {
  param($Result, $Candidate, $Diagnostic, [hashtable]$Binding)

  # A fixed classification can survive a partial first page. Counts require
  # complete coverage and a mode verified against the original dispatch.
  $bound = $Binding.HasRunbook -and $Binding.HasResourceId -and $Binding.ModeVerified
  if (-not $bound) { return $Result }
  if ($Diagnostic -cmatch '\AAdvanced auditing validation failed for ([0-9]+) ') {
    if ($Candidate -or $Binding.Mode -notin @('FullValidation','SampleValidation') -or
        ($Binding.SampleSize -gt 0 -and [int]$Matches[1] -gt $Binding.SampleSize)) {
      $Result.State = 'Ambiguous'
    }
    elseif ($Result.State -ne 'Incomplete') {
      $scope = if ($Binding.SampleSize) { 'Sample validation' } else { 'Full validation' }
      $Result.Diagnostic = "$scope. $Diagnostic"
      $Result.State = 'Available'
    }
    return $Result
  }

  if ($Diagnostic -eq 'No user mailboxes were returned during validation.') {
    if ($Binding.Mode -in @('FullValidation','SampleValidation') -or
        $Binding.Runbook -eq 'Validate-ExchangeManagedIdentity') { $Result.Diagnostic = $Diagnostic }
    return $Result
  }
  if ($Binding.Mode -notin @('Remediation','Preview')) { return $Result }
  if ($Binding.Mode -eq 'Preview' -and $Diagnostic -cmatch '\A(?:Set-Mailbox|Get-Mailbox preflight)') { return $Result }
  $Result.Diagnostic = $Diagnostic
  if (-not $Candidate -or $Result.State -eq 'Incomplete') { return $Result }

  # The runbook enters the summary-producing finally block only after
  # inventory. Preflight, setter and disconnect failures occur at distinct
  # points in that block or after it. Never infer a write from a return.
  $compatible = $Binding.Mode -eq 'Remediation' -and $Candidate.Kind -eq 'Remediation' -and
    (-not $Binding.Single -or $Candidate.Matched -eq 1)
  if ($compatible) {
    $compatible = switch -Wildcard ($Diagnostic) {
      'Get-Mailbox preflight lookup failed.' { -not $Binding.Single -and $Candidate.Matched -gt 0 -and $Candidate.Attempted -eq 0 }
      'Set-Mailbox audit update failed*' { $Candidate.Unresolved -eq 1 }
      'Disconnect-ExchangeOnline failed.' { $Candidate.Returned -eq $Candidate.Matched }
      default { -not $Diagnostic -and $Candidate.Returned -lt $Candidate.Matched }
    }
  }
  if ($compatible) {
    $Result.Record = $Candidate
    $Result.State = 'Available'
  }
  else { $Result.State = 'Ambiguous' }
  return $Result
}

function Read-AuditJobEvidence {
  param([string]$SubscriptionId, [string]$ResourceGroupName, [string]$AutomationAccountName,
        [string]$JobName, [hashtable]$Binding, [switch]$Failed)

  $collection = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Automation/automationAccounts/$AutomationAccountName/jobs/$JobName/streams"
  $endpoint = "https://management.azure.com$collection"
  $uri = "${endpoint}?api-version=2023-11-01"
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $seen = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
  $result = [pscustomobject]@{ State = 'Unavailable'; Record = $null; Rows = $null; Partial = $false; Diagnostic = $null }
  $candidate = $null
  $diagnostic = $Binding.Diagnostic
  $ambiguous = $Binding.ConflictingDiagnostics
  $validationSeen = $false
  $count = 0
  try {
    do {
      if ($visited.Count -ge 8 -or -not $visited.Add($uri)) { throw 'Incomplete stream coverage.' }
      $page = Invoke-AuditJobCli @('rest','--method','GET','--uri',$uri,'--subscription',$SubscriptionId,'--only-show-errors','-o','json')
      if ($page -isnot [pscustomobject] -or $page.value -isnot [array]) { throw 'Invalid stream page.' }
      $count += $page.value.Count
      $result.Rows = $count
      $next = $page.PSObject.Properties['nextLink']?.Value
      $result.Partial = $null -ne $next -and ($next -isnot [string] -or $next.Length -gt 0)
      # Failure diagnostics remain a one-page read. Never promote a partial
      # page to aggregate evidence, even if its first row looks complete.
      if ($count -gt 2000) { throw 'Incomplete stream coverage.' }
      foreach ($row in $page.value) {
        if ($row -isnot [pscustomobject] -or $row.properties -isnot [pscustomobject]) { throw 'Malformed stream.' }
        $type = $row.properties.streamType
        $text = $row.properties.summary
        if ($type -isnot [string] -or $type -cnotmatch '\A(?:Output|Error|Warning|Verbose|Debug|Progress|Information)\z' -or
            $text -isnot [string] -or [string]::IsNullOrWhiteSpace($text)) { throw 'Incomplete stream.' }
        $key = Get-AuditStreamIdentity $row $collection
        if ($key) {
          $payload = "$type|$text"
          if ($seen.ContainsKey($key)) {
            if (-not [string]::Equals($seen[$key], $payload, [StringComparison]::Ordinal)) { $ambiguous = $true }
            continue
          }
          $seen.Add($key, $payload)
        }
        $failure = Get-AutomationRunbookDiagnostic $text
        $validationFailure = $text -cmatch '\AAdvanced auditing validation failed'
        if ($failure -or $type -ceq 'Error' -or ($Failed -and $validationFailure)) {
          if (-not $Failed) { $ambiguous = $true; continue }
          if ($validationFailure) {
            # Only a single complete Error record may supply category counts.
            # Identical redelivery under the same ID was handled above.
            if (-not $failure -or $type -cne 'Error' -or $validationSeen) { $ambiguous = $true }
            $validationSeen = $true
          }
          if ($failure) {
            if ($type -cnotin @('Error','Warning') -or ($diagnostic -and $diagnostic -cne $failure)) { $ambiguous = $true }
            $diagnostic = $failure
          }
          continue
        }
        if ($type -cne 'Output' -or ($Failed -and $result.Partial)) { continue }
        $record = ConvertFrom-AuditJobSummary $text
        if ($record) {
          if ($candidate) { $ambiguous = $true }
          $candidate = $record
        }
        elseif ($text -cmatch '\A(?:Set-Mailbox invocation|WhatIf preview|Validated complete|Advanced auditing validation failed)') {
          throw 'Invalid or truncated outcome.'
        }
      }
      if ($Failed -and $result.Partial) {
        $result.State = 'Incomplete'
        break
      }
      if ($result.Partial) { $uri = Get-AuditNextStreamPage $next $endpoint }
    } while ($result.Partial)
  }
  catch {
    $result.State = 'Incomplete'
    # A failed read cannot substantiate counts. Only an independent fixed
    # metadata classification can remain if the stream could not be opened.
    if (-not $Failed -or $null -ne $result.Rows) { return $result }
  }

  if ($ambiguous) { $result.State = 'Ambiguous'; return $result }
  if ($Failed) { return Resolve-AuditJobFailure $result $candidate $diagnostic $Binding }
  if (-not $candidate) { return $result }
  $expected = if ($Binding.Mode -in @('FullValidation','SampleValidation')) { 'Validation' } else { $Binding.Mode }
  if ($candidate.Kind -ne $expected -or
      ($candidate.Kind -eq 'Remediation' -and $candidate.Returned -ne $candidate.Matched) -or
      ($Binding.Single -and $candidate.Matched -ne 1) -or
      ($Binding.SampleSize -gt 0 -and $candidate.Checked -gt $Binding.SampleSize)) {
    $result.State = 'Ambiguous'
    return $result
  }
  $result.Record = $candidate
  $result.State = 'Available'
  return $result
}

function Format-AuditJobOutcome {
  param($Record, [hashtable]$Binding)
  switch ($Record.Kind) {
    'Remediation' {
      return ("Set-Mailbox invocation summary (matched=$($Record.Matched), attempted=$($Record.Attempted), returned=$($Record.Returned), " +
        "unresolved=$($Record.Unresolved), unattempted=$($Record.Unattempted)). Mailbox configuration was not verified.")
    }
    'Preview' { return "WhatIf preview matched $($Record.Matched) user mailboxes. No Set-Mailbox calls were made." }
    'Validation' {
      $scope = if ($Binding.Mode -eq 'SampleValidation') { "Sample validation (limit $($Binding.SampleSize))" } else { 'Full validation' }
      return "$scope checked $($Record.Checked) user mailboxes. The separate query returned zero enabled bypass associations."
    }
  }
}
