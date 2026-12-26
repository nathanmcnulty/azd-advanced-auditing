#Requires -Version 7.6
BeforeAll {
  . "$PSScriptRoot/../hooks/Common.ps1"
  function Start-Sleep {}
  function Assert-AuditAutomationWrite {}
  $script:enable = 'Enable-AdvancedAuditing'
  $script:validate = 'Validate-AdvancedAuditingConfiguration'
  $script:sub = '10000000-0000-4000-8000-000000000001'
  $script:nameId = '10000000-0000-4000-8000-000000000002'
  $script:service = '10000000-0000-4000-8000-000000000003'
  $script:jobPath = "/subscriptions/$sub/resourceGroups/inert-rg/providers/Microsoft.Automation/automationAccounts/inert-account/jobs/$nameId"
  $script:route = "https://management.azure.com$jobPath/streams?api-version=2023-11-01"
  $script:nextPage = $route + '&$skiptoken=SyntheticPrivateCursor'
  $script:invocation = 'Set-Mailbox invocation summary (matched=3, attempted=3, returned=3, unresolved=0, unattempted=0). Mailbox configuration was not verified.'
  $script:preview = 'WhatIf preview identified 3 user mailboxes. No Set-Mailbox calls were made; server-side update validation was not performed.'
  $script:success = 'Validated complete advanced auditing settings on 3 user mailboxes; no audit bypass associations were enabled.'
  $script:failure = 'Advanced auditing validation failed for 3 user mailbox(es): Missing expected AuditOwner entries for 2 user mailbox(es).'
  $script:source = Get-Content "$PSScriptRoot/../hooks/postprovision.ps1" -Raw
  $script:dispatch = [scriptblock]::Create($source.Substring($source.IndexOf('$runbookFailures =')))
  function New-Row($Summary, $Id = 'stream-1', $Type = 'Output') {
    @{ id="$jobPath/streams/$Id"; properties=@{streamType=$Type; summary=$Summary; jobStreamId=$Id} }
  }
  function az {
    $global:LASTEXITCODE = 0
    $command = $args[0..2] -join ' '
    $script:calls.Add($command)
    if ($args[[array]::IndexOf($args,'--subscription')+1] -cne $script:sub) { throw 'Missing scope' }
    switch ($command) {
      'automation runbook start' {
        $script:requested = $args[[array]::IndexOf($args,'--name')+1]
        if ($script:hook) { $script:created.runbook.name = $script:requested }
        return (ConvertTo-Json -InputObject $script:created -Depth 10 -Compress)
      }
      'automation job show' {
        if ($args[[array]::IndexOf($args,'--name')+1] -cne $script:nameId) { throw 'Wrong job' }
        if ($script:hook) { $script:observed.properties.runbook.name = $script:requested }
        if ($script:rawJob) { return $script:rawJob }
        return (ConvertTo-Json -InputObject $script:observed -Depth 10 -Compress)
      }
      'rest --method GET' {
        $uri = $args[[array]::IndexOf($args,'--uri')+1]
        $script:uris.Add($uri)
        if ($script:hook) {
          $line = if ($script:requested -eq $script:enable) { $script:invocation } else { $script:success }
          return (@{value=@((New-Row $line))}|ConvertTo-Json -Depth 10 -Compress)
        }
        if ($script:rawPage) { return $script:rawPage }
        if (-not $script:pages.ContainsKey($uri)) { throw 'SyntheticPrivate interrupted' }
        return (ConvertTo-Json -InputObject $script:pages[$uri] -Depth 10 -Compress)
      }
      default { throw 'Unexpected command' }
    }
  }
  function Select-Validation {
    $script:target.RunbookName = $script:validate
    $script:created.runbook.name = $script:validate
    $script:observed.properties.runbook.name = $script:validate
    $script:pages[$script:route].value = @((New-Row $script:success))
  }
}

