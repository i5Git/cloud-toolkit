# Changelog

All notable changes to Cloud Toolkit are documented here.

The project follows semantic versioning.

## [1.0.6] - 2026-08-05

### Fixed

- Vultr refresh now actually releases old Reserved IP resources through the
  REST delete endpoint.
- Detachment is verified before release.
- Cleanup errors are reported instead of silently ignored.
- Older toolkit-labeled Reserved IP leftovers are cleaned while preserving the
  newly active IP.

## [1.0.5] - 2026-08-05

### Fixed

- An empty Reserved IP list is now treated as a valid “no current IP” result,
  allowing Vultr creation and attachment to continue.

## [1.0.4] - 2026-08-05

### Fixed

- Selecting a Vultr instance with no attached Reserved IP now automatically
  starts the create, attach, and verification flow.
- The discovery menu no longer stops after only saving an empty configuration.

## [1.0.3] - 2026-08-05

### Fixed

- Vultr setup now reliably creates and attaches a Reserved IP when the
  selected instance has none.
- Added polling for eventual consistency after creation.
- Added REST API fallback when the CLI cannot create or attach reliably.
- Added post-attach verification and clearer CLI/API error output.

## [1.0.2] - 2026-08-05

### Fixed

- AWS Global Accelerator deletion now preserves the boolean `false` returned
  by `Enabled` instead of treating it as missing, so the deletion wait loop
  completes after the accelerator is disabled.

## [1.0.1] - 2026-08-05

### Fixed

- Vultr now adopts the existing Reserved IP attached to the selected instance
  even when its label was not created by Cloud Toolkit.
- Vultr refresh now detaches and releases the replaced Reserved IP by default
  after the new IP and DNS record succeed, preventing orphaned IPs and repeat
  accumulation.
- Vultr setup lets you choose which attached Reserved IP is the current one
  when an instance has more than one.
- AWS Global Accelerator now has an interactive management/deletion option
  with typed confirmation and dependency-safe cleanup.
- AWS Global Accelerator deletion now stops if listener cleanup, disabling, or
  stabilization fails.

## [1.0.0] - 2026-07-19

### Added

- Unified menu for AWS Elastic IP, AWS Global Accelerator, Azure, Vultr, and
  reverse tunnel management
- One-file distributable with five embedded provider/network modules
- Shared Cloudflare token management with separate provider domains
- Shared AWS profile management for both AWS rotators
- Vultr key management and Azure device-code sign-in
- Provider/domain overview screen
- Stable command-line routing for status and refresh automation
- Root-only configuration permissions
- Verified installer, safe uninstaller, bundle validation, and release CI
