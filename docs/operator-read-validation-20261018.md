# Historical operator read validation

On 2026-10-18, a read-only lab probe used PowerShell 7.6.6 and
ExchangeOnlineManagement 3.10.1 against the source at
[`861780938a14be831a955c1657714d4909aba78e`](https://github.com/nathanmcnulty/azd-advanced-auditing/commit/861780938a14be831a955c1657714d4909aba78e).
The probe verified the selected subscription, tenant, and Enabled state before
and after both connections and preserved the default Azure CLI subscription.

## Exchange Online

The native Exchange session reported the expected tenant and operator, an
active token, and a connected state.

| Read | Observed result |
| --- | --- |
| `Get-AdminAuditLogConfig` | Unified audit ingestion enabled |
| `Get-OrganizationConfig` | Organization auditing enabled |
| `Get-Mailbox` | Operator mailbox auditing enabled with a 365-day age limit |
| `Get-MailboxAuditBypassAssociation` | Bypass disabled for the operator |

That mailbox had all 26 admin, 22 delegate, and 23 owner actions checked by
the validation runbook at the tested revision. These results cover one mailbox.

## Purview

The probe invoked the extracted `Connect-ComplianceForBootstrap` helper with
substituted cached-token helpers bound to the selected subscription. The helper
returned Boolean false. A separate bounded diagnostic recorded `UnAuthorized`
for both the token with user principal name and the organization fallback.
Retention-policy queries were unperformed. The error did not establish a cause.

Both probes confirmed disconnection and the final selected context. They made
no tenant configuration or consent changes and created no Azure resources.
The isolated helper probe leaves the current postprovision path, managed-identity
execution, `Set-Mailbox`, retention mutation, rollback, and alert delivery
unqualified. Those gates remain separate from these historical reads.
