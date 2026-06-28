#!/usr/bin/env bash
# Collect structured macOS workstation diagnostics for SignalForge.
set -euo pipefail

OUTPUT_PATH=""

usage() {
  cat <<'USAGE'
Collect a mac-diagnostics artifact for one macOS workstation.

Usage:
  ./collect-mac-diagnostics.sh [--output PATH]

Options:
  --output, -o PATH  Write artifact to PATH instead of an auto-generated file
  -h, --help         Show help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output|-o)
      OUTPUT_PATH="${2:?missing value after $1}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: collect-mac-diagnostics.sh requires macOS/Darwin" >&2
  exit 2
fi

sanitize_name() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9._-]+/-/g; s/^-+|-+$//g'
}

first_line() {
  "$@" 2>/dev/null | sed -n '1p' || true
}

command_output() {
  "$@" 2>/dev/null || true
}

boolean_state() {
  local raw
  raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  if [[ "$raw" == *"enabled"* || "$raw" == *" on"* || "$raw" == "on" || "$raw" == *"yes"* ]]; then
    printf 'On'
  elif [[ "$raw" == *"disabled"* || "$raw" == *" off"* || "$raw" == "off" || "$raw" == *"no"* ]]; then
    printf 'Off'
  else
    printf 'unknown'
  fi
}

firewall_state() {
  local raw
  raw="$(command_output /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate)"
  boolean_state "$raw"
}

stealth_state() {
  local raw
  raw="$(command_output /usr/libexec/ApplicationFirewall/socketfilterfw --getstealthmode)"
  boolean_state "$raw"
}

filevault_state() {
  local raw
  raw="$(command_output fdesetup status)"
  boolean_state "$raw"
}

remote_login_state() {
  local raw
  raw="$(command_output systemsetup -getremotelogin)"
  boolean_state "$raw"
}

remote_management_state() {
  local raw
  raw="$(command_output /System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart -status)"
  boolean_state "$raw"
}

brew_outdated_count() {
  if ! command -v brew >/dev/null 2>&1; then
    printf '0'
    return
  fi
  brew outdated --quiet 2>/dev/null | sed '/^[[:space:]]*$/d' | wc -l | tr -d '[:space:]'
}

root_disk_used_percent() {
  df -Pk / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}' || true
}

