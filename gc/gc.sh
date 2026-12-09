#!/usr/bin/env bash
# Garbage-collect filelogs: compress, apply retention, enforce caps.
# Safe to run concurrently with Vector — never touches today's open file.

set -eo pipefail
[[ $DOKKU_TRACE ]] && set -x

PLUGIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../config
source "$PLUGIN_ROOT/config"
# shellcheck source=../functions
source "$PLUGIN_ROOT/functions"

# Minimum mtime age (minutes) before compressing a yesterday-or-older .log
# Ensures Vector has closed its file descriptor for that day.
GRACE_MINUTES="${FILELOGS_GC_GRACE_MINUTES:-120}"

# Failures that must not stop the run (other apps and the disk-pressure
# watchdog still need their turn) are counted here; main exits non-zero
# at the end so the systemd unit fails loudly instead of looking healthy.
GC_ERRORS=0

gc_error() {
  echo "filelogs: ERROR $*" >&2
  GC_ERRORS=$((GC_ERRORS + 1))
}

# Placeholder for "no daily file to protect". Never matches a real name.
GC_NO_PROTECT=".filelogs-no-protect"

gc_file_past_grace() {
  # 0 if <file> exists and was last written more than GRACE_MINUTES ago.
  local f="$1"
  [[ -f "$f" ]] || return 1
  [[ -n "$(find "$f" -mmin +"$GRACE_MINUTES" -print 2>/dev/null)" ]]
}

gc_gzip_file() {
  # gzip refuses to overwrite. A same-named .gz exists when a day's file
  # was closed, compressed and then reopened (rotation switched twice in
  # one day); compress to a numbered sibling instead of failing forever.
  local f="$1" n=1 target
  if [[ ! -e "$f.gz" ]]; then
    gzip -q -- "$f"
    return
  fi
  while [[ -e "${f%.log}.$n.log.gz" ]]; do
    n=$((n + 1))
  done
  target="${f%.log}.$n.log.gz"
  if gzip -q -c -- "$f" > "$target"; then
    rm -f -- "$f"
  else
    rm -f -- "$target"
    return 1
  fi
}

gc_compress_old_logs() {
  local dir="$1" today_name="$2" hour_name="$3" compress="$4"
  [[ "$compress" != "true" ]] && return 0

  local f
  while IFS= read -r -d '' f; do
    if ! gc_gzip_file "$f"; then
      gc_error "failed to compress $f"
    fi
  done < <(find "$dir" -maxdepth 1 -type f -name "*.log" \
             ! -name "$today_name" ! -name "$hour_name" \
             -mmin +"$GRACE_MINUTES" -print0)
}

gc_apply_retention() {
  local dir="$1" today_name="$2" hour_name="$3" retention="$4"

  # Older than retention: delete both .log and .log.gz, skip today.
  if ! find "$dir" -maxdepth 1 -type f \
       \( -name "*.log" -o -name "*.log.gz" \) \
       ! -name "$today_name" ! -name "$hour_name" \
       -mtime +"$retention" -delete; then
    gc_error "retention sweep failed in $dir"
  fi
}

gc_try_downgrade() {
  # filelogs_downgrade_rotation: 0 done, 1 no-op, 2 failed. Only a real
  # failure counts as an error.
  local app="$1" rc=0
  filelogs_downgrade_rotation "$app" || rc=$?
  if (( rc == 2 )); then
    GC_ERRORS=$((GC_ERRORS + 1))
  fi
  return 0
}

# Delete oldest rotated files until $1 (dir) is <= $2 (max bytes).
# Never deletes today's open file.
gc_enforce_cap() {
  local dir="$1" max_bytes="$2" today_name="$3" hour_name="$4"
  local total

  total=$(filelogs_dir_bytes "$dir")
  while [[ -n "$total" ]] && (( total > max_bytes )); do
    local oldest
    oldest=$(filelogs_oldest_file "$dir" \
               \( -name "*.log.gz" -o -name "*.log" \) \
               ! -name "$today_name" ! -name "$hour_name")

    [[ -z "$oldest" ]] && break
    rm -f -- "$oldest"
    total=$(filelogs_dir_bytes "$dir")
  done
}

gc_check_current_log_size() {
  # Warn when the currently-open log exceeds max-current-log-bytes. If
  # pressure-auto-downgrade is true, downgrade rotation daily->hourly
  # to force Vector to close the oversized fd and open a smaller one.
  # Once the closed daily file is past the grace window, gc_app stops
  # protecting it and it is compressed / trimmed like any rotated file.
  local app="$1"
  local cap_raw cap_bytes size
  cap_raw=$(filelogs_get_value "$app" max-current-log-bytes)
  [[ -z "$cap_raw" || "$cap_raw" == "0" ]] && return 0

  cap_bytes=$(filelogs_human_to_bytes "$cap_raw")
  size=$(filelogs_current_log_bytes "$app")
  (( size <= cap_bytes )) && return 0

  echo "filelogs: $app current log ${size}B exceeds cap ${cap_bytes}B ($cap_raw)" >&2

  local auto
  auto=$(filelogs_get_value --global pressure-auto-downgrade)
  [[ "$auto" == "true" ]] || return 0

  gc_try_downgrade "$app"
}

