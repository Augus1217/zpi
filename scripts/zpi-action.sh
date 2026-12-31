#!/bin/sh
set -eu

# Official runner for syuchua/zpi GitHub Action (action.yml).
# Written in strict POSIX sh so it passes `sh -n` across dash and macOS sh.
# All inputs arrive through ZPI_ACTION_* environment variables to prevent
# expression/shell injection.

REPO="${ZPI_ACTION_REPO:-syuchua/zpi}"
VERSION="${ZPI_ACTION_VERSION:-latest}"
BINARY_PATH="${ZPI_ACTION_BINARY_PATH:-}"
MODE="${ZPI_ACTION_MODE:-print}"
TEMP_ROOT="${RUNNER_TEMP:-/tmp}"

die() {
  printf '::error::%s\n' "$*" >&2
  exit 2
}

parse_bool() {
  _name="$1"
  _raw="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  case "$_raw" in
    true) printf '%s\n' "true" ;;
    false) printf '%s\n' "false" ;;
    *) die "${_name} must be 'true' or 'false', got: $2" ;;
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
  _os="$(uname -s)"
  _arch="$(uname -m)"
  case "$_os" in
    Linux)
      case "$_arch" in
        x86_64|amd64) printf '%s\n' "linux-x64-musl-headless" ;;
        aarch64|arm64) printf '%s\n' "linux-arm64-musl-headless" ;;
        *) die "Unsupported Linux architecture: $_arch" ;;
      esac
      ;;
    Darwin)
      case "$_arch" in
        arm64|aarch64) printf '%s\n' "macos-arm64" ;;
        x86_64) printf '%s\n' "macos-x64" ;;
        *) die "Unsupported macOS architecture: $_arch" ;;
      esac
      ;;
    *)
      die "Unsupported runner OS for zpi-action: $_os (use Linux or macOS runners)"
      ;;
  esac
}

curl_github() {
  _url="$1"
  _out="$2"
  if [ -n "${ZPI_ACTION_GITHUB_TOKEN:-}" ]; then
    curl -fsSL --retry 3 --retry-delay 2 \
      -H "Accept: application/vnd.github+json" \
      -H "User-Agent: zpi-action" \
      -H "Authorization: Bearer ${ZPI_ACTION_GITHUB_TOKEN}" \
      -o "$_out" "$_url"
  else
    curl -fsSL --retry 3 --retry-delay 2 \
      -H "Accept: application/vnd.github+json" \
      -H "User-Agent: zpi-action" \
      -o "$_out" "$_url"
  fi
}

resolve_and_install_binary() {
  if [ -n "$BINARY_PATH" ]; then
    [ -x "$BINARY_PATH" ] || die "binary-path is not executable: $BINARY_PATH"
    printf '%s\n' "$BINARY_PATH"
    return 0
  fi

  case "$VERSION" in
    ""|*[!0-9A-Za-z._+-]*)
      die "Invalid version string: $VERSION"
      ;;
  esac

  _meta_file=""
  _stage_dir=""
  _tmp_bin=""
  trap 'rm -f "${_meta_file:-}" "${_tmp_bin:-}"; rm -rf "${_stage_dir:-}"' EXIT

  _target="$(detect_target)"
  case "$VERSION" in
    latest)
      _api_url="https://api.github.com/repos/${REPO}/releases/latest"
      ;;
    nightly)
      _api_url="https://api.github.com/repos/${REPO}/releases/tags/nightly"
      ;;
    v*)
      _api_url="https://api.github.com/repos/${REPO}/releases/tags/${VERSION}"
      ;;
    *)
      _api_url="https://api.github.com/repos/${REPO}/releases/tags/v${VERSION}"
      ;;
  esac

  # BSD/macOS mktemp requires XXXXXX at the very end of the template.
  _meta_file="$(mktemp "${TEMP_ROOT}/zpi-release-meta.XXXXXX")"
  curl_github "$_api_url" "$_meta_file"

  if ! command -v python3 >/dev/null 2>&1; then
    die "python3 is required to parse GitHub release metadata"
  fi

  _parsed="$(python3 - "$_meta_file" "$_target" <<'PY'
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
  _release_version="$(printf '%s\n' "$_parsed" | sed -n '1p')"
  _archive_name="$(printf '%s\n' "$_parsed" | sed -n '2p')"
  _archive_url="$(printf '%s\n' "$_parsed" | sed -n '3p')"
  _sha_url="$(printf '%s\n' "$_parsed" | sed -n '4p')"

  _cache_root="${RUNNER_TOOL_CACHE:-${TEMP_ROOT}/zpi-cache}"
  _cache_dir="${_cache_root}/zpi/${_release_version}/${_target}"
  _bin_path="${_cache_dir}/zpi"
  if [ -x "$_bin_path" ]; then
    printf '%s\n' "$_bin_path"
    return 0
  fi

  _stage_dir="$(mktemp -d "${TEMP_ROOT}/zpi-dl.XXXXXX")"
  curl -fsSL --retry 3 --retry-delay 2 -o "${_stage_dir}/${_archive_name}" "$_archive_url"
  curl -fsSL --retry 3 --retry-delay 2 -o "${_stage_dir}/${_archive_name}.sha256" "$_sha_url"

  _expected="$(awk 'NR==1 {print $1}' "${_stage_dir}/${_archive_name}.sha256" | tr 'A-F' 'a-f' | tr -d '\r\n')"
  case "$_expected" in
    *[!0-9a-f]*) die "Invalid SHA-256 checksum file for ${_archive_name}" ;;
  esac
  if [ "${#_expected}" -ne 64 ]; then
    die "Invalid SHA-256 checksum file for ${_archive_name}"
  fi
  _actual="$(sha256_file "${_stage_dir}/${_archive_name}")"
  if [ "$_expected" != "$_actual" ]; then
    die "SHA-256 mismatch for ${_archive_name} (expected ${_expected}, got ${_actual})"
  fi

  tar -xzf "${_stage_dir}/${_archive_name}" -C "$_stage_dir"
  _extracted="$(find "$_stage_dir" -maxdepth 3 -type f \( -name zpi -o -name zpi-nightly \) | sed -n '1p')"
  [ -n "$_extracted" ] || die "Archive ${_archive_name} did not contain a zpi binary"

  # Stage inside _cache_dir, chmod before publish, and atomically rename into place.
  mkdir -p "$_cache_dir"
  _tmp_bin="$(mktemp "${_cache_dir}/.zpi.tmp.XXXXXX")"
  cp "$_extracted" "$_tmp_bin"
  chmod 0755 "$_tmp_bin"
  mv -f "$_tmp_bin" "$_bin_path"
  _tmp_bin=""
  printf '%s\n' "$_bin_path"
}

