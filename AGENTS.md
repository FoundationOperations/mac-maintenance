# Working on Mac Maintenance

Read [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md) and
[SUPPORT.md](SUPPORT.md) before editing. This is the public, source-installed
macOS CLI. Keep fixtures synthetic and reports free of private machine data.

## Where changes belong

- `bin/mac-maintenance` handles arguments, selection, locking, confirmation
  and worker isolation. Preserve stdout for command results and stderr for
  prompts and diagnostics.
- `lib/common.sh` validates configuration and provides shared safety checks.
  Parse configuration as data. Never source it or infer additional targets.
- `lib/layers.tsv` maps layer names to keys and workers in
  `lib/mac-maintenance.d/`. Keep the catalog, example, help and docs aligned.
- `lib/reports.sh` handles saved results and scheduled reports. Preserve
  validation of older records, atomic writes and offline reads.
- For new runtime files, update installation, manifest ownership, removal
  tests and CI lint coverage. Keep schedule installation separate.

## Safety and verification

1. Add a failing behavior test in `tests/run.sh` before changing behavior.
   Use `tests/lib/harness.sh` for temporary homes, isolated paths and mock
   providers. Never exercise a real package update or user schedule in tests.
2. Keep ordinary preview free of persistent changes. Apply requires a user
   configuration, one layer and explicit confirmation. Recheck reviewed
   versions. Keep App Store checks and scheduled jobs preview-only.
3. Preserve system Bash 3.2 compatibility. Run the [verification commands](README.md#verify)
   from the repository root and run `git diff --check`. Exercise both checkout
   and temporary installed paths when changing installation or dispatch.
4. Update README examples, exit codes and trust boundaries with the code.
   Test invalid input, provider failure and cancellation where applicable.
5. Use a pull request and wait for CI. For an authorized release, tag the
   tested commit, document compatibility changes and try the source archive
   in a temporary prefix. Never include local configuration or saved results.
