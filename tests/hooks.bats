#!/usr/bin/env bats

load test_helper

setup() {
  setup_plugin_env
  source_plugin
}

@test "post-delete: removes app log and config dirs" {
  mkdir -p "$FILELOGS_LOG_ROOT/myapp" "$FILELOGS_CONFIG_ROOT/apps/myapp"
  echo "x" > "$FILELOGS_LOG_ROOT/myapp/data.log"
  echo 1 > "$FILELOGS_CONFIG_ROOT/apps/myapp/enabled"

  run_trigger post-delete myapp
  [ "$status" -eq 0 ]
  [ ! -d "$FILELOGS_LOG_ROOT/myapp" ]
  [ ! -d "$FILELOGS_CONFIG_ROOT/apps/myapp" ]
}

@test "post-delete: no-op on empty arg" {
  run_trigger post-delete
  [ "$status" -eq 0 ]
}

@test "post-create: auto-enable=true runs enable" {
  filelogs_set_value --global auto-enable true

  run_trigger post-create newapp
  [ "$status" -eq 0 ]
  assert_dokku_called_with "logs:set newapp vector-sink"
  [ -f "$FILELOGS_CONFIG_ROOT/apps/newapp/enabled" ]
}

@test "post-create: auto-enable=false does not run enable" {
  run_trigger post-create newapp
  [ "$status" -eq 0 ]
  refute_dokku_called
  [ ! -f "$FILELOGS_CONFIG_ROOT/apps/newapp/enabled" ]
}

@test "post-app-rename: moves log and config dirs" {
  mkdir -p "$FILELOGS_LOG_ROOT/old" "$FILELOGS_CONFIG_ROOT/apps/old"
  echo "x" > "$FILELOGS_LOG_ROOT/old/file.log"
  echo 7 > "$FILELOGS_CONFIG_ROOT/apps/old/retention-days"

  run_trigger post-app-rename old new
  [ "$status" -eq 0 ]
  [ -f "$FILELOGS_LOG_ROOT/new/file.log" ]
  [ "$(cat "$FILELOGS_CONFIG_ROOT/apps/new/retention-days")" = "7" ]
  [ ! -d "$FILELOGS_LOG_ROOT/old" ]
}

@test "post-app-rename: re-issues logs:set when new app is enabled" {
  mkdir -p "$FILELOGS_CONFIG_ROOT/apps/old"
  echo 1 > "$FILELOGS_CONFIG_ROOT/apps/old/enabled"

  run_trigger post-app-rename old new
  [ "$status" -eq 0 ]
  assert_dokku_called_with "logs:set new vector-sink"
}

@test "post-delete: refuses path-traversal app names" {
  # Nest the roots so a traversal would only ever hit the per-test tmp dir.
  export FILELOGS_LOG_ROOT="$BATS_TEST_TMPDIR/sandbox/logs"
  export FILELOGS_CONFIG_ROOT="$BATS_TEST_TMPDIR/sandbox/config"
  mkdir -p "$FILELOGS_LOG_ROOT/keep" "$FILELOGS_CONFIG_ROOT/apps/keep"
  echo x > "$BATS_TEST_TMPDIR/sandbox/sentinel"

  mkdir -p "$BATS_TEST_TMPDIR/sandbox/sibling"

  run_trigger post-delete "../sibling"
  [ "$status" -eq 0 ]
  run_trigger post-delete ..
  run_trigger post-delete .
  [ -d "$BATS_TEST_TMPDIR/sandbox/sibling" ]
  [ -f "$BATS_TEST_TMPDIR/sandbox/sentinel" ]
  [ -d "$FILELOGS_LOG_ROOT/keep" ]
  [ -d "$FILELOGS_CONFIG_ROOT/apps/keep" ]
}

# Dokku's apps:rename fires, in order: post-create <new>,
# post-app-rename-setup <old> <new>, post-delete <old>, post-app-rename
# <old> <new>. The history must survive the post-delete in the middle.
@test "rename: full Dokku trigger sequence keeps logs, config and sink" {
  mkdir -p "$FILELOGS_LOG_ROOT/old" "$FILELOGS_CONFIG_ROOT/apps/old"
  echo "x" > "$FILELOGS_LOG_ROOT/old/2024-01-01.log.gz"
  echo 7 > "$FILELOGS_CONFIG_ROOT/apps/old/retention-days"
  echo 1 > "$FILELOGS_CONFIG_ROOT/apps/old/enabled"

  run_trigger post-create new
  [ "$status" -eq 0 ]
  run_trigger post-app-rename-setup old new
  [ "$status" -eq 0 ]
  run_trigger post-delete old
  [ "$status" -eq 0 ]
  run_trigger post-app-rename old new
  [ "$status" -eq 0 ]

  [ -f "$FILELOGS_LOG_ROOT/new/2024-01-01.log.gz" ]
  [ "$(cat "$FILELOGS_CONFIG_ROOT/apps/new/retention-days")" = "7" ]
  [ ! -d "$FILELOGS_LOG_ROOT/old" ]
  [ ! -d "$FILELOGS_CONFIG_ROOT/apps/old" ]
  assert_dokku_called_with "logs:set new vector-sink"
}

