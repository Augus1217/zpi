# Contributing to Zpi

English and Chinese are both welcome. 中文贡献流程、代码风格和分层测试见[贡献规范](docs/spec/coding-style-and-contributing.md)。

Search [issues](https://github.com/syuchua/zpi/issues?q=is%3Aissue) and [pull requests](https://github.com/syuchua/zpi/pulls?q=is%3Apr) first. For usage questions, try [Discussions](https://github.com/syuchua/zpi/discussions). Follow the [Code of Conduct](CODE_OF_CONDUCT.md). For sensitive reports, read the [security policy](SECURITY.md) before posting.

## Choose a change

Small fixes and documentation edits can go straight to a pull request. For changes to defaults, permissions, protocols or multiple components, describe the use case and an observable acceptance test in an issue first. Keep each PR focused on one change that can be reviewed and reverted independently.

Zpi shares one runtime across the CLI, TUI, RPC and ACP. Keep policy decisions in the runtime, bound work on external input and document the lifetime of borrowed data. Preserve headless builds. Explain any new dependency and its platform and size costs. See the [implementation spec](docs/spec/implementation-spec.md) and [security boundaries](docs/spec/security-boundaries.md).

## Build and test

Branch from the latest `main`. Use Zig **0.17.0**, as pinned in [build.zig.zon](build.zig.zon). From the repository root, run the checks relevant to your change.

```sh
zig version
zig fmt --check build.zig build.zig.zon src
zig build test -Ddebug --summary all
```

For a CLI or runtime change on macOS or Linux, also build and exercise the installed binary.

```sh
zig build install native-fixtures -Dstrip
./zig-out/bin/zpi --version
python3 tests/e2e/run-all.py --zpi ./zig-out/bin/zpi
```

The offline suite uses Python, Node.js, a C compiler, Zig, `rg` and `fd` or `fdfind`. [CI](.github/workflows/ci.yml) shows the tool versions and optional pi SDK setup. Use a temporary home, synthetic data and a local mock provider. Add a regression test that fails on the old behavior when practical. For documentation, check the links, commands and examples you changed.

## Open a pull request

Describe the user-visible result, the trade-offs and how you verified it. Include the platform, exact commands and any failures, skips or untested paths. Link a partial fix with `Refs #123`. Reserve `Fixes #123` for a change that fully resolves the issue.

Review the complete diff, including generated or AI-assisted work. Be ready to explain each change and its tests. Credit sources, preserve license notices and flag substantial generation assistance where it helps review. Keep secrets, private traces, build output and unrelated changes out of the patch. Zpi uses the [MIT license](LICENSE).
