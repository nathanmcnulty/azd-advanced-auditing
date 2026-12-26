function global:az { throw 'Offline fixture forbids any native Azure CLI fallback.' }
foreach($name in @('Invoke-WebRequest','Invoke-RestMethod','Connect-ExchangeOnline','Connect-IPPSSession','Connect-MgGraph','Connect-AzAccount')){
    Set-Item ('Function:global:'+$name) -Value {throw 'Offline fixture forbids any HTTP/auth/Exchange provider fallback.'}
}
$global:automationVariableReads=0
$global:automationVariableState=$null
$global:automationVariableFailure=$false
function global:Get-AutomationVariable {
    param($Name,$ErrorAction)
    $global:automationVariableReads++
    if($Name -cne 'AuditRetentionSetupState'){throw 'Unexpected Automation variable name.'}
    if($global:automationVariableFailure){throw 'Fixture state record missing.'}
    return $global:automationVariableState
}
Import-Module "$PSScriptRoot/../scripts/Audit.Validation.psm1" -Force
BeforeAll {
    $root=Split-Path $PSScriptRoot -Parent
    . "$root/hooks/Common.ps1"
    . "$root/hooks/AuditOperationalState.ps1"
    function Set-AutomationVariableValue { param($SubscriptionId,$TenantId,$ResourceGroupName,$AutomationAccountName,$VariableName,$Value) throw 'Unexpected native variable write' }
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile("$root/runbooks/Enable-AdvancedAuditing.ps1",[ref]$tokens,[ref]$errors)
    $signalFunction=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-AuditRetentionSetupSignal'},$true)
    $writerFunction=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-AuditRetentionSetupSignal'},$true)
    if($null -eq $signalFunction -or $null -eq $writerFunction){throw 'Expected the bounded retention signal functions.'}
    . ([scriptblock]::Create($signalFunction.Extent.Text))
    . ([scriptblock]::Create($writerFunction.Extent.Text))
    $script:id='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/fixture-rg/providers/Microsoft.Automation/automationAccounts/fixture-audit'
    $script:now=[DateTimeOffset]'2026-10-10T00:00:00Z'
}
Describe 'Read-only deployment adapter' {
    InModuleScope Audit.Validation {
        BeforeAll {
            # Evaluate the real jobSchedule parameters with inert inputs in both
            # modes. The full compiled ARM expression is pinned in OperationalTemplate.
            $binary=$env:AUD_BICEP_PATH
            if(-not $binary){$binary=Join-Path $HOME $(if($IsWindows){'.azure/bin/bicep.exe'}else{'.azure/bin/bicep'})}
            $source=Get-Content "$PSScriptRoot/../infra/main.bicep" -Raw
            $map=[regex]::Match($source,'(?ms)^resource jobSchedule .*?^    parameters: (?<map>\{.*?^    \})').Groups['map'].Value
            if(-not $map){throw 'Missing production jobSchedule arguments'}
            $script:scheduleArgs=@{}
            $script:fixtureId='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/fixture-rg/providers/Microsoft.Automation/automationAccounts/fixture-audit'
            foreach($mode in @('true','false')){
                $path=Join-Path $TestDrive "schedule-$mode.bicepparam"
                @("using none","var operationalAlertsEnabled = $mode","var automationAccount = {id: '$script:fixtureId'}","param arguments = $map") |
                    Set-Content -LiteralPath $path
                $result=& $binary build-params $path --no-restore --stdout
                if($LASTEXITCODE){throw 'Could not evaluate production schedule arguments'}
                $compiled=($result -join "`n")|ConvertFrom-Json
                $params=$compiled.parametersJson|ConvertFrom-Json -AsHashtable
                $script:scheduleArgs[$mode]=$params.parameters.arguments.value
            }
            function Enable-FixtureAlerts {
                $script:t.alertsEnabled=$true
                $script:t|Add-Member workspaceId "/subscriptions/$($t.subscriptionId)/resourceGroups/monitor-rg/providers/Microsoft.OperationalInsights/workspaces/fixture-law"
                $script:t|Add-Member actionGroupId "/subscriptions/$($t.subscriptionId)/resourceGroups/monitor-rg/providers/Microsoft.Insights/actionGroups/fixture-group"
            }
        }
        BeforeEach {
            $script:extraParameters=@{}
            $script:receiverGroup=$null
            $script:t=[pscustomobject]@{subscriptionId='cccccccc-cccc-cccc-cccc-cccccccccccc';tenantId='bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';principalId='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';account='reader@example.invalid';resourceGroup='fixture-rg';automationAccount='fixture-audit';alertsEnabled=$false}
            $script:accountId=$script:fixtureId
            $script:drift='';$script:foreign=$false;$script:contextMismatch=''
            $script:urls=[Collections.Generic.List[string]]::new()
            $script:contextArguments=[Collections.Generic.List[object]]::new()
            Mock az {
                $global:LASTEXITCODE=0
                if($args[0] -eq 'account'){
                    $script:contextArguments.Add([string[]]$args)
                    if($args.Count -ne 7 -or $args[1] -cne 'show' -or $args[2] -cne '--subscription' -or $args[4] -cne '--output' -or $args[5] -cne 'json' -or $args[6] -cne '--only-show-errors'){throw 'Unexpected context selector arguments'}
                    $context=@{id=[string]$args[3];tenantId=$t.tenantId;user=@{name=$t.account;type='user'}}
                    switch($script:contextMismatch){
                        'array subscription' {$context.id=@($context.id)}
                        'array user' {$context.user.name=@($t.account)}
                        'subscription' {$context.id='dddddddd-dddd-dddd-dddd-dddddddddddd'}
                        'tenant' {$context.tenantId='dddddddd-dddd-dddd-dddd-dddddddddddd'}
                        'user' {$context.user.name='foreign@example.invalid'}
                        'type' {$context.user.type='servicePrincipal'}
                    }
                    return ($context|ConvertTo-Json -Compress)
                }
                if($args[0] -ne 'rest' -or $args[2] -cne 'GET' -or $args -notcontains '--subscription'){throw 'Unexpected write/native command'}
                $url=[string]$args[4];$id=$url.Replace('https://management.azure.com','').Split('?')[0]
                $script:urls.Add($url)
                $dto=@{id=$id;properties=@{state='Published';runtimeEnvironment='PowerShell-76-AdvancedAuditing';frequency='Day';interval=1;isEnabled=$true};identity=@{principalId=$t.principalId;tenantId=$t.tenantId}}
                if($script:drift -eq 'array principal'){$dto.identity.principalId=@($t.principalId)}
                if($script:drift -eq 'array tenant'){$dto.identity.tenantId=@($t.tenantId)}
                if($id -like '*/schedules/*' -and $script:drift -eq 'disabled'){$dto.properties.isEnabled=$false}
                if($id -like '*/jobSchedules'){
                    $guid='eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee'
                    $link=@{id="$id/$guid";name=$guid;properties=@{
                        jobScheduleId=$guid;schedule=@{name='advanced-auditing-daily'};runbook=@{name='Enable-AdvancedAuditing'}
                        parameters=@{} + $script:scheduleArgs[$t.alertsEnabled.ToString().ToLowerInvariant()]
                    }}
                    $link.properties.parameters += $script:extraParameters
                    $dto=@{value=@($link)}
                    switch($script:drift){
                        'array parameters' {$link.properties.parameters=@($link.properties.parameters)}
                        'boolean mode' {$link.properties.parameters.OperationalAlertsEnabled=$false}
                        'missing mode' {$link.properties.parameters.Remove('OperationalAlertsEnabled')}
                        'unlinked' {$dto.value=@()}
                        'ambiguous' {$dto.value+=@($link)}
                        'foreign link' {$link.id=$link.id.Replace('fixture-audit','other-account')}
                        'inconsistent name' {$link.name='other'}
                        'wrong runbook' {$link.properties.runbook.name='other'}
                        'wrong mode' {$link.properties.parameters.OperationalAlertsEnabled='true'}
                        'partial' {$dto.nextLink='https://fixture.invalid/SECRET-SENTINEL'}
                        'wrong signal target' {$link.properties.parameters.ExpectedAutomationAccountId='other'}
                    }
                }
                if($id -like '*/actionGroups/*'){
                    Write-Warning 'SECRET-SENTINEL'
                    $dto.properties=@{enabled=$true;emailReceivers=@(@{status='Enabled';emailAddress='private@fixture.invalid'})}
                    switch($script:drift){
                        'marker only' {$dto.properties.emailReceivers=@(@{status='Enabled'})}
                        'boolean only' {$dto.properties.emailReceivers=@(@{enabled=$true})}
                        'blank email' {$dto.properties.emailReceivers[0].emailAddress='  '}
                        'array email' {$dto.properties.emailReceivers[0].emailAddress=@('private@fixture.invalid')}
                        'invalid email' {$dto.properties.emailReceivers[0].emailAddress='SECRET-SENTINEL'}
                        'disabled group' {$dto.properties.enabled=$false}
                        'empty group' {$dto.properties.emailReceivers=@()}
                        'conflicting receiver' {$dto.properties.emailReceivers[0].enabled=$false}
                        'disabled receiver' {$dto.properties.emailReceivers[0].status='Disabled'}
                        'unknown receiver' {$dto.properties.emailReceivers[0].Remove('status')}
                    }
                    if($script:receiverGroup){$dto.properties=$script:receiverGroup}
                }
                if($id -like '*/scheduledQueryRules/*'){
                    $rule=$id.Split('/')[-1].Substring('fixture-audit-'.Length)
                    $query=(Get-Content "$PSScriptRoot/../infra/queries/$rule.kql" -Raw).Replace('__AUTOMATION_ACCOUNT_ID__',$script:accountId.ToLowerInvariant())
                    $criterion=@{query=$query;operator='GreaterThan';timeAggregation='Count';threshold=0;failingPeriods=@{numberOfEvaluationPeriods=1;minFailingPeriodsToAlert=1}}
                    $dto.properties=@{enabled=$true;scopes=@($t.workspaceId);actions=@{actionGroups=@($t.actionGroupId)}
                        criteria=@{allOf=@($criterion)};evaluationFrequency='PT5M';windowSize='PT30M';autoMitigate=$false}
                    if($rule -eq 'failed-jobs' -and $script:drift -eq 'disabled first rule'){$dto.properties.enabled=$false}
                    if($rule -eq 'retention-setup'){
                        switch($script:drift){
                            'missing rule' {throw 'SECRET-SENTINEL'}
                            'foreign rule' {$dto.id='SECRET-SENTINEL'}
                            'disabled rule' {$dto.properties.enabled=$false}
                            'wrong workspace' {$dto.properties.scopes=@('other')}
                            'wrong group' {$dto.properties.actions.actionGroups=@('other')}
                            'extra group' {$dto.properties.actions.actionGroups+=@('other')}
                            'wrong query' {$criterion.query=$query.Replace('fixture-audit','other')}
                            'muted' {$dto.properties.muteActionsDuration='PT1H'}
                            'filtered' {$criterion.dimensions=@(@{name='other'})}
                            'wrong threshold' {$criterion.threshold=1}
                        }
                    }
                }
                if($script:foreign){$dto.id='/subscriptions/foreign/resourceGroups/secret/providers/secret';$dto.raw='SECRET-SENTINEL'}
                if($id -like '*/variables/AuditRetentionSetupState'){
                    $stateId=if($script:drift -eq 'foreign observation'){'SECRET-SENTINEL'}else{$script:accountId}
                    $observation=@{kind='advancedAuditing.retentionSetup';schemaVersion='1.0';accountId=$stateId;observedAt=[DateTimeOffset]::UtcNow.ToString('o');setupState='setupUnavailable'}|ConvertTo-Json -Compress
                    $dto.properties.value=ConvertTo-Json -InputObject $observation -Compress
                }
                if($id -like '*/diagnosticSettings/*'){$dto.properties.workspaceId=$script:t.workspaceId;$dto.properties.logs=@(@{category='JobLogs';enabled=$true},@{category='JobStreams';enabled=$true})}
                return ($dto|ConvertTo-Json -Depth 10 -Compress)
            }
        }
        It 'plans with zero native dispatch and real standard report schema' {
            $r=Invoke-AuditDeploymentValidation -Target $t -Plan
            Should -Invoke az -Times 0
            @($r.checks|Where-Object status -eq 'planned').Count|Should -Be 6
            ($r|ConvertTo-Json -Depth 64)|Test-Json -SchemaFile "$PSScriptRoot/../scripts/vendor/Azd.DeploymentValidation/deployment-validation.schema.json"|Should -BeTrue
        }
        It 'checks actual wire DTOs while preserving Exchange/Purview as a separate warning gate' {
            $r=Invoke-AuditDeploymentValidation -Target $t
            @($r.checks|Where-Object status -eq 'pass').Count|Should -Be 4
            ($r.checks|Where-Object id -eq 'audit.exchange-gates').status|Should -Be 'warning'
            ($r.checks|Where-Object id -eq 'audit.operational-disabled').status|Should -Be 'skipped'
            Should -Invoke az -Times 7 -Exactly
            @($urls|Where-Object {$_ -match '/variables/|/workspaces/|/actionGroups/|/scheduledQueryRules/|/diagnosticSettings/'}).Count|Should -Be 0
        }
        It 'withholds schedule readiness for <_>' -ForEach @('disabled','unlinked','ambiguous','foreign link','inconsistent name','wrong runbook','wrong mode','partial','wrong signal target','array parameters','boolean mode','missing mode') {
            $script:drift=$_
            if($_ -eq 'wrong signal target'){
                Enable-FixtureAlerts
            }
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.schedule').status|Should -Be 'warning'
            ($urls -join ' ')|Should -Not -Match 'fixture.invalid'
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL'
        }
        It 'rejects <Key> outside the compiled schedule parameters in both modes' -ForEach @(
            @{Key='WhatIf';Value='true'}
            @{Key='SingleMailbox';Value='true'}
            @{Key='SingleMailbox';Value='false'}
            @{Key='MailboxExchangeGuid';Value=''}
            @{Key='Organization';Value='SECRET-SENTINEL'}
            @{Key='Unexpected';Value=$null}
        ) {
            $script:extraParameters[$Key]=$Value
            foreach($mode in @($false,$true)){
                if($mode){Enable-FixtureAlerts}
                $r=Invoke-AuditDeploymentValidation -Target $t
                ($r.checks|Where-Object id -eq 'audit.schedule').status|Should -Be 'warning'
                ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL'
            }
        }
        It 'requires exact template arguments even if an extra account binding matches when disabled' {
            $script:extraParameters.ExpectedAutomationAccountId=$script:accountId
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.schedule').status|Should -Be 'warning'
        }
        It 'halts dependent reads on <_>' -ForEach @('array principal','array tenant') {
            $script:drift=$_
            Enable-FixtureAlerts
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.account').status|Should -Be 'fail'
            Should -Invoke az -Times 2 -Exactly
        }
        It 'rejects an array-valued target <_> before dispatch' -ForEach @('principalId','tenantId','subscriptionId','account','workspaceId') {
            Enable-FixtureAlerts
            $script:t.$_=@($t.$_)
            {Invoke-AuditDeploymentValidation -Target $t}|Should -Throw 'Invalid validation target*'
            Should -Invoke az -Times 0 -Exactly
        }
        It 'passes the exact selected subscription in the actual context argv' {
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.context').status|Should -Be 'pass'
            $script:contextArguments.Count|Should -Be 1
            ($script:contextArguments[0] -join '|')|Should -BeExactly "account|show|--subscription|$($t.subscriptionId)|--output|json|--only-show-errors"
        }
        It 'stops all ARM reads on wrong returned <Field>' -ForEach @(
            @{Field='array subscription'},@{Field='array user'},@{Field='subscription'},@{Field='tenant'},@{Field='user'},@{Field='type'}
        ) {
            $script:contextMismatch=$Field
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.context').status|Should -Be 'fail'
            Should -Invoke az -Times 1 -Exactly
            $script:contextArguments.Count|Should -Be 1
            $script:urls.Count|Should -Be 0
            Should -Invoke az -Times 0 -Exactly -ParameterFilter {$args[0] -eq 'rest'}
        }
        It 'rejects foreign resource response identity and never copies raw provider values' {
            $script:foreign=$true
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL|subscriptions/foreign'
            ($r.checks|Where-Object id -eq 'audit.account').status|Should -Be 'fail'
        }
        It 'sanitizes CLI exceptions and never attempts authentication' {
            Mock az {throw 'SECRET-SENTINEL Bearer fixture https://secret.invalid/?sig=fixture'}
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL|secret.invalid|Bearer fixture'
            Should -Invoke az -Times 1 -Exactly
        }
        It 'rejects path injection and foreign subscription destinations before CLI dispatch' {
            $t.automationAccount='../secret'
            {Invoke-AuditDeploymentValidation -Target $t}|Should -Throw 'Invalid validation target*'
            Should -Invoke az -Times 0
        }
        It 'reads optional bound destinations and literal-encoded bootstrap state without claiming effective retention' {
            Enable-FixtureAlerts
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.retention-setup').actual|Should -Be 'degraded'
            ($r.checks|Where-Object id -eq 'audit.retention-setup').status|Should -Be 'warning'
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'pass'
            ($r.checks|Where-Object id -eq 'audit.schedule').status|Should -Be 'pass'
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL|private@fixture|AzureDiagnostics'
            Should -Invoke az -Times 13 -Exactly
        }
        It 'requires a usable <Type> destination and withholds receiver details' -ForEach @(
            @{Type='emailReceivers';Data=@{status='Enabled';emailAddress='private@fixture.invalid'}}
            @{Type='smsReceivers';Data=@{status='Enabled';countryCode='1';phoneNumber='2025550100'}}
            @{Type='voiceReceivers';Data=@{countryCode='1';phoneNumber='2025550100'}}
            @{Type='azureAppPushReceivers';Data=@{emailAddress='private@fixture.invalid'}}
            @{Type='webhookReceivers';Data=@{serviceUri='https://fixture.invalid/PRIVATE'}}
            @{Type='armRoleReceivers';Data=@{roleId='12345678-1234-1234-1234-123456789abc'}}
            @{Type='logicAppReceivers';Data=@{
                resourceId='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/test/providers/Microsoft.Logic/workflows/PRIVATE'
                callbackUrl='https://fixture.invalid/PRIVATE'
            }}
            @{Type='azureFunctionReceivers';Data=@{
                functionAppResourceId='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/test/providers/Microsoft.Web/sites/PRIVATE'
                functionName='PRIVATE';httpTriggerUrl='https://fixture.invalid/PRIVATE'
            }}
            @{Type='automationRunbookReceivers';Data=@{
                automationAccountId='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/test/providers/Microsoft.Automation/automationAccounts/PRIVATE'
                webhookResourceId='/subscriptions/cccccccc-cccc-cccc-cccc-cccccccccccc/resourceGroups/test/providers/Microsoft.Automation/automationAccounts/PRIVATE/webhooks/hook'
                runbookName='PRIVATE';isGlobalRunbook=$false
            }}
            @{Type='eventHubReceivers';Data=@{
                subscriptionId='12345678-1234-1234-1234-123456789abc';eventHubNameSpace='PRIVATE';eventHubName='PRIVATE'
            }}
            @{Type='itsmReceivers';Data=@{workspaceId='PRIVATE';connectionId='PRIVATE';ticketConfiguration='{}';region='westus'}}
        ) {
            Enable-FixtureAlerts
            $receiver=$Data.Clone()
            $receiver.name='PRIVATE'
            $script:receiverGroup=@{enabled=$true}
            $script:receiverGroup[$Type]=@(@{status='Disabled'},$receiver)
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'pass'
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'PRIVATE|fixture.invalid|2025550100|12345678-1234'
            Should -Invoke az -Times 13 -Exactly

            # A display name and status alone never establish a destination.
            $script:receiverGroup[$Type]=@(@{name='PRIVATE';status='Enabled';enabled=$true})
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'warning'
            $receiver.status='Disabled'
            $script:receiverGroup[$Type]=@($receiver)
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'warning'
        }
        It 'rejects incomplete and malformed receiver data for <Type>' -ForEach @(
            @{Type='smsReceivers';Data=@{countryCode='1';phoneNumber='2025550100'}}
            @{Type='smsReceivers';Data=@{status='Enabled';phoneNumber='2025550100'}}
            @{Type='webhookReceivers';Data=@{serviceUri='not a URL'}}
            @{Type='armRoleReceivers';Data=@{roleId='not a GUID'}}
            @{Type='azureAppPushReceivers';Data=@{emailAddress='private@fixture.invalid';enabled=$false}}
            @{Type='unknownReceivers';Data=@{status='Enabled';emailAddress='private@fixture.invalid'}}
        ) {
            $group=@{enabled=$true}
            $group[$Type]=@($Data)
            $properties=$group|ConvertTo-Json -Depth 10|ConvertFrom-Json
            {Assert-AuditActionGroup $properties}|Should -Throw 'No verified enabled receiver'
        }
        It 'withholds routing readiness for <_>' -ForEach @(
            'marker only','boolean only','blank email','array email','invalid email',
            'disabled group','empty group','conflicting receiver','disabled receiver','unknown receiver','disabled first rule','missing rule',
            'foreign rule','disabled rule','wrong workspace','wrong group','extra group','wrong query','muted','filtered','wrong threshold'
        ) {
            $script:drift=$_
            Enable-FixtureAlerts
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'warning'
            ($r.checks|Where-Object id -eq 'audit.retention-setup').actual|Should -Be 'degraded'
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL|private@fixture|AzureDiagnostics'
        }
        It 'withholds a foreign retention observation independently of valid routing' {
            $script:drift='foreign observation'
            Enable-FixtureAlerts
            $r=Invoke-AuditDeploymentValidation -Target $t
            ($r.checks|Where-Object id -eq 'audit.operational-routing').status|Should -Be 'pass'
            ($r.checks|Where-Object id -eq 'audit.retention-setup').actual|Should -BeNullOrEmpty
            ($r|ConvertTo-Json -Depth 64)|Should -Not -Match 'SECRET-SENTINEL'
        }
        It 'retains each target snapshot when another definitions set and caller mutation occur later' {
            $firstSubscription=$t.subscriptionId
            $first=@(New-AuditValidationDefinitions $t)
            $t.resourceGroup='later-rg'
            $t.subscriptionId='dddddddd-dddd-dddd-dddd-dddddddddddd'
            $secondSubscription=$t.subscriptionId
            $second=@(New-AuditValidationDefinitions $t)
            $firstResult=Invoke-AzdValidationSet -Definitions $first
            ($firstResult|Where-Object id -eq 'audit.context').status|Should -Be 'pass'
            $script:contextArguments[0][3]|Should -BeExactly $firstSubscription
            $script:urls.Count|Should -BeGreaterThan 0
            @($script:urls|Where-Object{$_ -notlike "*/subscriptions/$firstSubscription/*"}).Count|Should -Be 0
            @($script:urls|Where-Object{$_ -notlike '*resourceGroups/fixture-rg/*'}).Count|Should -Be 0
            $script:urls.Clear()
            $secondResult=Invoke-AzdValidationSet -Definitions $second
            ($secondResult|Where-Object id -eq 'audit.context').status|Should -Be 'pass'
            $script:contextArguments[1][3]|Should -BeExactly $secondSubscription
            $script:urls.Count|Should -BeGreaterThan 0
            @($script:urls|Where-Object{$_ -notlike "*/subscriptions/$secondSubscription/*"}).Count|Should -Be 0
            @($script:urls|Where-Object{$_ -notlike '*resourceGroups/later-rg/*'}).Count|Should -Be 0
        }
    }
}
Describe 'Durable bounded bootstrap evidence' {
    It 'projects <SetupState> to <Expected> without asserting actual retention' -ForEach @(
        @{SetupState='setupVerified';Expected='bootstrapVerified'},@{SetupState='setupUnavailable';Expected='degraded'},@{SetupState='setupFailed';Expected='degraded'}
    ) {
        $raw=New-AuditRetentionSetupState -SetupState $SetupState -AccountId $id -ObservedAt $now
        $signal=ConvertTo-AuditRetentionSetupSignal -RawState $raw -ExpectedAccountId $id -Now $now|ConvertFrom-Json
        $signal.status|Should -Be $Expected
        $signal.evidenceScope|Should -Be 'bootstrapOnly'
        $signal.PSObject.Properties.Name|Should -Not -Contain 'accountId'
        ($signal|ConvertTo-Json -Compress)|Should -Not -Match ([regex]::Escape($id))
    }
    It 'classifies a foreign healthy record as unknown without publishing its account ID' {
        $foreign=$id.Replace('fixture-audit','foreign-audit')
        $raw=New-AuditRetentionSetupState -SetupState setupVerified -AccountId $foreign -ObservedAt $now
        $signal=ConvertTo-AuditRetentionSetupSignal -RawState $raw -ExpectedAccountId $id -Now $now|ConvertFrom-Json -DateKind String
        $signal.PSObject.Properties.Name|Should -Not -Contain 'accountId'
        ($signal|ConvertTo-Json -Compress)|Should -Not -Match ([regex]::Escape($foreign))
        $signal.evidenceScope|Should -Be 'bootstrapOnly'
        $signal.status|Should -Be 'unknown'
        $signal.observedAt|Should -BeNullOrEmpty
    }
    It 'distinguishes stale bootstrap from current degradation' {
        $raw=New-AuditRetentionSetupState -SetupState setupVerified -AccountId $id -ObservedAt $now.AddDays(-8)
        (ConvertTo-AuditRetentionSetupSignal -RawState $raw -ExpectedAccountId $id -Now $now|ConvertFrom-Json).status|Should -Be 'stale'
    }
    It 'treats missing malformed foreign future or arbitrary secret state as unknown' {
        foreach($raw in @($null,'bad SECRET-SENTINEL','{}',(New-AuditRetentionSetupState -SetupState setupVerified -AccountId $id -ObservedAt $now.AddHours(1)),('{"kind":"SECRET-SENTINEL","secret":"Bearer fixture"}'))){
            $signal=ConvertTo-AuditRetentionSetupSignal -RawState $raw -ExpectedAccountId $id -Now $now
            ($signal|ConvertFrom-Json).status|Should -Be 'unknown'
            ($signal|ConvertFrom-Json).PSObject.Properties.Name|Should -Not -Contain 'accountId'
            $signal|Should -Not -Match 'SECRET-SENTINEL|Bearer fixture'
        }
    }
    It 'makes disabled state persistence a zero-write operation' {
        function Set-AutomationVariableValue {throw 'Unexpected write'}
        {Save-AuditRetentionSetupState -Enabled $false -SetupState setupUnavailable}|Should -Not -Throw
    }
    It 'persists only bounded scalar state to the exact owned variable' {
        Mock Set-AutomationVariableValue {}
        Save-AuditRetentionSetupState -Enabled $true -SetupState setupUnavailable -SubscriptionId 'cccccccc-cccc-cccc-cccc-cccccccccccc' -TenantId 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' -ResourceGroupName fixture-rg -AutomationAccountName fixture-audit
        Should -Invoke Set-AutomationVariableValue -Times 1 -Exactly -ParameterFilter {$VariableName -eq 'AuditRetentionSetupState' -and ($Value|ConvertFrom-Json).accountId -eq $script:id -and ($Value|ConvertFrom-Json).setupState -eq 'setupUnavailable'}
    }
}