export_api_key_if_set() {
  _key="${ZPI_ACTION_API_KEY:-}"
  [ -n "$_key" ] || return 0
  _prov="${ZPI_ACTION_PROVIDER:-}"
  if [ -z "$_prov" ]; then
    case "${ZPI_ACTION_MODEL:-}" in
      */*) _prov="${ZPI_ACTION_MODEL%%/*}" ;;
    esac
  fi
  case "$_prov" in
    openai) export OPENAI_API_KEY="$_key" ;;
    anthropic) export ANTHROPIC_API_KEY="$_key" ;;
    gemini|google) export GEMINI_API_KEY="$_key" ;;
    openrouter) export OPENROUTER_API_KEY="$_key" ;;
    deepseek) export DEEPSEEK_API_KEY="$_key" ;;
    groq) export GROQ_API_KEY="$_key" ;;
    mistral) export MISTRAL_API_KEY="$_key" ;;
    xai) export XAI_API_KEY="$_key" ;;
    zai) export ZAI_API_KEY="$_key" ;;
    minimax) export MINIMAX_API_KEY="$_key" ;;
    "")
      die "api-key input requires provider (or model as PROVIDER/ID) so the key can be bound to the right environment variable"
      ;;
    *)
      die "Unsupported provider '$_prov' for api-key input; pass the provider's API key via step env: instead"
      ;;
  esac
}

write_github_output() {
  _name="$1"
  _value="$2"
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  _delim="zpi_delim_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  {
    printf '%s<<%s\n' "$_name" "$_delim"
    printf '%s\n' "$_value"
    printf '%s\n' "$_delim"
  } >> "$GITHUB_OUTPUT"
}

if [ "$MODE" != "print" ] && [ "$MODE" != "json" ]; then
  die "mode must be 'print' or 'json', got: $MODE"
fi

NO_TOOLS="$(parse_bool "no-tools" "${ZPI_ACTION_NO_TOOLS:-false}")"
FAIL_ON_BUDGET="$(parse_bool "fail-on-budget-exceeded" "${ZPI_ACTION_FAIL_ON_BUDGET:-true}")"

PROMPT_TEXT="${ZPI_ACTION_PROMPT:-}"
PROMPT_FILE="${ZPI_ACTION_PROMPT_FILE:-}"
if [ -n "$PROMPT_TEXT" ] && [ -n "$PROMPT_FILE" ]; then
  die "Specify either prompt or prompt-file, not both"
fi
if [ -n "$PROMPT_FILE" ]; then
  [ -f "$PROMPT_FILE" ] || die "prompt-file does not exist: $PROMPT_FILE"
  [ -s "$PROMPT_FILE" ] || die "prompt-file is empty: $PROMPT_FILE"
elif [ -z "$PROMPT_TEXT" ]; then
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

if [ -n "$PROMPT_FILE" ]; then
  PROMPT_STDIN_FILE="$PROMPT_FILE"
else
  PROMPT_STDIN_FILE="${RUN_DIR}/prompt.txt"
  printf '%s' "$PROMPT_TEXT" > "$PROMPT_STDIN_FILE"
fi

set -- --no-session --mode "$MODE"
[ -n "${ZPI_ACTION_PROVIDER:-}" ] && set -- "$@" --provider "${ZPI_ACTION_PROVIDER}"
[ -n "${ZPI_ACTION_MODEL:-}" ] && set -- "$@" --model "${ZPI_ACTION_MODEL}"
[ -n "${ZPI_ACTION_ENDPOINT:-}" ] && set -- "$@" --endpoint "${ZPI_ACTION_ENDPOINT}"
[ -n "${ZPI_ACTION_THINKING:-}" ] && set -- "$@" --thinking "${ZPI_ACTION_THINKING}"
[ -n "${ZPI_ACTION_TOOLS:-}" ] && set -- "$@" --tools "${ZPI_ACTION_TOOLS}"
[ -n "${ZPI_ACTION_EXCLUDE_TOOLS:-}" ] && set -- "$@" --exclude-tools "${ZPI_ACTION_EXCLUDE_TOOLS}"
if [ "$NO_TOOLS" = "true" ]; then
  set -- "$@" --no-tools
fi
[ -n "${ZPI_ACTION_SANDBOX:-}" ] && set -- "$@" --sandbox "${ZPI_ACTION_SANDBOX}"
[ -n "${ZPI_ACTION_SANDBOX_NETWORK:-}" ] && set -- "$@" --sandbox-network "${ZPI_ACTION_SANDBOX_NETWORK}"
[ -n "${ZPI_ACTION_PERMISSION_MODE:-}" ] && set -- "$@" --permission-mode "${ZPI_ACTION_PERMISSION_MODE}"
[ -n "${ZPI_ACTION_MAX_TURNS:-}" ] && set -- "$@" --max-turns "${ZPI_ACTION_MAX_TURNS}"
[ -n "${ZPI_ACTION_MAX_COST:-}" ] && set -- "$@" --max-cost "${ZPI_ACTION_MAX_COST}"
[ -n "${ZPI_ACTION_TIMEOUT:-}" ] && set -- "$@" --timeout "${ZPI_ACTION_TIMEOUT}"
[ -n "${ZPI_ACTION_OUTPUT_SCHEMA:-}" ] && set -- "$@" --output-schema "${ZPI_ACTION_OUTPUT_SCHEMA}"
[ -n "${ZPI_ACTION_CWD:-}" ] && set -- "$@" --cwd "${ZPI_ACTION_CWD}"

# Pipe prompt over stdin (supports up to 1 MiB, avoiding Linux 128 KiB argv E2BIG and /proc cmdline exposure).
set +e
if [ "$MODE" = "json" ]; then
  EVENTS_FILE="${RUN_DIR}/events.jsonl"
  "$ZPI_BIN" "$@" <"$PROMPT_STDIN_FILE" >"$EVENTS_FILE" 2>"$ERR_FILE"
  EXIT_CODE=$?
else
  "$ZPI_BIN" "$@" <"$PROMPT_STDIN_FILE" >"$OUT_FILE" 2>"$ERR_FILE"
  EXIT_CODE=$?
fi
set -e

if [ -s "$ERR_FILE" ]; then
  cat "$ERR_FILE" >&2
fi

TERMINATION_REASON=""
ESTIMATED_COST=""

if [ "$MODE" = "json" ] && [ -f "$EVENTS_FILE" ] && command -v python3 >/dev/null 2>&1; then
  PARSED_META="$(python3 - "$EVENTS_FILE" "$OUT_FILE" <<'PY'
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
  TERMINATION_REASON="$(printf '%s\n' "$PARSED_META" | sed -n '1p')"
  ESTIMATED_COST="$(printf '%s\n' "$PARSED_META" | sed -n '2p')"
fi

if [ -z "$TERMINATION_REASON" ]; then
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
if [ -f "$OUT_FILE" ]; then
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

if [ "$EXIT_CODE" -ne 0 ]; then
  if [ "$FAIL_ON_BUDGET" = "false" ] && { [ "$TERMINATION_REASON" = "cost_budget_exceeded" ] || [ "$TERMINATION_REASON" = "timeout" ] || [ "$TERMINATION_REASON" = "turn_limit_exceeded" ]; }; then
    printf '::warning::Zpi stopped early (%s, exit code %s); continuing because fail-on-budget-exceeded=false\n' "$TERMINATION_REASON" "$EXIT_CODE" >&2
    exit 0
  fi
  exit "$EXIT_CODE"
fi
