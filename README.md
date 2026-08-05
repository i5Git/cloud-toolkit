# Cloud Toolkit

One polished Bash menu for cloud IP rotation, Cloudflare DNS updates, reverse
tunnels, and port forwarding.

Cloud Toolkit ships as a single portable `cloud-toolkit.sh` file. The provider
tools are embedded in that file and extracted securely on the server when
needed.

## Included tools

- AWS Elastic IP rotation with one Cloudflare A record
- AWS Global Accelerator replacement with two Cloudflare A records
- Azure secondary public IP rotation with Cloudflare DNS
- Vultr Reserved IP rotation with Cloudflare DNS
- SSH and TCP reverse tunnel management
- Linux `iptables` port forwarding management
- Shared credential management from one menu

AWS tools can share one AWS profile. All rotators can share one Cloudflare API
token while retaining separate domains, zones, records, cloud resources, and
refresh timers.

Vultr replacement treats the Reserved IP currently attached to the selected
instance as the active IP, even if it has a different label. After a successful
DNS update, the old Reserved IP is detached and released by default so the
instance does not accumulate extra IPs. The setup flow asks before enabling
that cleanup. When no Reserved IP exists, setup creates one, waits for Vultr
to expose it, attaches it to the selected instance, and verifies the
attachment before continuing.
Refresh cleanup uses the Vultr REST delete operation and verifies that old
toolkit-managed IPs are no longer listed.

## Quick installation

```bash
curl -fsSL https://github.com/i5Git/cloud-toolkit/releases/latest/download/install.sh | sudo bash
```

Then open the menu:

```bash
cloud-toolkit
```

The installer downloads the latest release bundle and verifies it against the
published SHA-256 checksum before installation.

## Manual installation

```bash
curl -fLO https://github.com/i5Git/cloud-toolkit/releases/latest/download/cloud-toolkit.sh
chmod +x cloud-toolkit.sh
sudo ./cloud-toolkit.sh install
cloud-toolkit
```

## Main menu

```text
+------------------------------------------------------------------+
| CLOUD TOOLKIT  v1.0.6                                            |
| IP rotation, Cloudflare DNS, tunnels and forwarding              |
+------------------------------------------------------------------+

Cloud IP rotators
   1) AWS Elastic IP + Cloudflare DNS
   2) AWS Global Accelerator + Cloudflare dual A records
   3) Azure Public IP + Cloudflare DNS
   4) Vultr Reserved IP + Cloudflare DNS

Networking and toolkit
   5) Reverse tunnel and port forwarding manager
   6) Shared credentials
   7) Provider/domain overview
   8) Install or update the cloud-toolkit command
   0) Exit
```

Exiting a provider menu returns to the main Cloud Toolkit menu.

## Shared credentials and separate domains

Open menu option `6` to configure:

- One Cloudflare API token synchronized to all four rotators
- One AWS profile synchronized to both AWS tools
- A Vultr API key
- An Azure CLI session

Provider-specific configuration is stored separately:

| Provider | Configuration |
| --- | --- |
| AWS Elastic IP | `/opt/awsrefreship/awsrefreship.conf` |
| AWS Global Accelerator | `/opt/awsgaip/awsgaip.conf` |
| Azure | `/opt/refreship/refreship.conf` |
| Vultr | `/opt/refreship-vultr/refreship-vultr.conf` |

This means each provider can use a different domain or subdomain even when the
Cloudflare token is shared.

## Command-line usage

```bash
cloud-toolkit                       # Interactive menu
cloud-toolkit credentials           # Shared credential menu
cloud-toolkit overview              # Configured domains
cloud-toolkit install               # Install/update launcher
cloud-toolkit --version

cloud-toolkit aws-eip --status
cloud-toolkit aws-eip --refresh --quiet
cloud-toolkit aws-ga --status
cloud-toolkit aws-ga --manage
cloud-toolkit azure --status
cloud-toolkit vultr --status
cloud-toolkit tunnel
```

Provider arguments are passed directly to the embedded provider script. This
keeps existing systemd timer and automation behavior compatible.

The AWS Global Accelerator menu includes `Manage/delete a Global Accelerator`.
Deletion requires typing `DELETE`, removes listeners and endpoint groups,
disables the accelerator, waits for it to stabilize, and then deletes it.
AWS static IPs are permanently released when an accelerator is deleted.

## Compatibility

The target environment is a Debian or Ubuntu server with:

- Bash 4.0 or newer
- Root or `sudo` access
- `systemd`
- Internet access to the selected cloud provider and Cloudflare
- A supported `x86_64` or `aarch64` CPU for provider CLI installers

Provider setup wizards install their own required packages. See
[Compatibility](docs/COMPATIBILITY.md) for detailed requirements and limits.

## Security

- Shared configuration is stored below `/opt/cloud-toolkit` with mode `600`.
- Provider configuration directories use root-only permissions.
- Secrets are masked in status output.
- No credentials, cloud identifiers, domains, or generated configuration are
  included in this repository.
- Use narrowly scoped API tokens and IAM permissions.

Review [SECURITY.md](SECURITY.md) before deploying on an Internet-facing
server.

## Updating

Run the same installer again:

```bash
curl -fsSL https://github.com/i5Git/cloud-toolkit/releases/latest/download/install.sh | sudo bash
```

Provider configuration and timers are not deleted during an update.

## Uninstalling the launcher

```bash
curl -fsSL https://github.com/i5Git/cloud-toolkit/releases/latest/download/uninstall.sh | sudo bash
```

This removes only the Cloud Toolkit launcher and embedded module cache.
Provider configurations, IP resources, DNS records, timers, and tunnel
services remain untouched so an uninstall cannot unexpectedly break a server.

## Development

The original provider tools are in [`modules/`](modules/). After modifying a
module, rebuild and validate the one-file release:

```bash
./scripts/build-bundle.sh
./scripts/validate.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the release workflow.

## License

MIT
