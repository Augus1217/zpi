# Zpi GitHub Action (`zpi-action`) & CI Execution Budgets

Run Zpi's `1.73 MB` headless Linux binary directly in GitHub Actions with deterministic turn, cost, and wall-clock budgets.

## Quick Start

```yaml
- id: zpi
  uses: syuchua/zpi@v0.6.6
  env:
    OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
  with:
    provider: openai
    model: gpt-5-mini
    mode: json
    tools: read,grep,find,ls
    sandbox: read-only
    sandbox-network: off
    permission-mode: deny
    max-turns: 12
    max-cost: '0.25'
    timeout: 240
    prompt: 'Summarize the changes in HEAD and flag any obvious bugs.'
```

## Hard Execution Budgets (CLI & Action)

| Flag / Input | Range | On Breach (Exit Code) | JSON Event `reason` |
| --- | --- | --- | --- |
| `--max-turns N` / `max-turns` | `1..10000` | `1` (`TurnLimitExceeded`) | `turn_limit_exceeded` |
| `--max-cost USD` / `max-cost` | `>0..10000` | `3` (`CostBudgetExceeded`) | `cost_budget_exceeded` |
| `--timeout SECONDS` / `timeout` | `1..86400` | `124` (`ExecutionTimeout`) | `timeout` |
| Invalid argument/config | — | `2` | `configuration_error` |

- **Subagent-inclusive cost accounting**: `--max-cost` aggregates estimated USD across primary turns, fallback providers, compaction summaries, and synchronous/asynchronous subagents (including post-reset background subagents). When a session is reset inside the same invocation, prior spend is preserved so budgets remain monotonic.
- **Preemptive timeout**: `--timeout` (single-shot `print`/`text` and `json` modes; rejected with exit code `2` in long-lived `interactive`/`rpc`/`acp` modes) runs an interrupt watchdog that immediately cancels in-flight HTTP/SSE streams, active child processes, and subagent batches, then exits with status `124`.
- **Structured JSON termination**: In `--mode json`, budget breaches emit an `error` event containing `error_code`, `reason`, `estimated_cost_usd`, and the active limit fields; normal completion emits `estimated_cost_usd` on `agent_settled` when model pricing is available.

## Security Defaults

- `action.yml` passes every input through `env:` (never interpolating `${{ inputs.* }}` directly into `run:` shell code), strips `ZPI_ACTION_GITHUB_TOKEN` and `ZPI_ACTION_API_KEY` before launching `zpi`, and delivers prompts over stdin (up to 1 MiB, avoiding argv size limits and `/proc` exposure).
- Downloads are verified against the release `.sha256` file before extraction and atomically cached in `RUNNER_TOOL_CACHE`.
- CI defaults lock Zpi to `sandbox: read-only`, `sandbox-network: off`, `permission-mode: deny`, and `--no-session`.
- Prefer passing provider credentials via step `env:` (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY`) rather than CLI flags. Pin `version: v0.6.6` alongside `uses: syuchua/zpi@v0.6.6` for reproducible runs.

## Turnkey Recipes

- [PR Review with `--output-schema`](../examples/github-actions/pr-review.yml)
- [CI Failure Diagnosis](../examples/github-actions/ci-diagnosis.yml)
- [Automated Issue Triage](../examples/github-actions/issue-triage.yml)
