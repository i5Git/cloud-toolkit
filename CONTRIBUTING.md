# Contributing

## Development setup

Use a Linux environment with Bash, `base64`, `awk`, `cmp`, and `sha256sum`.
ShellCheck is optional locally and runs in GitHub Actions.

## Making changes

1. Modify the relevant source in `modules/`.
2. Modify the launcher section in `cloud-toolkit.sh` when menu behavior changes.
3. Rebuild the embedded payloads:

   ```bash
   ./scripts/build-bundle.sh
   ```

4. Validate the release:

   ```bash
   ./scripts/validate.sh
   ```

5. Update `VERSION` and `CHANGELOG.md` for release changes.

Do not commit real credentials, domains, IP addresses, account identifiers, or
generated files from `/opt`.

## Releases

Tags must use `vMAJOR.MINOR.PATCH` and match `VERSION`. Pushing a matching tag
creates a GitHub release with the all-in-one script, installer, uninstaller,
and SHA-256 checksums.
