# Security policy

## Supported versions

Security fixes are provided for the latest published release.

## Reporting a vulnerability

Do not open a public issue containing credentials, domains, IP addresses, cloud
resource identifiers, or exploit details.

Report vulnerabilities through the repository's private GitHub Security
Advisory feature. Include the affected version, operating system, provider,
reproduction steps, and potential impact.

## Deployment guidance

- Use Cloudflare API tokens scoped only to the required zones and DNS edit
  permissions.
- Use a dedicated AWS IAM principal with the minimum EC2 or Global Accelerator
  permissions needed by the selected module.
- Restrict Vultr API access by source IP where practical.
- Review Azure role assignments and subscriptions selected by the wizard.
- Keep `/opt/cloud-toolkit` and provider configuration directories readable
  only by root.
- Never paste secrets into GitHub issues, shell history, screenshots, or logs.
- Review firewall and forwarding changes before exposing public ports.

Cloud Toolkit executes cloud and networking operations as root. Test changes on
a non-production server before deployment.