memory_pressure() {
  first_line memory_pressure | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

daily_cleanup_enrichment() {
  local report_path="${SIGNALFORGE_DAILY_CLEANUP_REPORT_PATH:-}"
  local reports_dir="${SIGNALFORGE_DAILY_CLEANUP_REPORTS_DIR:-${CODEX_HOME:-$HOME/.codex}/automations/daily-cleanup/reports}"
  local stale_hours="${SIGNALFORGE_DAILY_CLEANUP_STALE_HOURS:-36}"

REPORT_PATH="$report_path" REPORTS_DIR="$reports_dir" STALE_HOURS="$stale_hours" python3 - <<'PY'
import json
import os
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional


def emit(key: str, value: str) -> None:
    print(f"{key}: {value}")


def parse_iso(value: object) -> Optional[datetime]:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def compact_json(value: object) -> str:
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def derive_needs_review_summary(needs_review: object) -> dict[str, object]:
    empty = {
        "total": 0,
        "by_reason": {},
        "by_repo": {},
        "review_buckets": {
            "protected_outside_home": 0,
            "recent_or_unknown_age": 0,
            "missing_path_prune_candidate": 0,
            "stale_candidate": 0,
            "other": 0,
        },
        "priority_review_candidates": [],
    }

    if not isinstance(needs_review, list):
        return empty

    by_reason: dict[str, int] = {}
    by_repo: dict[str, int] = {}
    buckets = dict(empty["review_buckets"])
    review_candidates: list[dict[str, object]] = []

    for raw in needs_review:
        if not isinstance(raw, dict):
            continue
        reason = str(raw.get("reason") or "unknown")
        repo = str(raw.get("repo") or "<unknown>")
        by_reason[reason] = by_reason.get(reason, 0) + 1
        by_repo[repo] = by_repo.get(repo, 0) + 1

        if reason == "outside home":
            buckets["protected_outside_home"] += 1
        elif reason == "too recent or age unknown":
            buckets["recent_or_unknown_age"] += 1
        elif reason == "path missing; git worktree prune may be enough":
            buckets["missing_path_prune_candidate"] += 1
            review_candidates.append(
                {
                    "repo": repo,
                    "path": raw.get("path"),
                    "reason": reason,
                    "suggested_follow_up": "run git worktree prune in the owning repo",
                }
            )
        elif reason == "not clearly merged, upstream-gone temp, or stale temp work":
            buckets["stale_candidate"] += 1
            review_candidates.append(
                {
                    "repo": repo,
                    "path": raw.get("path"),
                    "reason": reason,
                    "age_days": raw.get("age_days"),
                    "upstream_gone": raw.get("upstream_gone"),
                    "suggested_follow_up": "review branch fate, then remove manually if confirmed obsolete",
                }
            )
        else:
            buckets["other"] += 1

    review_candidates.sort(
        key=lambda item: (
            0 if item.get("reason") == "not clearly merged, upstream-gone temp, or stale temp work" else 1,
            -(float(item.get("age_days") or 0)),
            str(item.get("path") or ""),
        )
    )

    return {
        "total": len(needs_review),
        "by_reason": dict(sorted(by_reason.items(), key=lambda item: (-item[1], item[0]))),
        "by_repo": dict(sorted(by_repo.items(), key=lambda item: (-item[1], item[0]))),
        "review_buckets": buckets,
        "priority_review_candidates": review_candidates[:10],
    }


report_path_raw = os.environ.get("REPORT_PATH", "").strip()
reports_dir_raw = os.environ.get("REPORTS_DIR", "").strip()
stale_hours_raw = os.environ.get("STALE_HOURS", "36").strip()

try:
    stale_hours = max(1.0, float(stale_hours_raw))
except ValueError:
    stale_hours = 36.0

report_path: Optional[Path] = Path(report_path_raw).expanduser() if report_path_raw else None
if report_path is None:
    reports_dir = Path(reports_dir_raw).expanduser()
    if reports_dir.is_dir():
      candidates = sorted(reports_dir.glob("*.json"), key=lambda path: path.stat().st_mtime, reverse=True)
      if candidates:
          report_path = candidates[0]

if report_path is None or not report_path.exists():
    emit("daily_cleanup_report_status", "missing")
    raise SystemExit(0)

try:
    report = json.loads(report_path.read_text(encoding="utf-8"))
    if not isinstance(report, dict):
        raise ValueError("report is not a JSON object")
except Exception as exc:
    emit("daily_cleanup_report_status", "invalid")
    emit("daily_cleanup_report_error", str(exc).splitlines()[0][:200])
    raise SystemExit(0)

finished_at = parse_iso(report.get("finished_at")) or parse_iso(report.get("started_at"))
if finished_at is None:
    finished_at = datetime.fromtimestamp(report_path.stat().st_mtime, tz=timezone.utc)

age_hours = max(0.0, (datetime.now(timezone.utc) - finished_at).total_seconds() / 3600)
status = "stale" if age_hours > stale_hours else "present"

cache_paths_removed = report.get("cache_paths_removed")
if isinstance(cache_paths_removed, list):
    removed_count = sum(
        1
        for item in cache_paths_removed
        if isinstance(item, dict) and item.get("status") in {"removed", "would_remove"}
    )
else:
    removed_count = 0

reclaimed_by_category = report.get("reclaimed_by_category")
if not isinstance(reclaimed_by_category, dict):
    reclaimed_by_category = {}

retained_large_stores = report.get("retained_large_stores")
if not isinstance(retained_large_stores, list):
    retained_large_stores = []
retained_large_stores = sorted(
    [
        {
            "path": item.get("path"),
            "size_bytes": item.get("size_bytes"),
            "reason": item.get("reason"),
        }
        for item in retained_large_stores
        if isinstance(item, dict)
    ],
    key=lambda item: -(int(item.get("size_bytes") or 0)),
)[:10]

summary = report.get("needs_review_summary")
if not isinstance(summary, dict):
    summary = derive_needs_review_summary(report.get("needs_review"))
else:
    summary = {
        "total": summary.get("total", 0),
        "by_reason": summary.get("by_reason", {}),
        "by_repo": summary.get("by_repo", {}),
        "review_buckets": summary.get("review_buckets", {}),
        "priority_review_candidates": list(summary.get("priority_review_candidates", []))[:10],
    }

initial_free = report.get("initial_free_space") if isinstance(report.get("initial_free_space"), dict) else {}
final_free = report.get("final_free_space") if isinstance(report.get("final_free_space"), dict) else {}
active_cache_skips = report.get("active_cache_skips")
worktrees_removed = report.get("worktrees_removed")
needs_review = report.get("needs_review")

emit("daily_cleanup_report_status", status)
emit("daily_cleanup_report_run_id", str(report.get("run_id") or report_path.stem))
emit("daily_cleanup_report_finished_at", finished_at.astimezone(timezone.utc).isoformat().replace("+00:00", "Z"))
emit("daily_cleanup_report_age_hours", f"{age_hours:.1f}")
emit("daily_cleanup_initial_free_bytes", str(initial_free.get("available_bytes") or ""))
emit("daily_cleanup_final_free_bytes", str(final_free.get("available_bytes") or ""))
emit("daily_cleanup_free_space_delta_bytes", str(report.get("free_space_delta_bytes") or 0))
emit("daily_cleanup_cache_paths_removed_count", str(removed_count))
emit("daily_cleanup_worktrees_removed_count", str(len(worktrees_removed) if isinstance(worktrees_removed, list) else 0))
emit("daily_cleanup_active_cache_skips_count", str(len(active_cache_skips) if isinstance(active_cache_skips, list) else 0))
emit("daily_cleanup_needs_review_count", str(len(needs_review) if isinstance(needs_review, list) else 0))
emit("daily_cleanup_reclaimed_by_category_json", compact_json(reclaimed_by_category))
emit("daily_cleanup_needs_review_summary_json", compact_json(summary))
emit("daily_cleanup_retained_large_stores_json", compact_json(retained_large_stores))
PY
}

listening_tcp_json() {
  if ! command -v lsof >/dev/null 2>&1; then
    printf '[]'
    return
  fi
  lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null |
    awk 'NR>1 {print $1 "\t" $2 "\t" $3 "\t" $8 "\t" $9}' |
    python3 -c '
import json, re, sys
import subprocess

path_cache = {}
signing_cache = {}

def executable_for_pid(pid):
    if pid in path_cache:
        return path_cache[pid]
    value = None
    if str(pid).isdigit():
        try:
            proc = subprocess.run(
                ["lsof", "-nP", "-p", str(pid), "-a", "-d", "txt", "-Fn"],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                timeout=2,
                check=False,
            )
            for line in proc.stdout.splitlines():
                if line.startswith("n/"):
                    value = line[1:]
                    break
        except Exception:
            value = None
    path_cache[pid] = value
    return value

def signing_for_path(path):
    if not path:
        return {"signed_by": None, "signing_authority": None, "apple_signed": False}
    if path in signing_cache:
        return signing_cache[path]
    authorities = []
    try:
        proc = subprocess.run(
            ["codesign", "-dv", "--verbose=4", path],
            text=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=3,
            check=False,
        )
        for line in proc.stderr.splitlines():
            if line.startswith("Authority="):
                authorities.append(line.split("=", 1)[1].strip())
    except Exception:
        authorities = []
    authority_text = " / ".join(authorities) if authorities else None
    apple_signed = any("Apple" in item or item == "Software Signing" for item in authorities)
    value = {
        "signed_by": authorities[0] if authorities else None,
        "signing_authority": authority_text,
        "apple_signed": apple_signed,
    }
    signing_cache[path] = value
    return value

rows = []
for line in sys.stdin:
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 5:
        continue
    command, pid, user, protocol, name = parts[:5]
    match = re.search(r"(?P<address>.+):(?P<port>[0-9*]+)$", name)
    executable = executable_for_pid(pid)
    signing = signing_for_path(executable)
    rows.append({
        "command": command,
        "pid": int(pid) if pid.isdigit() else pid,
        "user": user,
        "protocol": protocol,
        "address": match.group("address") if match else name,
        "port": int(match.group("port")) if match and match.group("port").isdigit() else (match.group("port") if match else None),
        "executable": executable,
        **signing,
    })
print(json.dumps(rows[:50], separators=(",", ":")))
'
}

HOSTNAME_VALUE="$(hostname 2>/dev/null || scutil --get ComputerName 2>/dev/null || echo unknown-mac)"
TS="$(date +%Y%m%d_%H%M%S)"
if [[ -z "$OUTPUT_PATH" ]]; then
  OUTPUT_PATH="./mac_diagnostics_$(sanitize_name "$HOSTNAME_VALUE")_${TS}.txt"
fi

OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
BUILD_VERSION="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"
KERNEL="$(uname -r 2>/dev/null || echo unknown)"
ARCH="$(uname -m 2>/dev/null || echo unknown)"
RUN_AS_ROOT="false"
if [[ "${EUID}" -eq 0 ]]; then
  RUN_AS_ROOT="true"
fi

{
  echo "=== mac-diagnostics ==="
  echo "hostname: ${HOSTNAME_VALUE}"
  echo "os_name: macOS"
  echo "os_version: ${OS_VERSION}"
  echo "build_version: ${BUILD_VERSION}"
  echo "kernel: ${KERNEL}"
  echo "architecture: ${ARCH}"
  echo "uptime: $(first_line uptime)"
  echo "current_user: $(id -un 2>/dev/null || echo unknown)"
  echo "ran_as_root: ${RUN_AS_ROOT}"
  echo "sip_status: $(csrutil status 2>/dev/null || echo unknown)"
  echo "filevault_status: $(filevault_state)"
  echo "firewall_state: $(firewall_state)"
  echo "remote_login: $(remote_login_state)"
  echo "remote_management: $(remote_management_state)"
  echo "stealth_mode: $(stealth_state)"
  echo "listening_tcp_json: $(listening_tcp_json)"
  echo "disk_root_used_percent: $(root_disk_used_percent)"
  echo "memory_pressure: $(memory_pressure)"
  echo "brew_outdated_count: $(brew_outdated_count)"
  echo "mdm_enrollment: unknown"
  daily_cleanup_enrichment
  echo "collected_at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
} > "$OUTPUT_PATH"

echo "Wrote $OUTPUT_PATH"
