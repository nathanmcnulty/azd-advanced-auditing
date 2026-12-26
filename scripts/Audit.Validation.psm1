#Requires -Version 7.6
Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot/vendor/Azd.DeploymentValidation/Azd.DeploymentValidation.psd1" -Force

function Assert-AuditValidationTarget {
    param($Target)
    try {
        foreach($name in @('subscriptionId','tenantId','principalId')){if(-not [guid]::TryParse([string]$Target.$name,[ref]([guid]::Empty))){throw 'Invalid'}}
        if($Target.account -notmatch '^[^\s@]+@[^\s@]+$' -or $Target.resourceGroup -notmatch '^[A-Za-z0-9_-]{1,90}$' -or $Target.automationAccount -notmatch '^[A-Za-z0-9_-]{3,50}$' -or $Target.alertsEnabled -isnot [bool]){throw 'Invalid'}
        if(@($Target.PSObject.Properties.Name|Where-Object{$_ -notin @('subscriptionId','tenantId','principalId','account','resourceGroup','automationAccount','alertsEnabled','workspaceId','actionGroupId')}).Count){throw 'Invalid'}
        if($Target.alertsEnabled){
            foreach($name in @('workspaceId','actionGroupId')){
                $suffix=if($name -eq 'workspaceId'){'Microsoft.OperationalInsights/workspaces'}else{'Microsoft.Insights/actionGroups'}
                $pattern='^/subscriptions/'+[regex]::Escape($Target.subscriptionId)+'/resourceGroups/[A-Za-z0-9_-]+/providers/'+[regex]::Escape($suffix)+'/[A-Za-z0-9_-]+$'
                if($Target.$name -notmatch $pattern){throw 'Invalid'}
            }
        }
    }catch{throw 'Invalid validation target; supply exact reviewed account, tenant, subscription, principal and resource IDs.'}
}

function Read-AuditArm {
    param($Target,[string]$Id,[string]$ApiVersion='2023-11-01',[switch]$JobScheduleList)
    if($Id -notmatch ('^/subscriptions/'+[regex]::Escape($Target.subscriptionId)+'/resourceGroups/[A-Za-z0-9_-]+/providers/[A-Za-z0-9./_-]+$')){throw 'ReadBindingFailed'}
    try{
        $text=& az rest --method GET --url "https://management.azure.com$($Id)?api-version=$ApiVersion" --subscription $Target.subscriptionId --output json --only-show-errors 2>$null 3>$null 4>$null 5>$null 6>$null
        if($LASTEXITCODE -ne 0){throw 'Unavailable'}
        $dto=($text -join "`n")|ConvertFrom-Json -NoEnumerate -DateKind String -Depth 64 -ErrorAction Stop
        if($dto -isnot [pscustomobject]){throw 'Invalid response'}
        if($JobScheduleList){
            $next=$dto.PSObject.Properties['nextLink']
            if($dto.value -isnot [array] -or ($next -and $null -ne $next.Value -and ($next.Value -isnot [string] -or $next.Value.Length -gt 0))){throw 'Incomplete list'}
            return $dto
        }
        if($dto.id -isnot [string] -or -not [string]::Equals($dto.id,$Id,[StringComparison]::OrdinalIgnoreCase)){throw 'WrongIdentity'}
        return $dto
    }catch{throw 'BoundReadUnavailable'}
}

function Assert-AuditSchedule {
    param($Target,[string]$AccountId)
    $schedule=(Read-AuditArm $Target "$AccountId/schedules/advanced-auditing-daily").properties
    if($schedule.isEnabled -isnot [bool] -or -not $schedule.isEnabled -or
       $schedule.frequency -isnot [string] -or $schedule.frequency -ne 'Day' -or
       $schedule.interval -isnot [long] -or $schedule.interval -ne 1){throw 'Inactive daily schedule'}

    # Never follow a provider-supplied URL or pick one of several ambiguous links.
    $links=Read-AuditArm $Target "$AccountId/jobSchedules" -JobScheduleList
    $dailyLinks=@($links.value | Where-Object { $_.properties.schedule.name -eq 'advanced-auditing-daily' })
    if($dailyLinks.Count -ne 1){throw 'Missing or ambiguous linkage'}
    $link=$dailyLinks[0]
    $guid=$link.properties.jobScheduleId
    if($guid -isnot [string] -or -not [guid]::TryParseExact($guid,'D',[ref]([guid]::Empty)) -or [guid]$guid -eq [guid]::Empty -or
       $link.name -isnot [string] -or -not [string]::Equals($link.name,$guid,[StringComparison]::OrdinalIgnoreCase) -or
       $link.id -isnot [string] -or -not [string]::Equals($link.id,"$AccountId/jobSchedules/$guid",[StringComparison]::OrdinalIgnoreCase) -or
       $link.properties.schedule.name -isnot [string] -or $link.properties.runbook.name -isnot [string] -or
       -not [string]::Equals($link.properties.runbook.name,'Enable-AdvancedAuditing',[StringComparison]::OrdinalIgnoreCase)){throw 'Wrong linkage'}
    $parameters=$link.properties.parameters
    if($parameters.OperationalAlertsEnabled -isnot [string] -or
       $parameters.OperationalAlertsEnabled -ine $Target.alertsEnabled.ToString()){throw 'Wrong monitoring mode'}
    if($Target.alertsEnabled -and ($parameters.ExpectedAutomationAccountId -isnot [string] -or
       -not [string]::Equals($parameters.ExpectedAutomationAccountId,$AccountId,[StringComparison]::OrdinalIgnoreCase))){throw 'Wrong signal target'}
}

