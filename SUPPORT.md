# Support and maintenance

## Status

This repository is a small, source-installed toolkit maintained on a
best-effort basis. The v1 supported workstation target is macOS 14 Sonoma with
the system Bash 3.2. Older and newer macOS releases are unverified and
unsupported. CI also exercises an Ubuntu shell-test environment.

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
- The launchd schedule generates a preview but does not deliver notifications
  or retain its output.
- Empty install directories may remain after uninstall.
- Linux CI proves portable shell behavior only; Linux workstations are not a
  supported runtime target.

## Getting help

Use a GitHub issue for reproducible defects or focused feature proposals. Share
the command, exit status, sanitized JSON result, macOS version, Bash version,
and relevant package-tool versions. Remove usernames, home paths, package
credentials, registry tokens, and other private data before posting.

Use the private process in [SECURITY.md](SECURITY.md) for vulnerabilities.
