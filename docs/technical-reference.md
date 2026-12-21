# Technical reference

## Components

`azd up` creates an Azure resource group, an Azure Automation account, a PowerShell 7.6 runtime with ExchangeOnlineManagement 3.10.1 or newer, a daily schedule, Automation variables, and three runbooks:

- `Enable-AdvancedAuditing`;
- `Validate-ExchangeManagedIdentity`;
- `Validate-AdvancedAuditingConfiguration`.

The post-provision hook resolves the initial `*.onmicrosoft.com` domain, enables unified audit ingestion when necessary, creates the `All Records - 1 Year` retention policy when absent and supported, grants `ExchangeManageAsApp`, creates the Exchange service-principal link, creates or repairs the limited `Mailbox Auditing` role and `Advanced Auditing Management` role group, publishes the runbooks, validates connectivity, runs remediation, and validates the final state.

The Bicep layer initially publishes placeholder runbook content so ARM can create schedule linkage deterministically. The hook replaces it with the reviewed local files immediately after provisioning.

## Permissions

The Azure/Exchange operator needs an Azure subscription where they can create Automation resources, Exchange authority to create the role, role group, service-principal link, and audit retention policy, and a Graph session with delegated consent for:

- `Application.Read.All`;
- `AppRoleAssignment.ReadWrite.All`;
- `Domain.Read.All`.

These delegated Graph permissions are a separate consent boundary. Security Administrator, Exchange Administrator, and Azure RBAC do not grant Graph consent. Route Microsoft Graph API consent for the deployment client to a **Global Administrator or Privileged Role Administrator**, then run the hook with a context that contains the scopes above. If that context is not available, Azure infrastructure may be created while publication, Exchange linking, remediation, or validation remains incomplete.

The runtime managed identity receives the limited Exchange authority required by the runbooks. Failed jobs print their available output streams and exception details before provisioning exits.

## Product coverage

| Area | Coverage |
| --- | --- |
| Unified audit ingestion | Verified and enabled tenant-wide when necessary |
| Audit retention | Creates and verifies an all-users, all-record-types, one-year custom policy when Security & Compliance authentication is available |
| Exchange mailbox actions | Configures the complete expected admin, delegate, and owner action sets on every user mailbox |
| Mailbox audit bypass | Validation fails and reports every bypass-enabled association |
| Other Microsoft 365 workloads | Covered by unified ingestion and the all-record-types retention policy; no equivalent per-mailbox action list is managed |
| Effective retention | Determined by Microsoft according to the license assigned to the user who generated each event |

## Deployment mechanics

The pre-provision hook derives the Automation account name from `AZURE_ENV_NAME` and verifies an existing account against the account ID, managed-identity principal ID, and template schedule association stored in the local azd ownership receipt. It reuses the verified jobSchedule GUID without deleting the live linkage before ARM deployment, so a failed redeployment leaves the previous schedule connected. A fresh account gets a new GUID, including after resource-group deletion. The pre-down hook removes the template-owned `CanNotDelete` lock.

An existing account without a receipt stops before deployment. For a legacy template account, an operator must inspect the live account and set `AUTOMATION_ADOPT_ACCOUNT_ID` and `AUTOMATION_ADOPT_PRINCIPAL_ID` to its exact IDs. If the template schedule `advanced-auditing-daily` is already linked to `Enable-AdvancedAuditing`, the operator must also set `AUTOMATION_ADOPT_JOB_SCHEDULE_ID` to that linkage's GUID. Unrelated schedules remain untouched; multiple matching links, a changed principal, a mismatched schedule/runbook, or an incomplete listing stop deployment for manual reconciliation. After ARM provisions the exact association, postprovision records `AUTOMATION_OWNED_ACCOUNT_ID`, `AUTOMATION_OWNED_PRINCIPAL_ID`, and `AUTOMATION_OWNED_JOB_SCHEDULE_ID` in the local azd environment. A later failed postprovision step can be retried only after all three receipt values were persisted. If receipt writing was interrupted, verify and reconcile the exact live account and linkage before retrying.

