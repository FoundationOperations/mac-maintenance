# Security policy

## Reporting a vulnerability

Please use GitHub's private vulnerability-reporting feature for this repository
when it is available. Do not include credentials, private machine details, or
customer data in a public issue. If private reporting is unavailable, open a
minimal public issue asking the maintainer for a private reporting channel,
without disclosing the vulnerability.

## Security model

`mac-maintenance` runs with the invoking user's permissions. It does not use
`sudo`, load credentials, collect telemetry, discover package targets, or make
an apply decision without an explicit configuration and confirmation.

Configuration is parsed as data and is never sourced as shell code. Package
names are restricted to conservative character sets. Apply invokes package
tools with one exact configured name at a time. The process lock prevents
overlapping layer execution. Result files use validated, atomic JSON writes.

The installer refuses to overwrite its managed files. Its manifest records
the exact install prefix, one user LaunchAgent destination, and every owned
file. Uninstall validates the entire manifest and path boundaries before any
removal.

## Trust boundaries

Homebrew, npm, uv, PyPI, mas and Apple’s App Store catalog are external
dependencies. Optional App Store previews query configured numeric IDs.
Local notifications show counts. Saved reports can contain package names,
IDs and versions, so review them before sharing.

This tool does not verify the trustworthiness of a selected package or registry
response. Review configuration changes and package release notes before using
`apply`. Preview output is a report, not a supply-chain assurance.

Supported security fixes are made on the current main line. See
[SUPPORT.md](SUPPORT.md) for the maintenance policy.