Describe 'Bound Automation outcome reporting' {
  BeforeEach {
    $script:target = @{SubscriptionId=$sub; ResourceGroupName='inert-rg'; AutomationAccountName='inert-account'; RunbookName=$enable}
    $script:created = @{id=$jobPath; name=$nameId; runbook=@{name=$enable}; jobId=$service; status='New'}
    $script:observed = @{id=$jobPath; name=$nameId; properties=@{status='Completed'; runbook=@{name=$enable}; jobId=$service}}
    $script:pages = @{}
    $script:pages[$route] = @{value=@((New-Row $invocation))}
    $script:uris = [Collections.Generic.List[string]]::new()
    $script:calls = [Collections.Generic.List[string]]::new()
    $script:hook = $false
    $script:rawJob = $null
    $script:rawPage = $null
  }

  It 'returns typed normal counts for <N> matches, with no provider payload' -ForEach @(@{N=0},@{N=3}) {
    $pages[$route].value[0].properties.summary = $invocation.Replace('3', [string]$N)
    $observed.properties.parameters = @{OperationalAlertsEnabled='false'}
    $observed.provider = 'SyntheticPrivate'
    $result = Start-AutomationRunbookAndWait @target
    $result.status | Should -BeExactly Completed
    $result.Evidence | Should -BeExactly Available
    $result.Outcome.Kind | Should -BeExactly Remediation
    foreach ($key in 'Matched','Attempted','Returned') {
      $result.Outcome.$key | Should -BeOfType [int]
      $result.Outcome.$key | Should -Be $N
    }
    $result.Outcome.Unresolved | Should -Be 0
    $result.Outcome.Unattempted | Should -Be 0
    $result.jobId | Should -BeExactly $service
    $result.name | Should -BeExactly $nameId
    ($result | ConvertTo-Json -Depth 10) | Should -Not -Match 'SyntheticPrivate|parameters|exception|summary|/subscriptions/'
    @($uris) | Should -Be @($route)
  }

  It 'reads the second page and collapses only identical redelivery of the same stream' {
    $pages[$route] = @{value=@((New-Row 'SyntheticPrivate' 'other')); nextLink=$nextPage}
    $pages[$nextPage] = @{value=@((New-Row $invocation),(New-Row $invocation))}
    $result = Start-AutomationRunbookAndWait @target
    $result.Outcome.Returned | Should -Be 3
    @($uris) | Should -Be @($route,$nextPage)
  }

  It 'does not turn a stream read failure into failed remediation when warnings normally terminate' {
    $WarningPreference = 'Stop'
    $pages.Clear()
    $result = Start-AutomationRunbookAndWait @target
    $result.status | Should -Be Completed
    $result.Evidence | Should -Be Incomplete
    $result.Outcome | Should -BeNullOrEmpty
  }

  It 'keeps a preview separate from invocation counts' {
    $target.Parameters = @{WhatIf=$true}
    $observed.properties.parameters = @{WhatIf='true'}
    $pages[$route].value = @((New-Row $preview))
    $result = Start-AutomationRunbookAndWait @target
    $result.Mode | Should -BeExactly Preview
    $result.Outcome.Matched | Should -Be 3
    $result.Outcome.PSObject.Properties.Name | Should -Not -Contain 'Attempted'
  }

  It 'labels identical validation results with dispatch scope <Mode>' -ForEach @(
    @{Size=0;Mode='FullValidation'},@{Size=5;Mode='SampleValidation'}
  ) {
    Select-Validation
    $target.Parameters = @{SampleSize=$Size}
    $result = Start-AutomationRunbookAndWait @target
    $result.Mode | Should -BeExactly $Mode
    $result.Outcome.Checked | Should -Be 3
    $result.Outcome.Checked | Should -BeOfType [int]
    $result.Outcome.EnabledBypassAssociations | Should -Be 0
  }

  It 'rejects conflicting <_> before reading streams' -ForEach @(
    'flat status','start status','nested locator','create runbook','nested runbook','service change','service contradiction','array runbook',
    'array name','array service','foreign account','duplicate field','nested status type','empty job GUID'
  ) {
    switch ($_) {
      'start status' { $created.status='Stopped' }
      'nested locator' { $observed.properties.id=$jobPath.Replace($nameId,$service) }
      'flat status' { $observed.status='Failed' }
      'create runbook' { $created.runbook.name=$validate }
      'nested runbook' { $observed.runbook=@{name=$validate} }
      'service change' { $observed.properties.jobId=$sub }
      'service contradiction' { $created.properties=@{jobId=$sub} }
      'array runbook' { $observed.properties.runbook.name=@($enable) }
      'array name' { $created.name=@($nameId) }
      'array service' { $observed.properties.jobId=@($service) }
      'foreign account' { $observed.id=$jobPath.Replace('inert-account','other-account') }
      'duplicate field' { $script:rawJob='{"name":"'+$nameId+'","status":"Failed","status":"Completed"}' }
      'nested status type' { $observed.status='Completed'; $observed.properties.status=@('Completed') }
      'empty job GUID' { $created.jobId=[guid]::Empty.ToString() }
    }
    { Start-AutomationRunbookAndWait @target } | Should -Throw
    $uris.Count | Should -Be 0
  }

  It 'withholds attribution on <_> without relabeling completion' -ForEach @(
    'missing runbook','missing account path','mode mismatch','foreign selector','exception','invalid sample'
  ) {
    switch ($_) {
      'missing runbook' { $created.Remove('runbook'); $observed.properties.Remove('runbook') }
      'missing account path' { $created.Remove('id'); $observed.Remove('id') }
      'mode mismatch' { $observed.properties.parameters=@{WhatIf='true'} }
      'foreign selector' { $observed.properties.parameters=@{MailboxExchangeGuid='SyntheticPrivate'} }
      'exception' { $observed.exception='SyntheticPrivate' }
      'invalid sample' { Select-Validation; $target.Parameters=@{SampleSize='3.0'} }
    }
    $result = Start-AutomationRunbookAndWait @target
    $result.status | Should -Be Completed
    $result.Evidence | Should -Be Unavailable
    $result.Outcome | Should -BeNullOrEmpty
    $uris.Count | Should -Be 0
  }

  It 'never accepts sample failures larger than the selected inventory or on the wrong runbook' {
    $observed.properties.status='Failed'
    $observed.properties.exception=$failure
    { Start-AutomationRunbookAndWait @target } | Should -Throw "*finished with status 'Failed'."
    Select-Validation
    $target.Parameters=@{SampleSize=2}
    { Start-AutomationRunbookAndWait @target } | Should -Throw "*finished with status 'Failed'."
    $target.Parameters=@{SampleSize=3}
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*Sample validation*Missing expected AuditOwner entries*'
  }

  It 'does not unbox an array containing an allowed exception' {
    $observed.properties.status='Failed'
    $observed.exception=@('Connect-ExchangeOnline failed.')
    { Start-AutomationRunbookAndWait @target } | Should -Throw "*finished with status 'Failed'."
  }

  It 'withholds results for <_>' -ForEach @(
    'other job','other account','other host','encoded path','fragment','cycle','interrupted','malformed next',
    'two IDs','conflicting ID','unidentified duplicates','different kind','preview mismatch','sample exceeded',
    'failure and success','truncated','missing summary','foreign row','foreign nested row','truncation flag','conflicting row name','array summary',
    'array page','invalid JSON','no summary','warning only','unresolved completion','empty validation','row budget','page budget'
  ) {
    $scenario = $_
    $expectedCalls = switch ($scenario) { 'cycle' {2} 'interrupted' {2} 'page budget' {8} default {1} }
    $page = $pages[$route]
    switch ($scenario) {
      'other job' { $page.nextLink=$nextPage.Replace($nameId,$service) }
      'other account' { $page.nextLink=$nextPage.Replace('inert-account','other-account') }
      'other host' { $page.nextLink=$nextPage.Replace('management.azure.com','fixture.invalid') }
      'encoded path' { $page.nextLink=$nextPage.Replace('/streams','/%2e%2e/streams') }
      'fragment' { $page.nextLink=$nextPage+'#fragment' }
      'cycle' { $page.nextLink=$nextPage; $pages[$nextPage]=@{value=@();nextLink=$nextPage} }
      'interrupted' { $page.nextLink=$nextPage }
      'malformed next' { $page.nextLink=@($nextPage) }
      'two IDs' { $page.value+=New-Row $invocation 'stream-2' }
      'conflicting ID' { $page.value+=New-Row ($invocation.Replace('3','4')) }
      'unidentified duplicates' { $page.value=@(@{properties=$page.value[0].properties.Clone()})*2; $page.value[0].properties.Remove('jobStreamId') }
      'different kind' { $page.value+=New-Row $success 'other' }
      'preview mismatch' { $target.Parameters=@{WhatIf='true'} }
      'sample exceeded' { Select-Validation; $target.Parameters=@{SampleSize=2} }
      'failure and success' { $page.value+=New-Row $failure 'other' 'Error' }
      'truncated' { $page.value+=New-Row ($invocation.Substring(0,40)) 'other' }
      'missing summary' { $page.value[0].properties.Remove('summary') }
      'foreign nested row' { $page.value[0].properties.id=$page.value[0].id.Replace($nameId,$service) }
      'truncation flag' { $page.value[0].properties.isTruncated=$true }
      'foreign row' { $page.value[0].id=$page.value[0].id.Replace($nameId,$service) }
      'conflicting row name' { $page.value[0].name='different' }
      'array summary' { $page.value[0].properties.summary=@($invocation) }
      'array page' { $script:rawPage='[{"value":[]}]' }
      'invalid JSON' { $script:rawPage='SyntheticPrivate' }
      'no summary' { $page.value=@((New-Row 'SyntheticPrivate')) }
      'warning only' { $page.value=@((New-Row $invocation 'other' 'Warning')) }
      'unresolved completion' { $page.value[0].properties.summary=$invocation.Replace('returned=3, unresolved=0','returned=2, unresolved=1') }
      'empty validation' { Select-Validation; $page.value[0].properties.summary=$success.Replace('3','0') }
      'row budget' { $page.value=$page.value*2001 }
      'page budget' {
        $current=$page
        foreach ($i in 1..8) {
          $current.nextLink="$nextPage$i"
          $pages[$current.nextLink]=@{value=@()}
          $current=$pages[$current.nextLink]
        }
      }
    }
    $result = Start-AutomationRunbookAndWait @target
    $result.status | Should -Be Completed
    $result.Evidence | Should -BeIn @('Unavailable','Incomplete','Ambiguous')
    $result.Outcome | Should -BeNullOrEmpty
    $uris.Count | Should -Be $expectedCalls
  }
}