The main runbook is based on the public [Enable-AdvancedAuditing.ps1](https://github.com/nathanmcnulty/nathanmcnulty/blob/master/ExchangeOnline/Enable-AdvancedAuditing.ps1) and reads the Exchange organization from an Automation variable. Remediation and validation use aligned mailbox-action lists and report bypass associations.

`AttachmentAccess` is excluded from the configurable action lists. Microsoft
[documents this operation](https://learn.microsoft.com/purview/audit-mailboxes#mailbox-actions-for-user-mailboxes-and-shared-mailboxes)
as enabled by default and not configurable with the other mailbox actions.
Remediation does not pass it to `Set-Mailbox`, and configuration validation does
not require it in the returned `AuditAdmin`, `AuditDelegate`, or `AuditOwner`
properties. This does not verify that attachment-access events are generated,
ingested, or retained, and does not establish a fix for the historical
managed-identity `CmdletNeedsProxyException`.

Remediation and validation use `UpdateFolderPermissions` for all three sign-in
types. Microsoft groups folder-permission additions, modifications, and
removals under that operation. Remediation preserves existing mailbox audit
settings through additive updates. [Mailbox audit action reference](https://learn.microsoft.com/purview/audit-mailboxes#mailbox-actions-for-user-mailboxes-and-shared-mailboxes)

## Supported-platform retest

An older environment validated Azure deployment, schedule timing, domain lookup, URI interpolation, job-schedule linkage, and Exchange role-group handling. Its PowerShell 7.4 runtime with ExchangeOnlineManagement 3.10.1 successfully connected through managed identity but failed `Set-Mailbox` with `CmdletNeedsProxyException`.

Microsoft now documents that ExchangeOnlineManagement 3.10.0 and later require PowerShell 7.6. The old result is historical evidence, not a supported-platform determination. The template now uses PowerShell 7.6; [issue #1](https://github.com/nathanmcnulty/azd-advanced-auditing/issues/1) tracks the next authorized end-to-end retest.

A [historical PowerShell 7.6.6 operator read probe](operator-read-validation-20261018.md)
completed four Exchange reads for the lab operator. Both Purview connection
forms returned `UnAuthorized`, leaving retention unqueried. The managed-identity
retest remains open.

The supported write path uses the Automation account's managed identity with
Exchange Online PowerShell and the existing Exchange permissions. Microsoft
documents `Set-Mailbox` for changing mailbox audit actions. The public Exchange
Online Admin API's mailbox endpoint limits `Set-Mailbox` to Send on Behalf
delegation, so it cannot carry the audit parameters. The published
ExchangeOnlineManagement 3.11.1 release notes do not identify a fix for
`CmdletNeedsProxyException` on these audit updates. Existing changes exclude
the non-configurable `AttachmentAccess` action and distinguish a returned
write invocation from verified mailbox state. The
[single-mailbox selector](operations.md#single-mailbox-validation) provides a
bounded path for a future retest. A successful preview verifies selection only.
The selector checks explicitly bound inputs inside the runbook because Azure
Automation's supported input properties do not include PowerShell parameter
sets.

References:

- [Exchange Online PowerShell module requirements](https://learn.microsoft.com/powershell/exchange/exchange-online-powershell-v2)
- [Exchange Online managed identity connection](https://learn.microsoft.com/powershell/exchange/connect-exo-powershell-managed-identity)
- [ExchangeOnlineManagement 3.11.1 release notes](https://www.powershellgallery.com/packages/ExchangeOnlineManagement/3.11.1)
- [Filterable Exchange properties](https://learn.microsoft.com/powershell/exchange/filter-properties#exchangeguid)
- [Exchange Online Admin API mailbox parameters](https://learn.microsoft.com/exchange/reference/admin-api-endpoints-mailbox)
- [Azure Automation runbook runtimes](https://learn.microsoft.com/azure/automation/automation-runbook-types)
- [Azure Automation runbook input parameters](https://learn.microsoft.com/azure/automation/runbook-input-parameters)
- [Mailbox auditing](https://learn.microsoft.com/purview/audit-mailboxes)
- [Audit log retention policies](https://learn.microsoft.com/purview/audit-log-retention-policies)
