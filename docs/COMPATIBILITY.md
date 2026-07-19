# Compatibility

## Supported deployment targets

Cloud Toolkit is designed for current Debian and Ubuntu server releases using
`systemd`, Bash, and `apt-get`.

| Component | Requirement |
| --- | --- |
| Shell | Bash 4.0+ |
| Privileges | root or working `sudo` |
| Init system | systemd for automatic refresh timers and tunnel services |
| Architectures | `x86_64`/`amd64` and `aarch64`/`arm64` |
| Networking | outbound HTTPS and provider API access |
| DNS | Cloudflare-managed zone for DNS automation |

The interactive launcher uses ASCII-only UI elements so it remains readable on
basic terminals and serial consoles. Set `NO_COLOR=1` to disable terminal
colors.

## Provider notes

### AWS Elastic IP

Requires AWS CLI v2 and IAM permissions for EC2 instance, network interface,
private IP, Elastic IP, and tag operations used by the wizard.

### AWS Global Accelerator

Requires AWS CLI v2 and Global Accelerator permissions. Global Accelerator API
operations use the service's required AWS region.

### Azure

Requires Azure CLI and permission to inspect and modify the selected VM, NIC,
IP configuration, resource group, and public IP resources.

### Vultr

Requires `vultr-cli` and a Vultr API key that can inspect the instance and
manage Reserved IP resources.

### Cloudflare

Use an API token with Zone Read and DNS Edit access limited to the required
zones. Each provider stores its own zone, record, and domain settings.

### Tunnels and forwarding

The tunnel manager changes SSH, `systemd`, kernel networking, firewall, and
`iptables` settings. Confirm that the selected ports are allowed by provider
firewalls and security groups.

## Other distributions

The main launcher may run on other Bash-based Linux distributions, but provider
dependency installers currently expect `apt-get`. Install dependencies
manually before using provider modules on unsupported distributions.

Windows, macOS, containers without `systemd`, and non-Linux hosts are not
supported deployment targets.
