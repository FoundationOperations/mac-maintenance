# Contributing

Contributions that make the preview-first safety boundary easier to inspect are
welcome. Keep changes small, explain the reason for non-obvious behavior, and
avoid machine-specific paths, private operational details, real user data, or
production fixtures.

Requirements for every change:

1. Preserve Bash 3.2 compatibility.
2. Add or update a behavior-level test before implementation.
3. Keep preview non-mutating and apply limited to exact configured names.
4. Do not add an unbounded upgrade, package discovery, `sudo`, self-update, or
   production-connected CI.
5. Run the test, syntax, ShellCheck, and plist-validation commands documented
   in the README.
6. Document any new external command, network request, state write, or removal
   boundary.

Public CI must use GitHub-hosted runners, minimal permissions, no production
credentials, and immutable commit pins for actions.

By contributing, you agree that your contribution is licensed under the MIT
License in this repository.
