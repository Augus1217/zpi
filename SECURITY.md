# Reporting a security issue

Keep reports private when they involve credentials, access to private files, unexpected tool execution, sandbox or permission failures, or sensitive session data.

1. Check [Zpi's Security page](https://github.com/syuchua/zpi/security). If **Report a vulnerability** is available, use it to contact the maintainers privately.
2. If that button is missing, open a [blank issue](https://github.com/syuchua/zpi/issues/new) titled “Private security contact requested”. Ask for a private channel and wait for a maintainer to arrange it. Leave out the affected component, reproduction steps, logs and personal details.
3. Once you have a private channel, include the affected version or commit, install source, OS and architecture, execution mode, expected boundary and observed impact. Use a minimal example with synthetic data. Describe any workaround and whether you could reproduce the issue on the latest stable release.

Public issues, discussions and pull requests are visible to everyone. Never include real keys, authorization headers, private paths, full session files or raw audit logs. If you exposed a credential, revoke or rotate it with the provider immediately.

## Versions and guidance

Include the output of `zpi --version` or the source commit for development builds. The [latest stable release](https://github.com/syuchua/zpi/releases/latest) is the reference point for triage. Reports about older builds are welcome, especially when upgrading is difficult.

For configuration help, see [security and credentials](docs/security.md). The [security boundaries](docs/spec/security-boundaries.md) describe what each execution mode protects and where platform limitations apply.