function Assert-AuditActionGroup {
    param($Properties)
    if($Properties.enabled -isnot [bool] -or -not $Properties.enabled){throw 'Disabled action group'}
    foreach($type in @('emailReceivers','smsReceivers','voiceReceivers','azureAppPushReceivers','armRoleReceivers',
                       'webhookReceivers','azureFunctionReceivers','logicAppReceivers','eventHubReceivers',
                       'automationRunbookReceivers','itsmReceivers')){
        $receivers=$Properties.PSObject.Properties[$type]
        if(-not $receivers -or $receivers.Value -isnot [array]){continue}
        foreach($receiver in $receivers.Value){
            if($receiver -isnot [pscustomobject]){continue}
            $status=$receiver.PSObject.Properties['status']
            $enabled=$receiver.PSObject.Properties['enabled']
            if($enabled -and ($enabled.Value -isnot [bool] -or -not $enabled.Value)){continue}
            if($status -and ($status.Value -isnot [string] -or $status.Value -ine 'Enabled')){continue}
            if($status -or $enabled){return}
        }
    }
    throw 'No verified enabled receiver'
}

function Assert-AuditAlertRule {
    param($Target,[string]$AccountId,[string]$Rule)
    $id='/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Insights/scheduledQueryRules/{2}-{3}' -f $Target.subscriptionId,$Target.resourceGroup,$Target.automationAccount,$Rule
    $ruleProperties=(Read-AuditArm $Target $id '2023-12-01').properties
    $groups=$ruleProperties.actions.actionGroups
    $scopes=$ruleProperties.scopes
    if($ruleProperties.enabled -isnot [bool] -or -not $ruleProperties.enabled -or
       $scopes -isnot [array] -or $scopes.Count -ne 1 -or $scopes[0] -isnot [string] -or
       -not [string]::Equals($scopes[0],$Target.workspaceId,[StringComparison]::OrdinalIgnoreCase) -or
       $groups -isnot [array] -or $groups.Count -ne 1 -or $groups[0] -isnot [string] -or
       -not [string]::Equals($groups[0],$Target.actionGroupId,[StringComparison]::OrdinalIgnoreCase)){throw 'Wrong rule destinations'}

    $criteria=$ruleProperties.criteria.allOf
    if($criteria -isnot [array] -or $criteria.Count -ne 1){throw 'Unexpected rule criteria'}
    $condition=$criteria[0]
    $source=Get-Content -LiteralPath "$PSScriptRoot/../infra/queries/$Rule.kql" -Raw -ErrorAction Stop
    # Only the resource ID comparison in the deployed KQL is case insensitive.
    $expected=$source.ReplaceLineEndings().Trim().Replace('__AUTOMATION_ACCOUNT_ID__',$AccountId)
    if($condition.query -isnot [string]){throw 'Missing query'}
    $actual=$condition.query.ReplaceLineEndings().Trim().Replace($AccountId,$AccountId,[StringComparison]::OrdinalIgnoreCase)
    $dimensions=$condition.PSObject.Properties['dimensions']
    $mute=$ruleProperties.PSObject.Properties['muteActionsDuration']
    if(-not $actual.Equals($expected,[StringComparison]::Ordinal) -or
       ($dimensions -and ($dimensions.Value -isnot [array] -or $dimensions.Value.Count -ne 0)) -or
       ($mute -and $null -ne $mute.Value) -or
       $condition.timeAggregation -isnot [string] -or $condition.timeAggregation -cne 'Count' -or
       $condition.operator -isnot [string] -or $condition.operator -cne 'GreaterThan' -or
       ($condition.threshold -isnot [long] -and $condition.threshold -isnot [double]) -or $condition.threshold -ne 0 -or
       $condition.failingPeriods.numberOfEvaluationPeriods -isnot [long] -or $condition.failingPeriods.numberOfEvaluationPeriods -ne 1 -or
       $condition.failingPeriods.minFailingPeriodsToAlert -isnot [long] -or $condition.failingPeriods.minFailingPeriodsToAlert -ne 1 -or
       $ruleProperties.evaluationFrequency -isnot [string] -or $ruleProperties.evaluationFrequency -ne 'PT5M' -or
       $ruleProperties.windowSize -isnot [string] -or $ruleProperties.windowSize -ne 'PT30M' -or
       $ruleProperties.autoMitigate -isnot [bool] -or $ruleProperties.autoMitigate){throw 'Unexpected rule evaluation'}
}