Describe 'Aggregate count invariants' {
  It 'rejects impossible or untyped invocation counts' {
    foreach ($bad in @(
      $invocation.Replace('matched=3','matched=2'),
      $invocation.Replace('returned=3','returned=4'),
      $invocation.Replace('returned=3','returned=2'),
      $invocation.Replace('unattempted=0','unattempted=1'),
      $invocation.Replace('returned=3, unresolved=0','returned=1, unresolved=2'),
      $invocation.Replace('3','2147483648'),
      $invocation.Replace('3','03'),
      $invocation.Replace('3','-1'),
      $invocation.Replace('3','3.0'),
      ($invocation+' SyntheticPrivate')
    )) {
      ConvertFrom-AuditJobSummary $bad | Should -BeNullOrEmpty
    }
    ConvertFrom-AuditJobSummary @($invocation) | Should -BeNullOrEmpty
    ConvertFrom-AuditJobSummary ($success.Replace('3','2147483648')) | Should -BeNullOrEmpty
  }

  It 'accepts overlapping mailbox categories and an independent bypass denominator' {
    $message = 'Advanced auditing validation failed for 2 user mailbox(es): Mailbox audit bypass enabled for 4 association(s); AuditEnabled=false for 2 user mailbox(es); Missing expected AuditAdmin entries for 2 user mailbox(es).'
    Get-AutomationRunbookDiagnostic $message | Should -BeExactly $message
  }

  It 'rejects duplicate, malformed, zero and out-of-range validation failures' {
    $category = 'Missing expected AuditOwner entries for 2 user mailbox(es)'
    foreach ($bad in @(
      $failure.Replace($category,"$category; $category"),
      $failure.Replace('2 user','4 user'),
      $failure.Replace('2 user','0 user'),
      $failure.Replace('3 user','9999999999 user'),
      $failure.Replace('AuditOwner','SyntheticPrivate'),
      $failure.Replace($category,'Mailbox audit bypass enabled for 1 association(s); Mailbox audit bypass enabled for 1 association(s)'),
      $failure.Replace($category,'Mailbox audit bypass enabled for 2147483648 association(s)')
    )) {
      Get-AutomationRunbookDiagnostic $bad | Should -BeNullOrEmpty
    }
  }
}

