# Support and maintenance

## Status

This repository is a small, source-installed toolkit maintained on a
best-effort basis. The v1 supported workstation target is macOS 14 Sonoma with
the system Bash 3.2. Other macOS releases are outside the support
scope. CI runs hermetic shell tests on macOS 15 and 26 arm64 and Ubuntu.
Use `mac-maintenance doctor` to check native execution and tool availability
on Apple Silicon. See the [runtime inventory](README.md#requirements-and-support-boundary).

Only the latest released version is supported. Security reports take priority;
feature requests and compatibility work are accepted when they preserve the
bounded, preview-first model.

## Known limitations

- Available-version reporting depends on package-manager or registry network
  responses.
- Homebrew, npm, uv, jq, and the configured packages retain their own support,
  licensing, and security policies.
- Apply upgrades installed configured packages; it does not install missing
  packages or provide package-version rollback.
- `report` shows the most recent saved apply per layer. A targeted apply
  replaces the previous result for that layer. `report --history` keeps the
  last 30 completed applies across layers.
- App Store checks require mas 7, working Spotlight metadata and catalog
  access. Use the App Store to install updates.
- Weekly reports and local notifications are opt-in. Check `report --scheduled`
  for the saved timestamp and review notification permissions if alerts do
  not appear. The installer does not activate a live launchd job.
- Empty install directories may remain after uninstall.
- Linux CI proves portable shell behavior only; Linux workstations are not a
  supported runtime target.

## Getting help

Use a GitHub issue for reproducible defects or focused feature proposals. Share
the command, exit status, sanitized JSON result, macOS version, Bash version,
and relevant package-tool versions. Remove usernames, home paths, package
credentials, registry tokens, and other private data before posting.

Use the private process in [SECURITY.md](SECURITY.md) for vulnerabilities.