function Invoke-AuditBoundProbe {
    param($Target,[string]$Probe)
    $accountId='/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Automation/automationAccounts/{2}' -f $Target.subscriptionId,$Target.resourceGroup,$Target.automationAccount
    if($Probe -eq 'context'){
        try{
            $text=& az account show --subscription $Target.subscriptionId --output json --only-show-errors 2>$null 3>$null 4>$null 5>$null 6>$null
            if($LASTEXITCODE -ne 0){throw 'Unavailable'}
            $account=($text -join "`n")|ConvertFrom-Json -DateKind String
            if($account.id -ine $Target.subscriptionId -or $account.tenantId -ine $Target.tenantId -or $account.user.name -ine $Target.account -or $account.user.type -ne 'user'){throw 'Mismatch'}
            return (New-AzdCheckOutcome -Status pass -Summary 'Exact selected cached user context matches.')
        }catch{return (New-AzdCheckOutcome -Status fail -Summary 'Selected cached account, tenant or subscription unavailable or mismatched; no setup reads authorized.')}
    }
    try{
        switch($Probe){
            'account' {
                $account=Read-AuditArm $Target $accountId '2024-10-23'
                if($account.identity.principalId -ine $Target.principalId -or $account.identity.tenantId -ine $Target.tenantId){throw 'Wrong identity'}
                return (New-AzdCheckOutcome -Status pass -Summary 'Exact Automation account and managed identity observed.')
            }
            'runbooks' {
                foreach($name in @('Enable-AdvancedAuditing','Validate-ExchangeManagedIdentity','Validate-AdvancedAuditingConfiguration')){
                    $runbook=Read-AuditArm $Target ($accountId+'/runbooks/'+$name) '2024-10-23'
                    if($runbook.properties.state -ne 'Published' -or $runbook.properties.runtimeEnvironment -ne 'PowerShell-76-AdvancedAuditing'){throw 'Incomplete metadata'}
                }
                return (New-AzdCheckOutcome -Status pass -Summary 'All three audit runbooks published and linked to PowerShell 7.6; no Exchange execution proved.')
            }
            'schedule' {
                Assert-AuditSchedule $Target $accountId
                return (New-AzdCheckOutcome -Status pass -Summary 'Enabled daily schedule linked to the remediation runbook with the selected monitoring mode. Execution unverified.')
            }
            'retention-setup' {
                $state=Read-AuditArm $Target ($accountId+'/variables/AuditRetentionSetupState')
                $raw=$state.properties.value
                if($raw -isnot [string] -or $raw.Length -gt 4096){throw 'Invalid state'}
                $decoded=$raw|ConvertFrom-Json -NoEnumerate -DateKind String
                if($decoded -isnot [string]){throw 'Invalid state'}
                $observation=$decoded|ConvertFrom-Json -NoEnumerate -DateKind String
                if($observation -isnot [pscustomobject] -or $observation.accountId -isnot [string] -or
                   -not [string]::Equals($observation.accountId,$accountId,[StringComparison]::OrdinalIgnoreCase) -or
                   $observation.kind -isnot [string] -or $observation.kind -cne 'advancedAuditing.retentionSetup' -or
                   $observation.schemaVersion -isnot [string] -or $observation.schemaVersion -cne '1.0' -or
                   $observation.observedAt -isnot [string] -or $observation.setupState -isnot [string] -or
                   $observation.setupState -cnotin @('setupVerified','setupUnavailable','setupFailed')){throw 'Invalid state'}
                $stamp=[DateTimeOffset]::Parse($observation.observedAt,[Globalization.CultureInfo]::InvariantCulture)
                $code=if($stamp -gt [DateTimeOffset]::UtcNow.AddMinutes(5)){'unknown'}elseif($stamp -lt [DateTimeOffset]::UtcNow.AddDays(-7)){'stale'}elseif($observation.setupState -eq 'setupVerified'){'bootstrapVerified'}else{'degraded'}
                return (New-AzdCheckOutcome -Status warning -Summary 'Bootstrap observation only; actual Purview retention requires separate authorized validation.' -Actual $code)
            }
            'operational-routing' {
                $null=Read-AuditArm $Target $Target.workspaceId '2023-09-01'
                $group=Read-AuditArm $Target $Target.actionGroupId '2023-01-01'
                Assert-AuditActionGroup $group.properties
                $diagnostic=Read-AuditArm $Target ($accountId+'/providers/Microsoft.Insights/diagnosticSettings/advanced-auditing-operational') '2021-05-01-preview'
                if($diagnostic.properties.workspaceId -isnot [string] -or -not [string]::Equals($diagnostic.properties.workspaceId,$Target.workspaceId,[StringComparison]::OrdinalIgnoreCase)){throw 'Wrong workspace'}
                foreach($category in @('JobLogs','JobStreams')){
                    $enabledLogs=@($diagnostic.properties.logs | Where-Object {
                        $_.category -is [string] -and $_.category -eq $category -and $_.enabled -is [bool] -and $_.enabled
                    })
                    if($enabledLogs.Count -ne 1){throw 'Missing category'}
                }
                foreach($rule in @('failed-jobs','retention-setup')){Assert-AuditAlertRule $Target $accountId $rule}
                return (New-AzdCheckOutcome -Status pass -Summary 'Log categories, workspace, both enabled rules and an enabled action-group receiver observed. Ingestion and delivery unverified.')
            }
            'operational-disabled' { return (New-AzdCheckOutcome -Status skipped -Summary 'Operational alerts disabled; no optional resource/destination read.') }
            'exchange-gates' { return (New-AzdCheckOutcome -Status warning -Summary 'Exchange connection, mailbox auditing/bypass, ingestion and actual Purview retention require separate authorized audit-specific validation. See AUD-002 and issue #1.') }
            default {throw 'Unknown probe'}
        }
    }catch{
        $status=if($Probe -eq 'account'){'fail'}else{'warning'}
        $summary=switch($Probe){
            'schedule' {'Could not verify the enabled daily schedule, unique remediation link and monitoring parameters.'}
            'operational-routing' {'Could not verify the diagnostic route, both enabled query rules and an enabled action-group receiver.'}
            default {'Bound metadata unavailable, incomplete or invalid. Readiness is not established. No raw provider details retained.'}
        }
        New-AzdCheckOutcome -Status $status -Summary $summary
    }
}

