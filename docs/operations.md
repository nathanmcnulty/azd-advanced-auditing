# Operations

## Verification

Review the managed-identity validation, remediation, and complete auditing-validation jobs after every deployment. Confirm ingestion, the retention policy, all expected mailbox action sets, `AuditEnabled`, audit age limits, and the absence of bypass associations.

The validation runbooks report aggregate failure counts and do not include mailbox SMTP addresses or bypass identities in their own success or validation-failure messages. Treat job output as sensitive because diagnostics returned by Exchange can still contain identifiers.

After a normal remediation run obtains its inventory, it reports one aggregate
summary of matching mailboxes, attempted `Set-Mailbox` calls, normal command
returns, unresolved attempts, and matching mailboxes left unattempted. A
terminating setter error stops processing and leaves that attempt unresolved.
Exchange may have applied the change before returning the error. The summary
contains only counts, and the original error still propagates. Use the separate
configuration validation runbook to check the settings it observes. Those settings
may predate remediation or reflect a change by another actor.

**Enable-AdvancedAuditing.ps1 -WhatIf** is a client-side inventory preview: it connects to Exchange, reads the matching mailbox list, and reports only its count. It skips **Set-Mailbox** entirely; it does not validate whether Exchange will accept the server-side updates or simulate those updates on the service.

## Single-mailbox validation

For a targeted preview, pass `SingleMailbox = $true`, `MailboxExchangeGuid`
with the approved user mailbox's Exchange GUID in hyphenated form, and
`WhatIf = $true` to the published `Enable-AdvancedAuditing` runbook. Keep
`SingleMailbox = $true` in the job parameters even when testing a missing
or invalid selector. Both selector parameters are required for single-mailbox
mode. The runbook uses a bounded Exchange GUID filter and verifies the returned
mailbox's type, Exchange GUID and directory GUID before proceeding. The
Exchange GUID and directory GUID are separate properties.

For a separately authorized write retest, keep the same selector and remove
`WhatIf`. The runbook makes a single audit update using the verified directory
GUID. Capture the original settings and independently read back the approved
mailbox after the attempt, including after an uncertain failure. The job output
reports counts and a fixed proxy-error classification without exposing the
mailbox identifiers. See the [supported-platform retest](technical-reference.md#supported-platform-retest).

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

## Historical AUD-003 native alert evaluation

[Draft PR #19](https://github.com/nathanmcnulty/azd-advanced-auditing/pull/19)
recorded two independently reviewed lab results at published head
`513c87c8f29c14cf2bd3daf9ba95777078712407`.

- On 2026-10-16, the failed-job rule returned a scheduled `Fired` alert
  for the tested rule and workspace. The query source was
  `e7d4d07c579574bde2458154766121c302333860`.
- On 2026-10-18, the retention-setup rule returned exactly one scheduled
  `Fired` alert for the tested rule and workspace. The query source was
  `b94a43dcfd335cb9e2dc5efaafb34165c2cdecb3`. Inert jobs ran on Azure
  PowerShell `7.6.0-preview.5`. Native diagnostics yielded the expected
  degraded, stale, and unknown rows, including a foreign-account payload
  classified as unknown. The healthy row was excluded.

Both rules used five-minute evaluation, a 30-minute window, and an action
group with zero receivers. The retained cleanup receipts verified absence of
the lab resources and managed identities, including the absence of recoverable
workspace tombstones, and recorded an unchanged Azure CLI default subscription.

Both revisions and the published head used the same historical
`infra/queries/retention-setup.kql` (SHA-256
`099f013de1d60f35227a6bfadb4769fd6ca2e13032c0b1787a60519e6cf8dc11`).
It classified payloads with an absent or foreign `accountId` as unknown.
Current main still filters by the trusted Automation `_ResourceId` and exact
kind and schema version, then reads the payload status directly. The current
full account ID is kept in the state record and omitted from JobStreams.

The receipts cover native scheduled evaluation at the historical revisions.
Current end-to-end validation, stable runtime acceptance, recipient delivery,
deduplication, effective permissions, and Exchange and Purview acceptance
remain outside their scope.

## Cleanup

`azd down --purge` removes the Azure resources after the pre-down hook removes the Automation account's template-owned delete lock. It does not restore tenant audit ingestion, retention policies, Exchange service-principal links, roles, role groups, or mailbox state. Inventory exact tenant objects and settings before separately reverting any of them.
