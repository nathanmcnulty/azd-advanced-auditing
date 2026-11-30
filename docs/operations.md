# Operations

## Verification

Review the managed-identity validation, remediation, and complete auditing-validation jobs after every deployment. Confirm ingestion, the retention policy, all expected mailbox action sets, `AuditEnabled`, audit age limits, and the absence of bypass associations.

The validation runbooks report aggregate failure counts and do not include mailbox SMTP addresses or bypass identities in their own success or validation-failure messages. Treat job output as sensitive because diagnostics returned by Exchange can still contain identifiers.

**Enable-AdvancedAuditing.ps1 -WhatIf** is a client-side inventory preview: it connects to Exchange, reads the matching mailbox list, and reports only its count. It skips **Set-Mailbox** entirely; it does not validate whether Exchange will accept the server-side updates or simulate those updates on the service.

If Security & Compliance authentication is unavailable, the hook completes with an explicit degraded warning. Configure and validate the identified retention policy manually; mailbox remediation and validation failures remain deployment failures.

Reruns reuse the prepared Automation account name and stable job-schedule identifier. Review current job output before repeating a failed tenant operation.

## Read-only deployment report

Run the deployment validator with PowerShell 7.6 or later. Keep the target JSON file private and outside the repository. Use the exact deployment values for these fields:

| Field | Value |
| --- | --- |
| `subscriptionId`, `tenantId` | Azure subscription and tenant GUIDs |
| `account` | User principal name of the cached Azure CLI user |
| `principalId` | Automation account's managed-identity principal GUID |
| `resourceGroup`, `automationAccount` | Exact Azure resource names |
| `alertsEnabled` | JSON boolean matching the deployment |
| `workspaceId`, `actionGroupId` | Required when alerts are enabled. Use full resource IDs in the selected subscription. |

Run the plan first. It lists the checks without calling Azure CLI.

```powershell
./scripts/Test-Deployment.ps1 -TargetPath ../private-target.json -Plan
```

For an authorized read-only verification, omit `-Plan`. The validator uses the existing cached Azure CLI user and verifies the selected subscription, tenant, and user before querying ARM. It checks the bound Automation account and identity, published runbooks, daily schedule metadata, and optional routing metadata. It keeps the CLI default subscription and Azure resources untouched.

Treat the JSON report as private because it includes target identifiers. A failed check returns exit code 1. Warnings include incomplete metadata and separate acceptance checks, so a successful exit alone cannot establish readiness. Verify schedule linkage, job outcomes, alert delivery, mailbox auditing, and effective Purview retention separately. See the [supported-platform retest](technical-reference.md#supported-platform-retest).

## Cleanup

`azd down --purge` removes the Azure resources after the pre-down hook removes the Automation account's template-owned delete lock. It does not restore tenant audit ingestion, retention policies, Exchange service-principal links, roles, role groups, or mailbox state. Inventory exact tenant objects and settings before separately reverting any of them.
