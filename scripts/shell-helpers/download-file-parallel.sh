#!/usr/bin/env bash
# Shared download helpers for installer-style shell scripts.
# Source this file to use download_file and download_file_parallel.

set -euo pipefail

DOWNLOADER="${DOWNLOADER:-}"

_detect_downloader() {
  if command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
    return 0
  fi
  if command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
    return 0
  fi
  echo "ERROR: Missing downloader (curl or wget required)" >&2
  return 1
}

download_file() {
  local url="$1"
  local output="$2"

  if [[ -z "$DOWNLOADER" ]]; then
    _detect_downloader
  fi

  if [[ "$DOWNLOADER" == "curl" ]]; then
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 1 --retry-connrefused -o "$output" "$url"
    return
  fi

  wget -q --https-only --secure-protocol=TLSv1_2 --tries=3 --timeout=20 -O "$output" "$url"
}

_last_header_value() {
  local header_file="$1"
  local header_name="$2"
  awk -v name="$header_name" '
    BEGIN { value = "" }
    index($0, ":") {
      key = substr($0, 1, index($0, ":") - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      if (tolower(key) == tolower(name)) {
        value = substr($0, index($0, ":") + 1)
        gsub(/^[[:space:]]+|[[:space:]\r]+$/, "", value)
      }
    }
    END { print value }
  ' "$header_file"
}

_server_supports_ranges() {
  local url="$1"
  local head_headers="$2"
  local accept_ranges=""
  local probe=""
  local status=""

  accept_ranges="$(_last_header_value "$head_headers" "Accept-Ranges")"
  accept_ranges="$(printf '%s' "$accept_ranges" | tr '[:upper:]' '[:lower:]')"
  if [[ "$accept_ranges" == "bytes" ]]; then
    return 0
  fi

  probe="$(mktemp)"
  status="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 1 --retry-delay 1 \
    -r 0-0 -w '%{http_code}' -o "$probe" "$url" 2>/dev/null || true)"
  rm -f "$probe"

  [[ "$status" == "206" ]]
}

download_file_parallel() {
  local url="$1"
  local output="$2"
  local chunk_count="${3:-4}"
  local headers=""
  local content_length=""
  local tmpdir=""
  local chunk_size=""
  local start=""
  local end=""
  local i=""
  local pid=""
  local failed=0
  local pids=()

  if [[ -z "$DOWNLOADER" ]]; then
    _detect_downloader
  fi

  # Parallel range downloads rely on curl status introspection. Fall back safely
  # rather than guessing when curl is unavailable.
  if [[ "$DOWNLOADER" != "curl" ]]; then
    download_file "$url" "$output"
    return
  fi

  headers="$(mktemp)"
  if ! curl -fsSLI --proto '=https' --tlsv1.2 --retry 3 --retry-delay 1 --retry-connrefused \
    -D "$headers" -o /dev/null "$url"; then
    rm -f "$headers"
    download_file "$url" "$output"
    return
  fi

  content_length="$(_last_header_value "$headers" "Content-Length")"
  if [[ ! "$content_length" =~ ^[0-9]+$ || "$content_length" -le 0 ]]; then
    rm -f "$headers"
    download_file "$url" "$output"
    return
  fi

  if ! _server_supports_ranges "$url" "$headers"; then
    rm -f "$headers"
    download_file "$url" "$output"
    return
  fi
  rm -f "$headers"

  if [[ ! "$chunk_count" =~ ^[0-9]+$ || "$chunk_count" -lt 1 ]]; then
    chunk_count=1
  fi
  if [[ "$chunk_count" -gt "$content_length" ]]; then
    chunk_count="$content_length"
  fi

  tmpdir="$(mktemp -d)"
  chunk_size=$(((content_length + chunk_count - 1) / chunk_count))

  for ((i = 0; i < chunk_count; i++)); do
    start=$((i * chunk_size))
    end=$((start + chunk_size - 1))
    if [[ "$end" -ge "$content_length" ]]; then
      end=$((content_length - 1))
    fi

    (
      local status=""
      status="$(curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 1 --retry-connrefused \
        -r "${start}-${end}" -w '%{http_code}' -o "${tmpdir}/part-${i}" "$url" 2>/dev/null || true)"
      if [[ "$status" != "206" ]]; then
        echo "ERROR: expected HTTP 206 for byte range ${start}-${end}, got ${status:-curl failure}" >&2
        exit 1
      fi
    ) &
    pids+=("$!")
  done

  for pid in "${pids[@]}"; do
    if ! wait "$pid"; then
      failed=1
    fi
  done

  if [[ "$failed" -ne 0 ]]; then
    rm -rf "$tmpdir"
    return 1
  fi

  : >"$output"
  for ((i = 0; i < chunk_count; i++)); do
    cat "${tmpdir}/part-${i}" >>"$output"
  done

  local actual_size=""
  actual_size="$(wc -c <"$output" | tr -d '[:space:]')"
  rm -rf "$tmpdir"

  if [[ "$actual_size" != "$content_length" ]]; then
    echo "ERROR: downloaded size mismatch (expected ${content_length}, got ${actual_size})" >&2
    return 1
  fi
}
