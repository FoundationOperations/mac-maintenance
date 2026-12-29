# mac-maintenance

`mac-maintenance` is a preview-first, configuration-bounded toolkit for
reporting and applying selected macOS developer-tool updates. It is a new
public edition of an internally used tool; it is not a mirror of the private
repository or its history.

The default command is a non-mutating preview. A concise single-layer run is:

```console
$ MAC_MAINTENANCE_CONFIG=/dev/null mac-maintenance preview --layer homebrew-formulae | jq '{layer, mode, risk, status, items}'
{
  "layer": "homebrew-formulae",
  "mode": "preview",
  "risk": "explicit-confirmation",
  "status": "ok",
  "items": []
}
```

Actual maintenance is deliberately narrow. `apply` requires one named layer,
an explicit `--confirm`, and at least one validated package name in the user
configuration. The tool never issues an unbounded global upgrade.

## Walkthrough · An available update

The [test harness](tests/run.sh) simulates Homebrew with a single configured
formula, `jq`. This is the first item from that fixture's preview, with
fictional package state:

```json
{
  "name": "jq",
  "installed": "1.7.0",
  "available": "1.7.1",
  "status": "outdated"
}
```

An `ok` result for the layer means the preview ran successfully. The item
can still be `outdated`. To see this distinction without touching a real
package manager, run `/bin/bash tests/run.sh` from the checkout. The preview
test checks the mock's call log for an unexpected upgrade.

## Safety contract

- No command means `preview`; previews do not modify packages, schedules, or
  persistent state.
- Provider caches, Node compile cache, logs, update notifiers, and XDG state are
  redirected into a toolkit-owned temporary directory that is removed after
  each layer run.
- `apply` accepts exactly one configured layer and requires `--confirm`.
- `apply` also requires an explicit existing configuration file from
  `MAC_MAINTENANCE_CONFIG` or the installed prefix; it never applies from the
  bundled example configuration.
- Missing, empty, wildcard, or syntactically invalid target sets are rejected.
- An already-running process causes the second process to exit with status 75
  before a layer runs.
- Unknown layers and invalid usage exit with status 64 before lock acquisition.
- Apply results are validated JSON and are atomically replaced under the state
  directory.
- Schedule installation and uninstall default to previews.
- The bundled weekly launchd job runs `preview`, never `apply`.
- The installer records every owned file. Uninstall validates the complete
  manifest before removing only those recorded paths.

## Requirements and support boundary

The v1 supported workstation target is macOS 14 Sonoma with the system Bash
3.2, `jq`, and whichever package tools the selected layers use: Homebrew, npm,
or uv. CI exercises the hermetic tests on macOS 15 with system Bash 3.2.
That check does not extend workstation support to other releases.
CI also uses `ubuntu-latest` as a hermetic shell-test environment; Linux is not
a supported workstation target.

Homebrew is an external runtime dependency. This repository does not vendor
Homebrew code. Preview needs network-accessible package metadata to report
available versions. A missing tool or unavailable metadata is reported as
`not-installed` or `unavailable`; it is not installed automatically.

The uv layer also uses the `curl` executable found on `PATH` as its metadata
client. For each explicitly configured uv tool, preview makes an HTTPS GET to
`https://pypi.org/pypi/<package>/json` with a 10-second timeout. The tool passes
`-q` to disable user curl configuration and supplies no credentials or project
telemetry; request failures are reported as unavailable.

This project intentionally does not manage macOS updates, delete caches, clean
Homebrew, update itself, install missing packages, use elevated privileges, or
discover packages outside the explicit configuration. It has no telemetry and
does not transmit analytics. Package CLIs still contact their normal upstream
registries when queried.

## Install

Review the plan first. Both the prefix and LaunchAgents directory must be
absolute user-selected paths.

```bash
./install.sh --prefix "$HOME/.local" --preview
./install.sh --prefix "$HOME/.local" --confirm
```

The confirmed base install writes only below the selected prefix. Schedule
installation is a separate confirmation and writes only this one user
LaunchAgent path:

```text
$HOME/Library/LaunchAgents/com.foundationoperations.mac-maintenance.weekly.plist
```

```bash
$HOME/.local/bin/mac-maintenance install-schedule --preview
$HOME/.local/bin/mac-maintenance install-schedule --confirm
```

It refuses to overwrite existing managed paths. The installer does not create
an active configuration or authorize any package target. Before using `apply`,
explicitly create `$HOME/.local/etc/mac-maintenance.conf` (or set
`MAC_MAINTENANCE_CONFIG` to another existing file). Each value is a
space-separated list of exact package names:

```ini
FORMULAE=jq shellcheck
CASKS=
NPM_GLOBALS=prettier
UV_TOOLS=ruff
```

The repository's [`config/example.conf`](config/example.conf) contains the same
publication-safe example. It is a preview example, not apply authorization.
Shell expressions and wildcards are rejected rather than evaluated.

## Use

```bash
mac-maintenance preview
mac-maintenance preview --layer npm-globals
mac-maintenance apply --layer npm-globals --confirm
mac-maintenance install-schedule --preview
mac-maintenance install-schedule --confirm
mac-maintenance uninstall --preview
mac-maintenance uninstall --confirm
```

The four layers report installed and available versions for configured
Homebrew formulae, Homebrew casks, npm global packages, and uv tools. Apply
upgrades only configured packages that are already installed and outdated.
Missing packages are skipped rather than installed.

Successful applies store their latest result at
`~/Library/Application Support/mac-maintenance/results/<layer>.json` by default.
Set `MAC_MAINTENANCE_STATE_DIR`, `MAC_MAINTENANCE_CONFIG`,
`MAC_MAINTENANCE_INSTALL_PREFIX`, or `MAC_MAINTENANCE_LAUNCH_AGENTS_DIR` to
select different safe paths.

## Uninstall and rollback

Preview the recorded removal set, then confirm it:

```bash
./uninstall.sh --prefix "$HOME/.local" --preview
./uninstall.sh --prefix "$HOME/.local" --confirm
```

Uninstall validates the manifest's prefix, LaunchAgent destination, record
types, and every path before removing anything. Files not recorded in the
manifest remain. Empty directories may remain so the tool never claims
ownership of a directory that another program may share. Package upgrades are
not rolled back; use each package manager's version-specific procedure if an
upgrade itself must be reversed.

Catchable installer interruptions (`HUP`, `INT`, and `TERM`) roll back secure
temporary files and any files published by the current transaction before the
manifest is committed. `SIGKILL` cannot be trapped and may leave temporary or
final-path remnants. A retry refuses to overwrite a final-path remnant, but it
may succeed while an orphaned temporary file remains for explicit inspection
and removal.

Homebrew formula dependencies required by an explicitly selected package may
still change during its bounded upgrade. The tool sets
`HOMEBREW_NO_INSTALL_CLEANUP=1` and
`HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1`, so it does not authorize Homebrew's
automatic cleanup or a sweep of installed dependents.

## Verify

```bash
/bin/bash tests/run.sh
find bin lib tests \( -type f -name '*.sh' -o -path bin/mac-maintenance \) -print | while IFS= read -r file; do
  /bin/bash -n "$file" || exit 1
done
/bin/bash -n install.sh
/bin/bash -n uninstall.sh
shellcheck bin/mac-maintenance install.sh uninstall.sh lib/common.sh lib/mac-maintenance.d/*.sh tests/run.sh tests/lib/harness.sh
plutil -lint launchd/com.foundationoperations.mac-maintenance.weekly.plist
```

## Authorship and provenance

Eric Diaz is accountable for the public edition and its review. This edition
was newly adapted from bounded, reviewed behavior in an internally used tool,
with AI assistance during implementation and documentation. The historical AI
contribution to the private source cannot be reconstructed, so this project
does not overstate how that earlier work was produced. No private
configuration, data, logs, launch agents, cleanup behavior, infrastructure
assumptions, or repository history is included.

See [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), and
[SUPPORT.md](SUPPORT.md) for project policies.