Describe 'Explicit retention telemetry gate' {
    BeforeEach {
        $global:automationVariableReads=0
        $global:automationVariableState=[ordered]@{kind='advancedAuditing.retentionSetup';schemaVersion='1.0';accountId=$script:id;observedAt=[DateTimeOffset]::UtcNow.ToString('o');setupState='setupVerified'}|ConvertTo-Json -Compress
        $global:automationVariableFailure=$false
    }
    It 'does not read or emit a valid state during an enabled WhatIf preview' {
        $signals=@(Write-AuditRetentionSetupSignal -OperationalAlertsEnabled $true -WhatIf)
        $global:automationVariableReads|Should -Be 0
        $signals.Count|Should -Be 0
    }
    It 'does not read or emit state when monitoring is disabled by the default' {
        $signals=@(Write-AuditRetentionSetupSignal)
        $global:automationVariableReads|Should -Be 0
        $signals.Count|Should -Be 0
    }
    It 'reads and emits one bounded status only for an explicitly enabled normal run' {
        $signals=@(Write-AuditRetentionSetupSignal -OperationalAlertsEnabled $true -ExpectedAccountId $script:id)
        $global:automationVariableReads|Should -Be 1
        $signals.Count|Should -Be 1
        $signal=$signals[0]|ConvertFrom-Json
        $signal.status|Should -Be 'bootstrapVerified'
        $signal.evidenceScope|Should -Be 'bootstrapOnly'
        $signal.PSObject.Properties.Name|Should -Not -Contain 'accountId'
        $signals[0]|Should -Not -Match '/subscriptions/'
    }
    It 'emits one unknown for an absent or foreign binding without disclosing either account' {
        foreach($expected in @('', $script:id.Replace('fixture-audit','other'))){
            $signals=@(Write-AuditRetentionSetupSignal -OperationalAlertsEnabled $true -ExpectedAccountId $expected)
            $signals.Count|Should -Be 1
            ($signals[0]|ConvertFrom-Json).status|Should -Be 'unknown'
            $signals[0]|Should -Not -Match '/subscriptions/|fixture-audit|other'
        }
    }
    It 'emits unknown when monitoring is enabled but the state record cannot be read' {
        $global:automationVariableFailure=$true
        $signals=@(Write-AuditRetentionSetupSignal -OperationalAlertsEnabled $true -ExpectedAccountId $script:id)
        $global:automationVariableReads|Should -Be 1
        ($signals[0]|ConvertFrom-Json).status|Should -Be 'unknown'
    }
}

AfterAll {
    foreach($name in @('az','Invoke-WebRequest','Invoke-RestMethod','Connect-ExchangeOnline','Connect-IPPSSession','Connect-MgGraph','Connect-AzAccount')){Remove-Item ('Function:global:'+$name) -ErrorAction SilentlyContinue}
    Remove-Item Function:global:Get-AutomationVariable -ErrorAction SilentlyContinue
    Remove-Variable automationVariableReads,automationVariableState,automationVariableFailure -Scope Global -ErrorAction SilentlyContinue
}