gc_app() {
  local app="$1"
  local dir="$FILELOGS_LOG_ROOT/$app"
  [[ -d "$dir" ]] || return 0

  # Size-trigger runs first so a downgrade (which re-emits the Vector
  # DSN) happens before retention/cap scans rely on the current-log
  # filename. The downgrade helper is a no-op if rotation != daily.
  gc_check_current_log_size "$app"

  # Protect both possible "current" names regardless of the app's
  # rotation setting, so mid-flight rotation switches stay safe.
  local today_name hour_name
  today_name="$(filelogs_today).log"
  hour_name="$(filelogs_current_hour).log"

  # One exception: Vector was told to write hourly files (applied, not
  # merely configured) AND today's daily file has not been written for
  # the whole grace window. That file is closed — typically the
  # oversized log a rotation downgrade just moved away from — and
  # keeping it protected until midnight would defeat the downgrade.
  if [[ "$(filelogs_applied_rotation "$app")" == "hourly" ]] \
     && gc_file_past_grace "$dir/$today_name"; then
    today_name="$GC_NO_PROTECT"
  fi

  local retention compress max_bytes
  retention=$(filelogs_get_value "$app" retention-days)
  compress=$(filelogs_get_value "$app" compress)
  max_bytes=$(filelogs_human_to_bytes "$(filelogs_get_value "$app" max-app-bytes)")

  gc_compress_old_logs "$dir" "$today_name" "$hour_name" "$compress"
  gc_apply_retention "$dir" "$today_name" "$hour_name" "$retention"
  gc_enforce_cap "$dir" "$max_bytes" "$today_name" "$hour_name"
}

gc_global() {
  local max_total total
  max_total=$(filelogs_human_to_bytes "$(filelogs_get_value --global max-total-bytes)")
  total=$(filelogs_dir_bytes "$FILELOGS_LOG_ROOT")

  local today_name hour_name
  today_name="$(filelogs_today).log"
  hour_name="$(filelogs_current_hour).log"

  while [[ -n "$total" ]] && (( total > max_total )); do
    local oldest
    oldest=$(filelogs_oldest_file_recursive "$FILELOGS_LOG_ROOT" \
               \( -name "*.log.gz" -o -name "*.log" \) \
               ! -name "$today_name" ! -name "$hour_name")

    [[ -z "$oldest" ]] && break

    rm -f -- "$oldest"
    total=$(filelogs_dir_bytes "$FILELOGS_LOG_ROOT")
  done
}

# Disk-pressure watchdog. Runs last so it catches any shortfall left
# after retention + per-app + global caps. Trims oldest rotated files
# (never today's open .log) until free% >= threshold or nothing left.
gc_disk_pressure() {
  local threshold
  threshold=$(filelogs_get_value --global min-free-disk-percent)

  local free_pct
  free_pct=$(filelogs_free_percent "$FILELOGS_LOG_ROOT")

  [[ -z "$threshold" || "$threshold" -eq 0 ]] && return 0
  (( free_pct >= threshold )) && return 0

  echo "filelogs: disk pressure free=${free_pct}% threshold=${threshold}% — trimming" >&2

  local today_name hour_name
  today_name="$(filelogs_today).log"
  hour_name="$(filelogs_current_hour).log"

  while (( free_pct < threshold )); do
    local oldest
    oldest=$(filelogs_oldest_file_recursive "$FILELOGS_LOG_ROOT" \
               \( -name "*.log.gz" -o -name "*.log" \) \
               ! -name "$today_name" ! -name "$hour_name")
    [[ -z "$oldest" ]] && break
    rm -f -- "$oldest"
    free_pct=$(filelogs_free_percent "$FILELOGS_LOG_ROOT")
  done

  # Still under pressure after exhausting rotated files? The current
  # open .log is the only remaining culprit. If the operator opted in
  # via pressure-auto-downgrade, switch every daily app to hourly so
  # Vector closes the oversized daily fd. Next GC tick can then reclaim
  # the closed file via normal retention/compression paths.
  if (( free_pct < threshold )); then
    local auto
    auto=$(filelogs_get_value --global pressure-auto-downgrade)
    if [[ "$auto" == "true" ]]; then
      echo "filelogs: pressure persists post-trim — downgrading daily apps" >&2
      local d app
      for d in "$FILELOGS_LOG_ROOT"/*/; do
        [[ -d "$d" ]] || continue
        app=$(basename "$d")
        gc_try_downgrade "$app"
      done
    fi
  fi

  echo "filelogs: disk pressure post-trim free=${free_pct}%" >&2
}

main() {
  [[ -d "$FILELOGS_LOG_ROOT" ]] || exit 0

  local d
  for d in "$FILELOGS_LOG_ROOT"/*/; do
    [[ -d "$d" ]] || continue
    gc_app "$(basename "$d")"
  done

  gc_global
  gc_disk_pressure

  if (( GC_ERRORS > 0 )); then
    echo "filelogs: gc finished with $GC_ERRORS error(s)" >&2
    exit 1
  fi
}

main "$@"
