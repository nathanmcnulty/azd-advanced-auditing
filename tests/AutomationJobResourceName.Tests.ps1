BeforeAll {
  . (Join-Path $PSScriptRoot '../hooks/Common.ps1')
  function az { throw 'Unmocked Azure CLI is prohibited.' }
  $script:target = @{
    SubscriptionId = '10000000-0000-4000-8000-000000000001'
    ResourceGroupName = 'fixture-rg'
    AutomationAccountName = 'fixture-account'
    RunbookName = 'SyntheticRunbook'
  }
  $script:resourceName = '10000000-0000-4000-8000-000000000002'
  $script:providerGuid = '10000000-0000-4000-8000-000000000003'
  $script:accountPath = "/subscriptions/$($target.SubscriptionId)/resourceGroups/$($target.ResourceGroupName)/providers/Microsoft.Automation/automationAccounts/$($target.AutomationAccountName)/jobs"
}

Describe 'Manual Automation job resource addressing' {
  BeforeEach {
    $script:created = @{ id = "$accountPath/$resourceName"; name = $resourceName; jobId = $providerGuid; status = 'New' }
    $script:observed = @{ id = "$accountPath/$resourceName"; name = $resourceName; jobId = $providerGuid; status = 'Completed' }
    $script:streams = '{"value":[]}'
    $script:failCli = ''
    $script:commands = [Collections.Generic.List[string[]]]::new()
    Mock Start-Sleep {}
    Mock Assert-AuditAutomationWrite {}
    Mock az {
      Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
      $script:commands.Add([string[]]$args)
      if ($script:failCli -ceq ($args[0..1] -join ' ')) {
        Write-Error 'SyntheticPrivateStderr' -ErrorAction Continue
        Write-Warning 'SyntheticPrivateWarning'
        Write-Information 'SyntheticPrivateInfo' -InformationAction Continue
        Set-Variable -Name LASTEXITCODE -Value 1 -Scope Global
        return 'SyntheticPrivateInvalidJson'
      }
      switch ($args[0]) {
        'automation' {
          if ($args[1] -eq 'runbook') { return (ConvertTo-Json -InputObject $script:created -Compress) }
          return (ConvertTo-Json -InputObject $script:observed -Depth 5 -Compress)
        }
        'rest' { return $script:streams }
        default { throw 'Unexpected Azure CLI command.' }
      }
    }
  }

  It 'polls the resource name while retaining the distinct reported job GUID' {
    $job = Start-AutomationRunbookAndWait @target
    $job.jobId | Should -BeExactly $providerGuid
    $commands.Count | Should -Be 2
    $show = $commands[1]
    $show[0..2] -join ' ' | Should -BeExactly 'automation job show'
    $show[([array]::IndexOf($show, '--name') + 1)] | Should -BeExactly $resourceName
    Should -Invoke Assert-AuditAutomationWrite -Times 1 -Exactly
  }

  It 'uses the same verified resource locator to read failure streams' {
    $observed.status = 'Failed'
    { Start-AutomationRunbookAndWait @target } | Should -Throw "*$resourceName*Failed*"
    $commands.Count | Should -Be 3
    $rest = $commands[2]
    $rest[([array]::IndexOf($rest, '--uri') + 1)] |
      Should -BeExactly "https://management.azure.com$accountPath/$resourceName/streams?api-version=2023-11-01"
  }

  It 'accepts ARM-shaped status readbacks with the same exact locator' {
    $observed.Remove('status')
    $observed.properties = @{ status = 'Completed'; jobId = $providerGuid }
    (Start-AutomationRunbookAndWait @target).properties.jobId | Should -BeExactly $providerGuid
    $commands.Count | Should -Be 2
  }

  It 'supports the exact ARM resource ID when the CLI omits name' {
    $created.Remove('name')
    $job = Start-AutomationRunbookAndWait @target
    $job.name | Should -BeExactly $resourceName
  }

  It 'rejects an unverifiable or foreign create locator before a poll: <Kind>' -ForEach @(
    @{Kind='provider only'}
    @{Kind='foreign account'}
    @{Kind='conflicting child name'}
    @{Kind='array ID'}
    @{Kind='ignorable name character'}
    @{Kind='ignorable account character'}
  ) {
    switch ($Kind) {
      'provider only' { $created.Remove('id'); $created.Remove('name') }
      'foreign account' { $created.id = "$($accountPath.Replace('/fixture-account/', '/other-account/'))/$resourceName" }
      'conflicting child name' { $created.name = $providerGuid }
      'array ID' { $created.id = @($created.id) }
      'ignorable name character' { $created.name = "$([char]0x00ad)$resourceName" }
      'ignorable account character' { $created.id = $created.id.Replace('fixture-account', "fixture$([char]0x00ad)-account") }
    }
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*Automation job*'
    $commands.Count | Should -Be 1
  }

  It 'uses nested status when top-level status is <Kind>' -ForEach @(
    @{Kind='null';Value=$null}
    @{Kind='blank';Value=' '}
  ) {
    $observed.status = $Value
    $observed.properties = @{ status = 'Completed' }
    (Start-AutomationRunbookAndWait @target).properties.status | Should -BeExactly 'Completed'
    $commands.Count | Should -Be 2
  }

  It 'allows the exact nested proxy classification and aggregate counts while suppressing free text' {
    $observed.status = 'Failed'
    $observed.exception = 'SyntheticPrivateJobException'
    $observed.properties = @{ status = 'Failed'; exception = 'Set-Mailbox audit update failed (CmdletNeedsProxyException).' }
    $observed.runbook = @{name='Enable-AdvancedAuditing'}
    $target = $script:target.Clone()
    $target.RunbookName = 'Enable-AdvancedAuditing'
    $summary = 'Set-Mailbox invocation summary (matched=2, attempted=1, returned=0, unresolved=1, unattempted=1). Mailbox configuration was not verified.'
    $script:streams = @{value = @(
      @{properties = @{streamType = 'Output'; summary = $summary}}
      @{properties = @{streamType = 'Error'; summary = 'CmdletNeedsProxyException SyntheticPrivateStreamSummary'}}
      @{properties = @{streamType = 'Verbose'; summary = 'SyntheticPrivateStreamType'}}
      @{properties = @{streamType = 'Warning'; summary = 'SyntheticPrivateWarning'}}
    )} | ConvertTo-Json -Depth 8 -Compress

    $messages = @(& {
      try { Start-AutomationRunbookAndWait @target }
      catch { $_.Exception.Message }
    } *>&1) | Out-String
    $messages | Should -Match 'Failed.*Set-Mailbox audit update failed \(CmdletNeedsProxyException\)'
    $messages | Should -Match ([regex]::Escape($summary))
    $messages | Should -Match 'stream records read: 4'
    $messages | Should -Not -Match 'partial'
    $messages | Should -Not -Match 'SyntheticPrivate|Connect-ExchangeOnline failed'
    $commands.Count | Should -Be 3
  }

  It 'preserves fixed validation counts in the terminal failure' {
    $target = $script:target.Clone()
    $target.RunbookName = 'Validate-AdvancedAuditingConfiguration'
    $observed.runbook = @{name=$target.RunbookName}
    $observed.status = 'Failed'
    $observed.exception = 'Advanced auditing validation failed for 2 user mailbox(es): Missing expected AuditOwner entries for 1 user mailbox(es).'
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*Failed*Missing expected AuditOwner entries for 1 user mailbox(es).*'
  }

  It 'keeps a failed job terminal when stream data is malformed or uninspectable: <Kind>' -ForEach @(
    @{Kind='malformed'; Body='SyntheticPrivateInvalidJson'; Failure=''}
    @{Kind='CLI failure'; Body=''; Failure='rest --method'}
  ) {
    $observed.status = 'Failed'
    $observed.exception = @{ text='SyntheticPrivateJobException' }
    $script:streams = $Body
    $script:failCli = $Failure
    $messages = @(& {
      try { Start-AutomationRunbookAndWait @target }
      catch { $_.Exception.Message }
    } *>&1) | Out-String
    $messages | Should -Match 'Could not retrieve output streams'
    $messages | Should -Match "finished with status 'Failed'"
    $messages | Should -Not -Match 'SyntheticPrivate'
  }

  It 'suppresses CLI failure output for <Command>' -ForEach @(
    @{Command='automation runbook'; Message='Could not start the selected Automation runbook'}
    @{Command='automation job'; Message='Could not read Automation job'}
  ) {
    $script:failCli = $Command
    $messages = @(& {
      try { Start-AutomationRunbookAndWait @target }
      catch { $_.Exception.Message }
    } *>&1) | Out-String
    $messages | Should -Match $Message
    $messages | Should -Not -Match 'SyntheticPrivate'
  }

  It 'keeps the actual postprovision aggregate free of provider exception and stream text' {
    $source = Get-Content "$PSScriptRoot/../hooks/postprovision.ps1" -Raw
    $dispatch = [scriptblock]::Create($source.Substring($source.IndexOf('$runbookFailures =')))
    $subscriptionId = $target.SubscriptionId
    $resourceGroupName = $target.ResourceGroupName
    $automationAccountName = $target.AutomationAccountName
    $validateConfigurationRunbookName = 'SyntheticValidation'
    $hasOperationalAlertsOutput = $false
    $script:AuditHookContext = $null
    $observed.status = 'Failed'
    $observed.exception = 'SyntheticPrivateJobException'
    $degradedConditions = @('SyntheticRetentionUnavailable')
    $script:streams = '{"value":[{"properties":{"streamType":"Error","summary":"SyntheticPrivateSummary"}}],"nextLink":"https://fixture.invalid/SyntheticPrivateLink"}'
    $messages = @(& {
      try { & $dispatch }
      catch { $_.Exception.Message }
    } *>&1) | Out-String
    $messages | Should -Match 'Advanced auditing remediation failed.*Failed'
    $messages | Should -Match 'Advanced auditing validation failed.*Failed'
    $messages | Should -Not -Match 'SyntheticPrivate'
    $messages | Should -Match 'stream records read: 1 .*partial'
    $messages | Should -Match 'SyntheticRetentionUnavailable'
    $messages | Should -Not -Match 'bootstrap completed|fixture.invalid'
    $commands.Count | Should -Be 6
  }

  It 'rejects a non-scalar status readback without reading streams' {
    $observed.status = @('Completed')
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*status*not text*'
    $commands.Count | Should -Be 2
  }

  It 'rejects a lookalike Completed status before success' {
    $observed.status = "Comple$([char]0x00ad)ted"
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*status*invalid format*'
    $commands.Count | Should -Be 2
  }

  It 'rejects a properties array before accepting a nested Completed value' {
    $observed.Remove('status')
    $observed.properties = @(@{ status = 'Completed' })
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*properties must be an object*'
    $commands.Count | Should -Be 2
  }

  It 'rejects an array-shaped <Stage> response' -ForEach @(
    @{Stage='create'; Calls=1}
    @{Stage='readback'; Calls=2}
  ) {
    if ($Stage -eq 'create') {
      $script:created = @($script:created)
    }
    else {
      $script:observed = @($script:observed)
    }
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*must be a single object*'
    $commands.Count | Should -Be $Calls
  }

  It 'rejects a substituted status readback without reading its streams' {
    $observed.id = "$accountPath/$providerGuid"
    $observed.name = $providerGuid
    $observed.status = 'Failed'
    { Start-AutomationRunbookAndWait @target } | Should -Throw '*different job resource*'
    $commands.Count | Should -Be 2
  }
}
