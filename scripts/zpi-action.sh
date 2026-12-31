#!/usr/bin/env bash
set -euo pipefail

# Official runner for syuchua/zpi GitHub Action (action.yml).
# All inputs arrive through ZPI_ACTION_* environment variables to prevent
# expression/shell injection.

REPO="${ZPI_ACTION_REPO:-syuchua/zpi}"
VERSION="${ZPI_ACTION_VERSION:-latest}"
BINARY_PATH="${ZPI_ACTION_BINARY_PATH:-}"
MODE="${ZPI_ACTION_MODE:-print}"
TEMP_ROOT="${RUNNER_TEMP:-/tmp}"

die() {
  echo "::error::$*" >&2
  exit 2
}

parse_bool() {
  local name="$1"
  local raw
  raw="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  case "$raw" in
    true) echo "true" ;;
    false) echo "false" ;;
    *) die "${name} must be 'true' or 'false', got: $2" ;;
  esac
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}' | tr 'A-F' 'a-f'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}' | tr 'A-F' 'a-f'
  else
    die "Neither sha256sum nor shasum is available to verify Zpi archive checksum"
  fi
}

detect_target() {
  local os arch
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Linux)
      case "$arch" in
        x86_64|amd64) echo "linux-x64-musl-headless" ;;
        aarch64|arm64) echo "linux-arm64-musl-headless" ;;
        *) die "Unsupported Linux architecture: $arch" ;;
      esac
      ;;
    Darwin)
      case "$arch" in
        arm64|aarch64) echo "macos-arm64" ;;
        x86_64) echo "macos-x64" ;;
        *) die "Unsupported macOS architecture: $arch" ;;
      esac
      ;;
    *)
      die "Unsupported runner OS for zpi-action: $os (use Linux or macOS runners)"
      ;;
  esac
}

curl_github() {
  local url="$1"
  local out="$2"
  local -a hdrs=(-H "Accept: application/vnd.github+json" -H "User-Agent: zpi-action")
  if [[ -n "${ZPI_ACTION_GITHUB_TOKEN:-}" ]]; then
    hdrs+=(-H "Authorization: Bearer ${ZPI_ACTION_GITHUB_TOKEN}")
  fi
  curl -fsSL --retry 3 --retry-delay 2 "${hdrs[@]}" -o "$out" "$url"
}

resolve_and_install_binary() {
  if [[ -n "$BINARY_PATH" ]]; then
    [[ -x "$BINARY_PATH" ]] || die "binary-path is not executable: $BINARY_PATH"
    echo "$BINARY_PATH"
    return 0
  fi

  if [[ ! "$VERSION" =~ ^[0-9A-Za-z._+-]+$ ]]; then
    die "Invalid version string: $VERSION"
  fi

  local target api_url meta_file="" stage_dir="" tmp_bin="" release_version archive_name archive_url sha_url cache_dir bin_path
  trap 'rm -f "${meta_file:-}" "${tmp_bin:-}"; rm -rf "${stage_dir:-}"' EXIT

  target="$(detect_target)"
  case "$VERSION" in
    latest)
      api_url="https://api.github.com/repos/${REPO}/releases/latest"
      ;;
    nightly)
      api_url="https://api.github.com/repos/${REPO}/releases/tags/nightly"
      ;;
    v*)
      api_url="https://api.github.com/repos/${REPO}/releases/tags/${VERSION}"
      ;;
    *)
      api_url="https://api.github.com/repos/${REPO}/releases/tags/v${VERSION}"
      ;;
  esac

  # BSD/macOS mktemp requires XXXXXX at the very end of the template.
  meta_file="$(mktemp "${TEMP_ROOT}/zpi-release-meta.XXXXXX")"
  curl_github "$api_url" "$meta_file"

  if ! command -v python3 >/dev/null 2>&1; then
    die "python3 is required to parse GitHub release metadata"
  fi

  local parsed
  parsed="$(python3 - "$meta_file" "$target" <<'PY'
import json, re, sys
meta = json.load(open(sys.argv[1], "r", encoding="utf-8"))
target = sys.argv[2]
assets = {a["name"]: a["browser_download_url"] for a in meta.get("assets", [])}
tag = meta.get("tag_name") or ""
name = meta.get("name") or ""
if tag == "nightly":
    ver = name.removeprefix("Zpi Nightly v").strip()
else:
    ver = tag.removeprefix("v").strip()
if not ver or not re.fullmatch(r"[0-9A-Za-z._+-]+", ver):
    sys.exit("Could not determine safe release version from metadata")
archive = f"zpi-{ver}-{target}.tar.gz"
checksum = archive + ".sha256"
if archive not in assets or checksum not in assets:
    sys.exit(f"Release {tag} is missing {archive} or {checksum}")