@test "rename: merges into dirs auto-enable already created for the new app" {
  filelogs_set_value --global auto-enable true
  mkdir -p "$FILELOGS_LOG_ROOT/old" "$FILELOGS_CONFIG_ROOT/apps/old"
  echo "x" > "$FILELOGS_LOG_ROOT/old/2024-01-01.log.gz"
  echo 7 > "$FILELOGS_CONFIG_ROOT/apps/old/retention-days"
  echo 1 > "$FILELOGS_CONFIG_ROOT/apps/old/enabled"

  run_trigger post-create new          # auto-enable creates new/ dirs
  [ -d "$FILELOGS_LOG_ROOT/new" ]
  run_trigger post-app-rename-setup old new
  [ "$status" -eq 0 ]
  run_trigger post-delete old
  run_trigger post-app-rename old new
  [ "$status" -eq 0 ]

  [ -f "$FILELOGS_LOG_ROOT/new/2024-01-01.log.gz" ]
  [ ! -d "$FILELOGS_LOG_ROOT/new/old" ]
  [ "$(cat "$FILELOGS_CONFIG_ROOT/apps/new/retention-days")" = "7" ]
  [ ! -d "$FILELOGS_CONFIG_ROOT/apps/new/old" ]
}

# --- uninstall ---------------------------------------------------------------

setup_uninstall_env() {
  export FILELOGS_SYSTEMD_DIR="$BATS_TEST_TMPDIR/systemd"
  export FILELOGS_SUDOERS_FILE="$BATS_TEST_TMPDIR/sudoers.d/dokku-filelogs"
  mkdir -p "$FILELOGS_SYSTEMD_DIR" "$(dirname "$FILELOGS_SUDOERS_FILE")" \
           "$(dirname "$FILELOGS_CRON_FILE")"
  : > "$FILELOGS_SYSTEMD_DIR/dokku-filelogs.timer"
  : > "$FILELOGS_SYSTEMD_DIR/dokku-filelogs.service"
  : > "$FILELOGS_SUDOERS_FILE"
  : > "$FILELOGS_CRON_FILE"
  export SYSTEMCTL_CALLS_LOG="$BATS_TEST_TMPDIR/systemctl-calls.log"
  : > "$SYSTEMCTL_CALLS_LOG"
  cat > "$DOKKU_STUB_DIR/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SYSTEMCTL_CALLS_LOG"
STUB
  chmod +x "$DOKKU_STUB_DIR/systemctl"
}

@test "uninstall: no-op when another plugin is being uninstalled" {
  setup_uninstall_env
  run_trigger uninstall redis
  [ "$status" -eq 0 ]
  [ ! -s "$SYSTEMCTL_CALLS_LOG" ]
  [ -f "$FILELOGS_SYSTEMD_DIR/dokku-filelogs.timer" ]
  [ -f "$FILELOGS_SUDOERS_FILE" ]
  [ -f "$FILELOGS_CRON_FILE" ]
}

@test "uninstall: no-op without a plugin name" {
  setup_uninstall_env
  run_trigger uninstall
  [ "$status" -eq 0 ]
  [ ! -s "$SYSTEMCTL_CALLS_LOG" ]
  [ -f "$FILELOGS_SUDOERS_FILE" ]
}

@test "uninstall: own name removes timer, units, sudoers and backup cron" {
  setup_uninstall_env
  run_trigger uninstall "$(basename "$PLUGIN_ROOT")"
  [ "$status" -eq 0 ]
  grep -q "disable --now dokku-filelogs.timer" "$SYSTEMCTL_CALLS_LOG"
  [ ! -f "$FILELOGS_SYSTEMD_DIR/dokku-filelogs.timer" ]
  [ ! -f "$FILELOGS_SYSTEMD_DIR/dokku-filelogs.service" ]
  [ ! -f "$FILELOGS_SUDOERS_FILE" ]
  [ ! -f "$FILELOGS_CRON_FILE" ]
}