function New-AuditValidationDefinitions {
    param($Target)
    Assert-AuditValidationTarget $Target
    # Snapshot caller data; every action carries that same target. A separate
    # definition set cannot replace another set's target or cached-context gate.
    $boundTarget=$Target|ConvertTo-Json -Depth 16|ConvertFrom-Json -DateKind String
    $ownerModule=$ExecutionContext.SessionState.Module
    $specs=@(
        @{id='context';phase='context';depends=@()},
        @{id='account';phase='infrastructure';depends=@('audit.context')},
        @{id='runbooks';phase='infrastructure';depends=@('audit.account')},
        @{id='schedule';phase='infrastructure';depends=@('audit.account')}
    )
    if($boundTarget.alertsEnabled){
        $specs+=@(@{id='retention-setup';phase='configuration';depends=@('audit.account')},@{id='operational-routing';phase='infrastructure';depends=@('audit.account')})
    }else{$specs+=@{id='operational-disabled';phase='configuration';depends=@()}}
    $specs+=@{id='exchange-gates';phase='runtime';depends=@()}
    foreach($spec in $specs){
        $probeId=$spec.id
        # Closure retains immutable scalar target snapshot. Explicit module
        # dispatch preserves the native/provider trust boundary and test guards.
        $action={ & $ownerModule {param($bound,$probe) Invoke-AuditBoundProbe -Target $bound -Probe $probe} $boundTarget $probeId }.GetNewClosure()
        $effect=if($probeId -in @('operational-disabled','exchange-gates')){'none'}else{'readOnly'}
        New-AzdValidationCheckDefinition -Id ('audit.'+$probeId) -Phase $spec.phase -Title ('Audit '+$probeId) -Summary 'Bounded read-only observation; retain audit-specific acceptance separately.' -Action $action -DependsOn $spec.depends -SideEffect $effect
    }
}

function Invoke-AuditDeploymentValidation {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Target,[switch]$Plan)
    Assert-AuditValidationTarget $Target
    $Target=$Target|ConvertTo-Json -Depth 16|ConvertFrom-Json -DateKind String
    $started=[DateTimeOffset]::UtcNow
    $definitions=@(New-AuditValidationDefinitions $Target)
    $checks=@(Invoke-AzdValidationSet -Definitions $definitions -Plan:$Plan)
    New-AzdValidationReport -TemplateName 'azd-advanced-auditing' -TemplateVersion '1.0' -Mode $(if($Plan){'plan'}else{'verify'}) -StartedAt $started -Checks $checks -Environment @{tenantId=$Target.tenantId;subscriptionId=$Target.subscriptionId;resourceGroup=$Target.resourceGroup;metadata=@{automationAccount=$Target.automationAccount}} -NextSteps @('Run no remediation from this report. Preserve the separate supported-platform audit acceptance gate.')
}
Export-ModuleMember -Function Invoke-AuditDeploymentValidation
