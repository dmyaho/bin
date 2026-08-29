#!/usr/bin/env bash
#
# device-log-scan.sh
#
# Scan the last N days of this device for warning/error-style messages in:
#   - the system journal
#   - the per-user journal
#   - kernel messages
#   - Docker JSON log files for the rootless and rootful engines
#
# Usage:
#   device-log-scan.sh
#   device-log-scan.sh --days 7
#   device-log-scan.sh --journal-only
#   device-log-scan.sh --docker-only

set -Eeuo pipefail

DAYS=3
SCAN_JOURNAL=1
SCAN_DOCKER=1
OUTDIR="/tmp"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
OUTFILE=""
PATTERN='error|warn|warning|critical|fatal|panic|failed|failure|denied|permission|timeout|corrupt'

usage() {
  cat <<'EOF'
Usage: device-log-scan.sh [options]

Options:
  --days N         Look back N days. Default: 3
  --journal-only   Only scan the journal and kernel messages.
  --docker-only    Only scan Docker JSON log files.
  -h, --help      Show this help.

The script prints matching lines to the terminal and saves the same output
under /tmp/.
EOF
}

while (($#)); do
  case "$1" in
    --days)
      shift
      [[ $# -gt 0 ]] || { echo "ERROR: --days requires a number." >&2; exit 2; }
      DAYS="$1"
      ;;
    --journal-only)
      SCAN_JOURNAL=1
      SCAN_DOCKER=0
      ;;
    --docker-only)
      SCAN_JOURNAL=0
      SCAN_DOCKER=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [[ -z "${HOME:-}" || ! -d "$HOME" ]]; then
  echo "ERROR: HOME is not set to a valid directory." >&2
  exit 1
fi

if ! [[ "$DAYS" =~ ^[0-9]+$ ]] || [[ "$DAYS" -lt 1 ]]; then
  echo "ERROR: --days must be a positive integer." >&2
  exit 2
fi

mkdir -p "$OUTDIR"
OUTFILE="$(mktemp "$OUTDIR/device-log-scan_${TIMESTAMP}_XXXXXX.log")"

# Mirror everything to the terminal and a timestamped report file.
exec > >(tee -a "$OUTFILE") 2>&1

since="$(date --date="$DAYS days ago" --iso-8601=seconds 2>/dev/null || date --date="$DAYS days ago")"
since_utc="$(date --utc --date="$DAYS days ago" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date --utc '+%Y-%m-%dT%H:%M:%SZ')"

scan_stream() {
  local title="$1"
  shift

  echo "== $title =="
  local matches
  matches="$("$@" 2>/dev/null | grep -Ei --color=never "$PATTERN" || true)"

  if [[ -n "$matches" ]]; then
    printf '%s\n' "$matches"
  else
    echo "No matches."
  fi

  echo
}

scan_journal_scope() {
  local title="$1"
  shift

  if ! command -v journalctl >/dev/null 2>&1; then
    echo "== $title =="
    echo "journalctl is not available."
    echo
    return 1
  fi

  scan_stream "$title" journalctl "$@" --since "$since" --no-pager -o short-iso
}

scan_docker_root() {
  local label="$1"
  local root="$2"

  echo "== Docker JSON logs: $label =="

  if [[ ! -d "$root" ]]; then
    echo "No Docker log directory found at $root."
    echo
    return 0
  fi

  local log_files=()
  while IFS= read -r -d '' file; do
    log_files+=("$file")
  done < <(find "$root" -type f -name '*-json.log' -print0 2>/dev/null)

  if ((${#log_files[@]} == 0)); then
    echo "No Docker JSON log files were found under $root."
    echo
    return 0
  fi

  local file matches any_matches=0
  for file in "${log_files[@]}"; do
    matches="$(
      awk -v since="$since_utc" -v pattern="$PATTERN" '
        BEGIN {
          IGNORECASE = 1
        }
        function strip_fraction(ts) {
          sub(/\..*/, "", ts)
          return ts
        }
        {
          if (match($0, /"time":"([^"]+)"/, t)) {
            ts = strip_fraction(t[1])
            if (ts >= since && tolower($0) ~ pattern) {
              print FILENAME ":" NR ":" $0
            }
          }
        }
      ' "$file" 2>/dev/null || true
    )"

    if [[ -n "$matches" ]]; then
      any_matches=1
      echo "-- $file --"
      printf '%s\n' "$matches"
      echo
    fi
  done

  if [[ "$any_matches" -eq 0 ]]; then
    echo "No matches."
    echo
  fi
}

scan_docker_logs() {
  echo "== Docker JSON logs =="
  echo
  scan_docker_root "rootless" "$HOME/.local/share/docker/containers"
  scan_docker_root "rootful" "/var/lib/docker/containers"
}

echo "Device log scan"
echo "Started: $(date --iso-8601=seconds 2>/dev/null || date)"
echo "Looking back: $DAYS day(s)"
echo "Since: $since"
echo "Pattern: $PATTERN"
echo "Report: $OUTFILE"
echo

if [[ "$SCAN_JOURNAL" -eq 1 ]]; then
  scan_journal_scope "System journal" --system || true
  scan_journal_scope "User journal" --user || true
  scan_journal_scope "Kernel journal" -k || true
fi

if [[ "$SCAN_DOCKER" -eq 1 ]]; then
  scan_docker_logs || true
fi

echo "Scan complete."
echo "Output saved to: $OUTFILE"
