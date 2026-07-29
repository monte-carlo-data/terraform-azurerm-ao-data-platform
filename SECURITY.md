# Reporting Security Vulnerabilities

Monte Carlo values independent security research and believes responsible vulnerability disclosure ensures user security and privacy.

Please do **NOT** raise a GitHub Issue to report a security vulnerability. If you believe you have found a security vulnerability, please submit a report to security@montecarlodata.com. Proof of concepts are appreciated. We provide additional information on [how to report security vulnerabilities to Monte Carlo](https://trust.montecarlodata.com/resources/ZTMzNjM0YmMtZDQ3Yi00NWJmLTk0NmQtNWEwNzJkMWJmMDZj).

We ask that you do not use other channels or contact project contributors directly.

Non-vulnerability related security issues such as new great new ideas for security features are welcome on GitHub Issues. 

## Security Updates, Alerts and Bulletins

Security updates will be released on a regular cadence and are aligned with the severity of the issue. More details can be found on our [Trust Center portal](https://trust.montecarlodata.com). Additional information, including our vulnerability management policy, is available on our [Trust Center portal](https://trust.montecarlodata.com).

## Considerations for Secure Use

**Terraform state contains secrets.** This module generates ClickHouse passwords (via `random_password`) and stores them in Azure Key Vault, but the generated values also persist in Terraform state. Treat state as sensitive:

- Use a remote backend that encrypts state at rest and enforces access controls (e.g. Terraform Cloud, or an Azure Storage backend with encryption + RBAC). Do not use unencrypted local state for real deployments.
- Never commit state (or `*.tfvars` files holding caller-supplied passwords) to version control — see `.gitignore`.
- Caller-supplied `clickhouse_passwords` are marked `sensitive`, so they are redacted in plan/apply output and CI logs, but they remain readable in state. Protect state accordingly.

**The deploying identity retains standing privileged grants.** To bootstrap in-cluster
and Key Vault resources, the module assigns the principal running Terraform two roles
that persist after apply (they are not torn down at the end of the run):

- **Azure Kubernetes Service RBAC Cluster Admin** on the cluster (only when the module
  creates the cluster — `cluster.create = true`), so the kubelogin-based providers and
  the `kubectl` provisioners can manage in-cluster objects.
- **Key Vault Secrets Officer** on the module's Key Vault, so Terraform can write the
  generated ClickHouse secrets.

Use a dedicated, least-privilege deployment principal (a CI service principal or a
scoped managed identity) rather than a human admin, and review these assignments
periodically. If the deploying identity should not retain standing access, remove the
assignments out-of-band after a successful apply — note that doing so will require
re-granting them before the next apply.

**Key Vault access is RBAC-only over the public endpoint (intentional parity).** The
module's Key Vault uses Azure RBAC data-plane authorization and does not configure
`network_acls` or a private endpoint, so access is gated by role assignments rather than
by network. This is a deliberate match for the AWS module's Secrets Manager posture
(IAM/RBAC-only, no VPC endpoint) — identity is the control plane in both.

## Security-Related Information

We may provide security related information such as a threat model, considerations for secure use, or any known security issues in our documentation. Please note that documentation and sample code are intended to demonstrate a concept and may not be sufficiently hardened for production use.
