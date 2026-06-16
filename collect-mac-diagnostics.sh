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
  echo "collected_at: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
} > "$OUTPUT_PATH"

echo "Wrote $OUTPUT_PATH"