print(ver)
print(archive)
print(assets[archive])
print(assets[checksum])
PY
)"
  release_version="$(printf '%s\n' "$parsed" | sed -n '1p')"
  archive_name="$(printf '%s\n' "$parsed" | sed -n '2p')"
  archive_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
  sha_url="$(printf '%s\n' "$parsed" | sed -n '4p')"

  local cache_root="${RUNNER_TOOL_CACHE:-${TEMP_ROOT}/zpi-cache}"
  cache_dir="${cache_root}/zpi/${release_version}/${target}"
  bin_path="${cache_dir}/zpi"
  if [[ -x "$bin_path" ]]; then
    echo "$bin_path"
    return 0
  fi

  stage_dir="$(mktemp -d "${TEMP_ROOT}/zpi-dl.XXXXXX")"
  curl -fsSL --retry 3 --retry-delay 2 -o "${stage_dir}/${archive_name}" "$archive_url"
  curl -fsSL --retry 3 --retry-delay 2 -o "${stage_dir}/${archive_name}.sha256" "$sha_url"

  local expected actual
  expected="$(awk 'NR==1 {print $1}' "${stage_dir}/${archive_name}.sha256" | tr 'A-F' 'a-f' | tr -d '\r\n')"
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    die "Invalid SHA-256 checksum file for ${archive_name}"
  fi
  actual="$(sha256_file "${stage_dir}/${archive_name}")"
  if [[ "$expected" != "$actual" ]]; then
    die "SHA-256 mismatch for ${archive_name} (expected ${expected}, got ${actual})"
  fi

  tar -xzf "${stage_dir}/${archive_name}" -C "$stage_dir"
  local extracted="" candidate
  while IFS= read -r candidate; do
    if [[ -n "$candidate" ]]; then
      extracted="$candidate"
      break
    fi
  done < <(find "$stage_dir" -maxdepth 3 -type f \( -name zpi -o -name zpi-nightly \))
  [[ -n "$extracted" ]] || die "Archive ${archive_name} did not contain a zpi binary"

  # Stage inside cache_dir, chmod before publish, and atomically rename into place.
  mkdir -p "$cache_dir"
  tmp_bin="$(mktemp "${cache_dir}/.zpi.tmp.XXXXXX")"
  cp "$extracted" "$tmp_bin"
  chmod 0755 "$tmp_bin"
  mv -f "$tmp_bin" "$bin_path"
  tmp_bin=""
  echo "$bin_path"
}