Describe 'Actual postprovision presentation in an isolated runspace' {
  It 'keeps all channels private with <Mode> evidence and retains the retention recap' -ForEach @(
    @{Mode='complete'},@{Mode='partial'},@{Mode='failed'},@{Mode='conflict'}
  ) {
    $ps = [powershell]::Create()
    try {
      $null = $ps.AddScript({
        param($Root,$Mode,$Invocation,$Validation,$Sub,$JobName,$ServiceId)
        . "$Root/hooks/Common.ps1"
        $WarningPreference='Continue'
        $VerbosePreference='Continue'
        $DebugPreference='Continue'
        $InformationPreference='Continue'
        $ProgressPreference='Continue'
        $script:AuditHookContext=$null
        $subscriptionId=$Sub
        $resourceGroupName='inert-rg'
        $automationAccountName='inert-account'
        $validateConfigurationRunbookName='Validate-AdvancedAuditingConfiguration'
        $hasOperationalAlertsOutput=$false
        $degradedConditions=@('SyntheticRetentionFollowUp')
        $accountId="/subscriptions/$Sub/resourceGroups/inert-rg/providers/Microsoft.Automation/automationAccounts/inert-account"
        function Start-Sleep {}
        function Assert-AuditAutomationWrite {}
        function az {
          $global:LASTEXITCODE=0
          Write-Warning 'SyntheticPrivateWarning'
          Write-Verbose 'SyntheticPrivateVerbose'
          Write-Debug 'SyntheticPrivateDebug'
          Write-Information 'SyntheticPrivateInformation'
          Write-Progress -Activity 'SyntheticPrivateProgress'
          $command=$args[0..2] -join ' '
          if ($command -eq 'automation runbook start') {
            $script:current=$args[[array]::IndexOf($args,'--name')+1]
          }
          $isMain=$script:current -eq 'Enable-AdvancedAuditing'
          $id=if ($isMain) { $JobName } else { '10000000-0000-4000-8000-000000000099' }
          $path="$accountId/jobs/$id"
          if ($command -eq 'rest --method GET') {
            if ($args[[array]::IndexOf($args,'--uri')+1] -cne "https://management.azure.com$path/streams?api-version=2023-11-01") {
              throw 'SyntheticPrivateUnexpectedRoute'
            }
            $text=if ($isMain) { $Invocation } else { $Validation }
            $page=@{value=@(
              @{properties=@{streamType='Warning';summary='SyntheticPrivateProvider private@example.invalid'}}
              @{id="$path/streams/one";properties=@{streamType='Output';summary=$text}}
            )}
            if ($Mode -eq 'partial') { $page.nextLink='https://fixture.invalid/SyntheticPrivateCursor' }
            if ($Mode -eq 'conflict') { $page.value+=@{id="$path/streams/one";properties=@{streamType='Output';summary=$text.Replace('3','4')}} }
            return ($page|ConvertTo-Json -Depth 8 -Compress)
          }
          if ($command -notin @('automation runbook start','automation job show')) {throw 'Unexpected command'}
          $job=@{id=$path;jobId=$ServiceId;runbook=@{name=$script:current};status='New';parameters=@{Other='SyntheticPrivateParameter'}}
          if ($command -eq 'automation job show') {
            $job.status='Completed'
            if ($Mode -eq 'failed' -and $isMain) {
              $job.status='Failed'
              $job.exception='SyntheticPrivateException'
            }
          }
          $job|ConvertTo-Json -Depth 6 -Compress
        }
        $source=Get-Content "$Root/hooks/postprovision.ps1" -Raw
        $dispatch=[scriptblock]::Create($source.Substring($source.IndexOf('$runbookFailures =')))
        try { & $dispatch } catch { "TERMINAL: $($_.Exception.Message)" }
      }).AddArgument((Split-Path $PSScriptRoot -Parent)).AddArgument($Mode).AddArgument($invocation).AddArgument($success).AddArgument($sub).AddArgument($nameId).AddArgument($service)
      $output = @($ps.Invoke())
      $messages = $output -join ' '
      foreach ($channel in 'Error','Warning','Information','Verbose','Debug','Progress') {
        $messages += ' ' + ($ps.Streams.$channel | Out-String -Width 4096)
      }
      $messages | Should -Not -Match 'SyntheticPrivate|private@example|fixture\.invalid|/subscriptions/'
      $messages | Should -Match 'SyntheticRetentionFollowUp'
      if ($Mode -eq 'failed') {
        $messages | Should -Match 'TERMINAL: Advanced auditing remediation failed.*Failed'
        $messages | Should -Match 'Full validation checked 3'
      }
      else {
        $messages | Should -Not -Match 'TERMINAL:'
        ([regex]::Matches($messages,'status: Completed')).Count | Should -Be 2
        if ($Mode -eq 'complete') {
          $messages | Should -Match 'matched=3, attempted=3, returned=3, unresolved=0, unattempted=0'
          $messages | Should -Match 'Full validation checked 3'
        }
        else {
          $messages | Should -Match 'Counts withheld'
          $messages | Should -Not -Match 'invocation summary|validation checked'
        }
      }
    }
    finally { $ps.Dispose() }
  }
}
