# Mac Maintenance

[![Tests](https://github.com/FoundationOperations/mac-maintenance/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/FoundationOperations/mac-maintenance/actions/workflows/test.yml)
[Latest release](https://github.com/FoundationOperations/mac-maintenance/releases/latest) · [Install](#install) · [Upgrade from v1.0.0](#upgrade-from-v100) · [Safety](#safety-contract) · [MIT license](LICENSE)

Check for updates to Homebrew formulae and casks, global npm packages, uv
tools and Mac App Store apps from one macOS terminal command. You choose
the packages in a text file. The default command previews changes.

To update packages, select one layer and confirm. App Store checks are
read-only. Weekly reports and local notifications are optional.

| Goal | Command after installation |
| --- | --- |
| Inspect configured names offline | `mac-maintenance config` |
| See updates and incomplete checks | `mac-maintenance preview --attention --summary` |
| Check one configured package | `mac-maintenance preview --layer homebrew-formulae --only jq --summary` |
| Review and approve individual updates | `mac-maintenance apply --layer homebrew-formulae --interactive --confirm` |
| Read the latest saved updates offline | `mac-maintenance report` |
| Review earlier changes | `mac-maintenance report --history` |
| Read the last saved scheduled check | `mac-maintenance report --scheduled` |

## Start offline

Download and extract the source archive from the
[latest GitHub release](https://github.com/FoundationOperations/mac-maintenance/releases/latest).
Open Terminal in the extracted folder. You can try the CLI before installing it.

These commands require `jq` on your PATH and work offline.
After installation, use `mac-maintenance` in place of `bin/mac-maintenance`.

```bash
bin/mac-maintenance doctor          # Check the runtime and tools on PATH
bin/mac-maintenance config          # Inspect the active targets
bin/mac-maintenance config --json   # Read the same plan from a script
bin/mac-maintenance config --example
```

Without a custom file, `config` shows the bundled preview targets.

```text
Source: bundled example (preview only)
Offline · 4 targets

  homebrew-formulae   FORMULAE=jq shellcheck
  homebrew-casks      CASKS=
  npm-globals         NPM_GLOBALS=prettier
  uv-tools            UV_TOOLS=ruff
  app-store           APP_STORE=

Set MAC_MAINTENANCE_CONFIG to your own file to customize these targets.
```

The JSON report includes `source` (`environment`, `prefix`, or `example`),
`total`, and a `layers` array with each layer name, configuration key and
targets. It omits local paths. The report contains package names, so check
it before sharing. `config --example` always prints the starter file to
standard output, even when the active configuration needs repair.

## First preview

Create a text file named `maintenance.conf` containing `FORMULAE=jq`, then
run the command below. This example uses fictional versions from the
[test harness](tests/run.sh).

```console
$ MAC_MAINTENANCE_CONFIG=./maintenance.conf bin/mac-maintenance preview --layer homebrew-formulae --summary
Preview · no changes
homebrew-formulae
  outdated  jq  1.7.0 -> 1.7.1 [patch]

1 outdated · 0 current · 0 ahead · 0 not installed · 0 unavailable
```

Omit `--layer homebrew-formulae` to see all layers. Empty layers are labeled.
Omit `--summary` for the default JSON, an object for one layer or an array
for all layers. Running without arguments is equivalent to `preview`.

```console
$ MAC_MAINTENANCE_CONFIG=./maintenance.conf bin/mac-maintenance preview --layer homebrew-formulae | jq '{status, items}'
{
  "status": "ok",
  "items": [
    {
      "name": "jq",
      "installed": "1.7.0",
      "available": "1.7.1",
      "status": "outdated"
    }
  ]
}
```

## Focus on updates and failed checks

```bash
mac-maintenance preview --attention --summary
```

`--attention` displays only `outdated` and `unavailable` items, so a failed
metadata lookup stays visible. The summary counts every checked item.
In JSON, layers keep their usual shape and a layer with no matching items
has an empty `items` array. This filter changes display only. It does not
reduce provider calls or change `--check` exit codes.

## Update one package

Suppose your own configuration lists `FORMULAE=jq shellcheck`. Check just
`jq` without editing the file.

```bash
mac-maintenance preview --layer homebrew-formulae --only jq --summary
```

To authorize an update for just that target, run the following separately.

```bash
mac-maintenance apply --layer homebrew-formulae --only jq --confirm
```

Repeat `--only` for multiple packages in the same layer. For example,
`--only @scope/tool --only prettier` selects two configured npm globals.
Selections are exact and case-sensitive. Duplicates, wildcards and names
outside the chosen layer reject the whole request before any package manager
runs. Selected packages run in configuration order. With no selector, the
whole layer is in scope.

Each command reads the configuration and checks versions anew. The preview
does not reserve a specific version for a later apply. Provider dependency
changes can still occur when upgrading a selected package.

## Skip packages for one run

To check everything configured in a layer except one package, use an exact
exclusion. Repeat `--exclude` to skip more names.

```bash
mac-maintenance preview --layer homebrew-formulae --exclude shellcheck --summary
mac-maintenance apply --layer homebrew-formulae --exclude shellcheck --interactive --confirm
```

Excluded names are removed before provider queries. Other configured names,
including new additions, stay in scope. Use `--only` for a fixed list.
Excluding every target returns an empty preview and blocks apply. Each command
accepts just one selection method (`--only`, `--exclude` or `--retry-failed`).
Exclusions leave the configuration and weekly checks unchanged.

## Retry failed updates

```bash
mac-maintenance preview --layer npm-globals --retry-failed --summary
mac-maintenance apply --layer npm-globals --retry-failed --interactive --confirm
```

This selects only items marked `error` in the latest saved apply for that
layer. Unavailable metadata and missing installations are skipped. The tool
checks the selected names against your current configuration and fetches
fresh versions. Apply requires interactive review, even for a single failure.
No saved failures, duplicate names or a removed target stop the request
with exit 64. Invalid saved results exit 1.

Cancelling keeps the previous result. A completed retry replaces the latest
result, even when you chose just one failed package. Find earlier failures
with `report --history` and select any remaining names with `--only`.

## Choose updates interactively

Start with your own configuration. This example uses fictional versions.

```console
$ mac-maintenance apply --layer homebrew-formulae --interactive --confirm
  1. jq  1.7.0 -> 1.7.1 [patch]
  2. shellcheck  0.10.0 -> 0.11.0 [minor]
Select numbers separated by spaces (Enter cancels): 1
Update jq in homebrew-formulae? Type APPLY to proceed: APPLY
```

The preview summary and interactive list label the first changed component
of increasing three-part numeric versions as major, minor or patch. These
labels describe the numbers only. Compatibility depends on the publisher.
Other version formats stay unlabeled. JSON output is unchanged.

Only outdated items appear. Use `--only` to narrow the initial list. Enter
distinct numbers separated by spaces, then type `APPLY` exactly. Blank input,
end of input or any other final answer cancels with exit 0 and no saved
result. Invalid selections exit 64. Prompts go to stderr and completed
applies produce JSON on stdout. The run lock stays held during review.

The provider checks the installed and offered versions again before each
selected update. If either changed, that package is skipped with an error.
Other selected packages can still update. The guard cannot reserve provider
versions between the check and the update. Check the actual result afterward.

## Mac App Store checks

Install [mas 7](https://github.com/mas-cli/mas/tree/v7.0.0) separately if
needed. Add numeric IDs from the `id` portion of App Store links to your own
file, for example `APP_STORE=497799835`. Leave this key empty to skip mas.

```bash
mac-maintenance preview --layer app-store --only 497799835 --summary
```

The layer checks `mas version`, then uses `mas list --json ID` and
`mas outdated --json --inaccurate --verbose ID`. mas uses Spotlight locally
and Apple’s public catalog for update information. The catalog mode avoids
the account-dependent accurate check and may miss an update. A clean empty
outdated response for a verified installation means mas offered no compatible
update. Unverified installations, failed checks, unsupported clients and
ambiguous results are `unavailable`. The report keeps IDs and versions,
omitting raw Spotlight data.

This layer is preview-only. [mas update requires root privileges](https://github.com/mas-cli/mas/tree/v7.0.0#root-privileges).
Apply exits 64 before invoking mas. Use the App Store app to update.

## Check from a script

Layer status `ok` means the preview ran. To make the exit code reflect package
status too, add `preview --check`. It keeps the same output and works with
`--summary`. Set `MAC_MAINTENANCE_CONFIG` explicitly in automation to avoid
checking the bundled example.

| Exit | Meaning with `preview --check` |
| --- | --- |
| 0 | No updates found. Missing packages and empty target lists are skipped. |
| 2 | At least one configured package is outdated. |
| 3 | Some metadata is unavailable or a version cannot be compared safely. Review the report for any known updates too. |
| 64 | Invalid arguments, invalid targets, or a missing or unreadable configuration file. |
| 75 | Another process holds the lock. |

Treat other nonzero exits as execution failures. All previews require a
readable regular configuration file. The two flags add no provider requests
and save no report. To try the fixture without contacting a package manager, run
`/bin/bash tests/run.sh`.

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
- Empty layers are allowed in preview. Apply rejects empty selections.
  Wildcards and malformed targets are invalid in both modes.
- An already-running process causes the second process to exit with status 75
  before a layer runs.
- Invalid arguments exit 64. Retry selection reads the latest result under
  the lock and can also exit 64 when there are no eligible targets.
- Apply results are validated JSON and are atomically replaced under the state
  directory.
- Schedule installation and uninstall default to previews.
- Weekly launchd jobs can check and report. They never run `apply`.
- The installer records every owned file. Uninstall validates the complete
  manifest before removing only those recorded paths.

## Requirements and support boundary

Run `bin/mac-maintenance doctor` from the checkout or `mac-maintenance doctor`
after installation. It reports the OS, process architecture, CPU, translation
status, Bash and jq versions, and whether optional tools are present. It uses
`uname`, macOS `sw_vers`, `sysctl` and `file`, and `jq --version`. It does
not run package managers, contact registries, print paths or write state.
A missing jq makes the command fail. Optional tools are required only for
their respective layers.

| Component | Role |
| --- | --- |
| macOS system `/bin/bash` 3.2 and standard Unix utilities | CLI, installation, locking and layer execution |
| jq | JSON input, release comparison and reports |
| Homebrew | Formula and cask metadata and bounded upgrades |
| Node.js and npm | Global npm package inspection and exact-version installs |
| uv and curl | Tool inventory, PyPI metadata and constrained upgrades |
| mas 7 (optional) | Mac App Store preview for configured IDs |
| launchd and plutil | Optional weekly check and plist validation |
| osascript (optional) | Local notifications for scheduled reports |
| ShellCheck and GitHub Actions | Development and CI only |

On Apple Silicon (including M6), use an arm64 terminal and native tools.
Check for `arm64` and `Native process` in the doctor output. Universal binaries
can support both architectures. Scripts such as npm use an interpreter, so
check Node as well. The weekly job searches `/opt/homebrew/bin` first and
does not source interactive shell profiles. A version manager available only
in your shell may therefore be absent from the scheduled job.

The original workstation target is macOS 14 Sonoma. CI runs the hermetic suite
on macOS 15 and 26 arm64 with system Bash, plus Ubuntu for shell portability.
Linux is not a supported workstation target. A hosted arm64 check verifies
architecture, not a particular chip model.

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

## Upgrade from v1.0.0

The installer refuses to overwrite managed files. Keep a copy of your
configuration and note any custom prefix or schedule. From the extracted
new release, check your existing file offline before removing the old CLI.
These commands assume an existing configuration under `$HOME/.local`.

```bash
MAC_MAINTENANCE_CONFIG="$HOME/.local/etc/mac-maintenance.conf" bin/mac-maintenance config
"$HOME/.local/bin/mac-maintenance" uninstall --preview
```

Resolve [configuration errors](#configuration-rules) first. Unknown keys,
duplicates and malformed entries now exit 64. Review the listed paths, then
run `"$HOME/.local/bin/mac-maintenance" uninstall --confirm` using the old
installation. Follow [Install](#install) below and check the result with
`"$HOME/.local/bin/mac-maintenance" config`. Recreate any desired schedule
separately. Scripts reading a full preview should select layers by name,
since the array now includes `app-store`.

## Install

Review the plan first. Both the prefix and LaunchAgents directory must be
absolute user-selected paths.

```bash
./install.sh --prefix "$HOME/.local" --preview
./install.sh --prefix "$HOME/.local" --confirm
```

Use `"$HOME/.local/bin/mac-maintenance"` if `$HOME/.local/bin` is outside
your PATH. The confirmed base install writes only below the selected prefix. Schedule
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
APP_STORE=
```

### Optional weekly reports and notifications

Choose one schedule when installing. The default above performs an ordinary
preview. To save the latest report and request a local notification for
updates or unavailable checks, use this alternative with a configured
`etc/mac-maintenance.conf` under the install prefix.

```bash
mac-maintenance install-schedule --report --notify --preview
mac-maintenance install-schedule --report --notify --confirm
```

Omit `--notify` to keep reports silent. The installer writes a user LaunchAgent
for Monday at 11:00 local time. It leaves existing jobs alone and does not
load or reload agents. Sign in again to let launchd load a newly installed
job. An interactive shell’s configuration override is not included in the
plist.

```bash
mac-maintenance scheduled-report            # Run a check and save it now
mac-maintenance report --scheduled         # Read the last saved check offline
mac-maintenance report --scheduled --json
```

`scheduled-report` requires your own file, uses preview providers only and
atomically replaces `scheduled.json` in the state directory. It prints the
saved JSON. Add `--notify` to request an alert through `osascript`. Alerts
contain counts and a command to inspect results. Clean checks stay silent.
Notification visibility depends on macOS permissions and Focus. A failed
notification command exits 1 after saving the report. A failed check before
publication leaves the previous report in place, so check its UTC timestamp.

### How configuration is selected

1. A nonempty `MAC_MAINTENANCE_CONFIG` selects that file.
2. Otherwise, the CLI looks for `etc/mac-maintenance.conf` under the prefix.
3. If neither is configured, the [bundled example](config/example.conf)
   provides preview targets. It cannot authorize apply, even through a symlink.

A missing explicit file or an unreadable selected file stops the command.
Use `MAC_MAINTENANCE_CONFIG=./maintenance.conf bin/mac-maintenance config`
to validate edits without contacting providers or taking the run lock.

### Configuration rules

- Use one `KEY=value` line per key. Keys can be omitted or empty. Separate
  targets with spaces or tabs. Blank lines and whole-line `#` comments are OK.
- Homebrew names can include versions (`node@22`) or a full tap path
  (`owner/tap/tool`). npm accepts package names and `@scope/name`. Use a
  distribution name such as `ruff` for uv. App Store IDs use 1–10 decimal
  digits without a leading zero. Omit npm versions, URLs, repository
  shortcuts, paths, wildcards, quotes and shell expressions.
- **Compatibility change** — Unknown or repeated keys, malformed assignments,
  invalid targets and repeated names within a key now exit 64 with a line
  number. Previously some mistakes were ignored or the last value won.
  Fix the file even when the offending key is outside the selected layer.
- Each preview or apply validates the whole file before contacting providers.
  The CLI writes only the selected layer’s normalized targets into its private
  temporary directory, removed with the other layer files. Edits during the
  run take effect on the next invocation.

## How providers verify updates

The four writable layers cover Homebrew formulae and casks, global npm
packages and uv tools. The fifth layer previews App Store apps. Apply
upgrades only configured packages that are already installed and outdated.
Missing packages are skipped rather than installed.

For npm, comparison accepts three numeric components. For uv, it accepts
numeric release segments and treats trailing zeros as equivalent. An installed
release newer than the registry is `ahead` and skipped. Unsupported formats
(including prereleases, local builds and Python epochs) are `unavailable`
and skipped. Check those manually. These rules do not change Homebrew's own
outdated flag.

After a successful update command, the npm layer repeats its scoped
`npm list` and requires the requested version. The uv layer refreshes
`uv tool list` and requires a version increase. A saved uv constraint can
allow a smaller update than PyPI advertises. An unchanged or unverifiable
result is an error, even if the provider exited successfully.

## Review updates and history

```bash
mac-maintenance report
mac-maintenance report --layer npm-globals --json
mac-maintenance report --history
mac-maintenance report --history --layer uv-tools --json
```

The text report shows the last saved result per layer, newest first, with
its UTC completion time, status and recorded package versions. These are
historical observations. Use `preview` for a fresh check.

A completed apply, including one reporting package errors, replaces the
selected layer’s previous result. A targeted apply saves only its selected
items. Rejected commands and previews do not replace results. The default
location is `~/Library/Application Support/mac-maintenance/results/<layer>.json`.

`report` reads these files without contacting providers, acquiring the run
lock or writing state. It works even if the configuration has changed.
`--json` returns an array in catalog order, including when selecting one
layer. Layers with no file are omitted. No files means `[]`. Exit 0 means
the report was read successfully. Inspect each saved `status` for prior
failures. Corrupt, mismatched or symlinked results fail with exit 1 before
any report is printed.

`--history` reads the last 30 completed applies across all layers, newest
first, including results with errors. Filter by layer after retention.
Successful package changes include `previous` and the verified `installed`
version. History starts with the first apply using this release. Older
latest-result files are still readable. Ordinary previews, cancellations and
scheduled reports never enter history.

Each apply replaces the latest result and then atomically replaces
`history.json` under the state directory. These are separate writes. If the
second fails, the latest result remains and the command exits 1. A corrupt
history blocks another apply. Inspect and move the damaged history aside
before retrying. Saved results can contain package names and versions.
Uninstall leaves state files in place. To clear saved history, remove only
`history.json` from your chosen state directory while no run is active.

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
shellcheck bin/mac-maintenance install.sh uninstall.sh lib/common.sh lib/reports.sh lib/mac-maintenance.d/*.sh tests/run.sh tests/lib/harness.sh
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

See [AGENTS.md](AGENTS.md), [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), and
[SUPPORT.md](SUPPORT.md) for project policies.