export_api_key_if_set() {
  local key="${ZPI_ACTION_API_KEY:-}"
  [[ -n "$key" ]] || return 0
  local prov="${ZPI_ACTION_PROVIDER:-}"
  if [[ -z "$prov" && "${ZPI_ACTION_MODEL:-}" == */* ]]; then
    prov="${ZPI_ACTION_MODEL%%/*}"
  fi
  case "$prov" in
    openai) export OPENAI_API_KEY="$key" ;;
    anthropic) export ANTHROPIC_API_KEY="$key" ;;
    gemini|google) export GEMINI_API_KEY="$key" ;;
    openrouter) export OPENROUTER_API_KEY="$key" ;;
    deepseek) export DEEPSEEK_API_KEY="$key" ;;
    groq) export GROQ_API_KEY="$key" ;;
    mistral) export MISTRAL_API_KEY="$key" ;;
    xai) export XAI_API_KEY="$key" ;;
    zai) export ZAI_API_KEY="$key" ;;
    minimax) export MINIMAX_API_KEY="$key" ;;
    "")
      die "api-key input requires provider (or model as PROVIDER/ID) so the key can be bound to the right environment variable"
      ;;
    *)
      die "Unsupported provider '$prov' for api-key input; pass the provider's API key via step env: instead"
      ;;
  esac
}

write_github_output() {
  local name="$1"
  local value="$2"
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  local delim
  delim="zpi_delim_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  {
    printf '%s<<%s\n' "$name" "$delim"
    printf '%s\n' "$value"
    printf '%s\n' "$delim"
  } >> "$GITHUB_OUTPUT"
}

if [[ "$MODE" != "print" && "$MODE" != "json" ]]; then
  die "mode must be 'print' or 'json', got: $MODE"
fi

NO_TOOLS="$(parse_bool "no-tools" "${ZPI_ACTION_NO_TOOLS:-false}")"
FAIL_ON_BUDGET="$(parse_bool "fail-on-budget-exceeded" "${ZPI_ACTION_FAIL_ON_BUDGET:-true}")"

PROMPT_TEXT="${ZPI_ACTION_PROMPT:-}"
PROMPT_FILE="${ZPI_ACTION_PROMPT_FILE:-}"
if [[ -n "$PROMPT_TEXT" && -n "$PROMPT_FILE" ]]; then
  die "Specify either prompt or prompt-file, not both"
fi
if [[ -n "$PROMPT_FILE" ]]; then
  [[ -f "$PROMPT_FILE" ]] || die "prompt-file does not exist: $PROMPT_FILE"
  [[ -s "$PROMPT_FILE" ]] || die "prompt-file is empty: $PROMPT_FILE"
elif [[ -z "$PROMPT_TEXT" ]]; then
  die "Either prompt or prompt-file must be non-empty"
fi

ZPI_BIN="$(resolve_and_install_binary)"
export_api_key_if_set
# Strip action-only secret inputs from child environment before invoking zpi.
unset ZPI_ACTION_GITHUB_TOKEN ZPI_ACTION_API_KEY

RUN_DIR="$(mktemp -d "${TEMP_ROOT}/zpi-run.XXXXXX")"
OUT_FILE="${RUN_DIR}/output.txt"
ERR_FILE="${RUN_DIR}/stderr.txt"
EVENTS_FILE=""
touch "$OUT_FILE"

PROMPT_STDIN_FILE=""
if [[ -n "$PROMPT_FILE" ]]; then
  PROMPT_STDIN_FILE="$PROMPT_FILE"
else
  PROMPT_STDIN_FILE="${RUN_DIR}/prompt.txt"
  printf '%s' "$PROMPT_TEXT" > "$PROMPT_STDIN_FILE"
fi

declare -a ARGS=("--no-session" "--mode" "$MODE")
[[ -n "${ZPI_ACTION_PROVIDER:-}" ]] && ARGS+=("--provider" "${ZPI_ACTION_PROVIDER}")
[[ -n "${ZPI_ACTION_MODEL:-}" ]] && ARGS+=("--model" "${ZPI_ACTION_MODEL}")
[[ -n "${ZPI_ACTION_ENDPOINT:-}" ]] && ARGS+=("--endpoint" "${ZPI_ACTION_ENDPOINT}")
[[ -n "${ZPI_ACTION_THINKING:-}" ]] && ARGS+=("--thinking" "${ZPI_ACTION_THINKING}")
[[ -n "${ZPI_ACTION_TOOLS:-}" ]] && ARGS+=("--tools" "${ZPI_ACTION_TOOLS}")
[[ -n "${ZPI_ACTION_EXCLUDE_TOOLS:-}" ]] && ARGS+=("--exclude-tools" "${ZPI_ACTION_EXCLUDE_TOOLS}")
if [[ "$NO_TOOLS" == "true" ]]; then
  ARGS+=("--no-tools")
fi
[[ -n "${ZPI_ACTION_SANDBOX:-}" ]] && ARGS+=("--sandbox" "${ZPI_ACTION_SANDBOX}")
[[ -n "${ZPI_ACTION_SANDBOX_NETWORK:-}" ]] && ARGS+=("--sandbox-network" "${ZPI_ACTION_SANDBOX_NETWORK}")
[[ -n "${ZPI_ACTION_PERMISSION_MODE:-}" ]] && ARGS+=("--permission-mode" "${ZPI_ACTION_PERMISSION_MODE}")
[[ -n "${ZPI_ACTION_MAX_TURNS:-}" ]] && ARGS+=("--max-turns" "${ZPI_ACTION_MAX_TURNS}")
[[ -n "${ZPI_ACTION_MAX_COST:-}" ]] && ARGS+=("--max-cost" "${ZPI_ACTION_MAX_COST}")
[[ -n "${ZPI_ACTION_TIMEOUT:-}" ]] && ARGS+=("--timeout" "${ZPI_ACTION_TIMEOUT}")
[[ -n "${ZPI_ACTION_OUTPUT_SCHEMA:-}" ]] && ARGS+=("--output-schema" "${ZPI_ACTION_OUTPUT_SCHEMA}")
[[ -n "${ZPI_ACTION_CWD:-}" ]] && ARGS+=("--cwd" "${ZPI_ACTION_CWD}")

# Pipe prompt over stdin (supports up to 1 MiB, avoiding Linux 128 KiB argv E2BIG and /proc cmdline exposure).
set +e
if [[ "$MODE" == "json" ]]; then
  EVENTS_FILE="${RUN_DIR}/events.jsonl"
  "$ZPI_BIN" "${ARGS[@]}" <"$PROMPT_STDIN_FILE" >"$EVENTS_FILE" 2>"$ERR_FILE"
  EXIT_CODE=$?
else
  "$ZPI_BIN" "${ARGS[@]}" <"$PROMPT_STDIN_FILE" >"$OUT_FILE" 2>"$ERR_FILE"
  EXIT_CODE=$?
fi
set -e

if [[ -s "$ERR_FILE" ]]; then
  cat "$ERR_FILE" >&2
fi

TERMINATION_REASON=""
ESTIMATED_COST=""

if [[ "$MODE" == "json" && -f "$EVENTS_FILE" ]] && command -v python3 >/dev/null 2>&1; then
  parsed_meta="$(python3 - "$EVENTS_FILE" "$OUT_FILE" <<'PY'
import json, sys
events_path, out_path = sys.argv[1], sys.argv[2]
deltas = []
last_assistant_text = None
structured = None
reason = ""
cost = ""
with open(events_path, "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except Exception:
            continue
        t = ev.get("type")
        if t == "provider_event":
            pe = ev.get("event")
            if pe == "start":
                deltas = []
            elif isinstance(pe, dict) and "text_delta" in pe and isinstance(pe["text_delta"], str):
                deltas.append(pe["text_delta"])
        elif t == "message_end":
            msg = ev.get("message") or {}
            if isinstance(msg, dict) and msg.get("role") == "assistant":
                parts = [
                    p["text"]
                    for p in msg.get("content", [])
                    if isinstance(p, dict) and isinstance(p.get("text"), str)
                ]
                if parts:
                    last_assistant_text = "".join(parts)
        elif t == "structured_output" and isinstance(ev.get("text"), str):
            structured = ev["text"]
        elif t == "agent_settled":
            if "estimated_cost_usd" in ev and ev["estimated_cost_usd"] is not None:
                cost = f"{float(ev['estimated_cost_usd']):.6f}"
        elif t == "error":
            if isinstance(ev.get("reason"), str):
                reason = ev["reason"]
            if "estimated_cost_usd" in ev and ev["estimated_cost_usd"] is not None:
                cost = f"{float(ev['estimated_cost_usd']):.6f}"
if structured is not None:
    final_text = structured
elif last_assistant_text is not None:
    final_text = last_assistant_text
else:
    final_text = "".join(deltas)
with open(out_path, "w", encoding="utf-8") as out:
    out.write(final_text)
print(reason)
print(cost)
PY
)"
  TERMINATION_REASON="$(printf '%s\n' "$parsed_meta" | sed -n '1p')"
  ESTIMATED_COST="$(printf '%s\n' "$parsed_meta" | sed -n '2p')"
fi

if [[ -z "$TERMINATION_REASON" ]]; then
  case "$EXIT_CODE" in
    0) TERMINATION_REASON="completed" ;;
    2) TERMINATION_REASON="configuration_error" ;;
    3) TERMINATION_REASON="cost_budget_exceeded" ;;
    124) TERMINATION_REASON="timeout" ;;
    *)
      if grep -qxF "zpi: TurnLimitExceeded" "$ERR_FILE" 2>/dev/null; then
        TERMINATION_REASON="turn_limit_exceeded"
      else
        TERMINATION_REASON="error"
      fi
      ;;
  esac
fi

# Cap inline GitHub Action output at 256 KiB on a UTF-8 boundary; full output is always in output-file.
INLINE_OUTPUT=""
if [[ -f "$OUT_FILE" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    INLINE_OUTPUT="$(python3 - "$OUT_FILE" <<'PY'
import sys
data = open(sys.argv[1], "rb").read(262144)
sys.stdout.write(data.decode("utf-8", errors="ignore"))
PY
)"
  else
    INLINE_OUTPUT="$(head -c 262144 "$OUT_FILE")"
  fi
fi

write_github_output "exit-code" "$EXIT_CODE"
write_github_output "termination-reason" "$TERMINATION_REASON"
write_github_output "output" "$INLINE_OUTPUT"
write_github_output "output-file" "$OUT_FILE"
write_github_output "events-file" "$EVENTS_FILE"
write_github_output "estimated-cost-usd" "$ESTIMATED_COST"

if [[ "$EXIT_CODE" -ne 0 ]]; then
  if [[ "$FAIL_ON_BUDGET" == "false" ]] && [[ "$TERMINATION_REASON" == "cost_budget_exceeded" || "$TERMINATION_REASON" == "timeout" || "$TERMINATION_REASON" == "turn_limit_exceeded" ]]; then
    echo "::warning::Zpi stopped early (${TERMINATION_REASON}, exit code ${EXIT_CODE}); continuing because fail-on-budget-exceeded=false" >&2
    exit 0
  fi
  exit "$EXIT_CODE"
fi
