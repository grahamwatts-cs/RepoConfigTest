#!/usr/bin/env bats
# Command line options, start-up checks, logging and exit codes.

load helpers/common

setup() {
  common_setup
}

@test "--version prints the name and version" {
  baseline --version
  assert_success
  assert_output --regexp '^gh-repo-baseline [0-9]+\.[0-9]+\.[0-9]+$'
}

@test "--version matches the version stated in the README" {
  baseline --version
  local version="${output#gh-repo-baseline }"
  grep -Fq "Version ${version}." "${PROJECT_DIR}/README.md"
}

@test "--help lists every option documented in the README" {
  baseline --help
  assert_success
  local option
  for option in --config --owner --repo --dry-run --enforcement --log-dir --export-unmanaged \
    --export-config --accept-unverified --print-defaults --version --help; do
    assert_output --partial -- "$option"
    grep -Fq -- "\`${option%%=*}" "${PROJECT_DIR}/README.md" || fail "README does not document ${option}"
  done
}

@test "-h is the same as --help" {
  baseline -h
  assert_success
  assert_line --index 0 --partial 'Usage: gh-repo-baseline.sh'
}

@test "--print-defaults prints the built-in INI and nothing else" {
  baseline --print-defaults
  assert_success
  assert_line '[repository]'
  assert_line '[security]'
  assert_line '[actions]'
  assert_line '[teams]'
  assert_line '[ruleset "protect-main"]'
  assert_line '[ruleset "protect-release-tags"]'
  assert_line '[ruleset "block-sensitive-files"]'
  refute_output --partial '[INFO]'
  [ ! -d "$LOG_DIR" ] || [ -z "$(ls "$LOG_DIR")" ]
}

@test "--print-defaults output is itself a valid config file" {
  "$SCRIPT" --print-defaults > defaults.ini
  seed_repo
  baseline -c defaults.ini -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  assert_output --partial 'Rulesets from config file: protect-main, protect-release-tags, block-sensitive-files'
}

@test "the README table of [repository] defaults matches --print-defaults" {
  "$SCRIPT" --print-defaults > defaults.ini
  local key value
  for key in create_if_missing visibility change_visibility default_branch allow_forking has_issues has_wiki \
    has_projects has_discussions allow_squash_merge allow_merge_commit allow_rebase_merge allow_auto_merge \
    allow_update_branch delete_branch_on_merge squash_merge_commit_title squash_merge_commit_message \
    manage allowed_actions sha_pinning_required github_owned_allowed verified_allowed patterns_allowed \
    default_workflow_permissions can_approve_pull_request_reviews vulnerability_alerts; do
    value=$(sed -n "s/^${key} = //p" defaults.ini | head -n 1)
    grep -Fq "| \`${key}\` | \`${value}\` |" "${PROJECT_DIR}/README.md" \
      || fail "README default for ${key} does not say \`${value}\`"
  done
}

@test "an unknown option exits 2" {
  baseline --frobnicate
  assert_failure 2
  assert_output --partial 'Unknown option: --frobnicate'
}

@test "an option missing its value exits 2" {
  baseline --config
  assert_failure 2
  assert_output --partial 'Option --config needs a value'
}

@test "--enforcement rejects an unknown mode" {
  baseline --enforcement sometimes
  assert_failure 2
  assert_output --partial '--enforcement must be active, disabled or evaluate'
}

@test "--export-config needs a .json file name" {
  baseline --export-config out.yaml -o "$OWNER" -r "$REPO"
  assert_failure 2
  assert_output --partial 'needs a file name ending in .json'
}

@test "--export-config cannot be combined with --config" {
  baseline --export-config out.json -c some.ini
  assert_failure 2
  assert_output --partial 'cannot be combined with --config or --export-unmanaged'
}

@test "--export-config cannot be combined with --export-unmanaged" {
  baseline --export-config out.json --export-unmanaged dir
  assert_failure 2
  assert_output --partial 'cannot be combined'
}

@test "a missing config file exits 2" {
  seed_repo
  baseline -c does-not-exist.ini
  assert_failure 2
  assert_output --partial 'Config file not found or unreadable: does-not-exist.ini'
}

@test "with no config file it warns and uses the built-in defaults" {
  seed_repo
  baseline -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  assert_output --partial '[WARN] No config file supplied, using built-in defaults'
  assert_output --partial 'Rulesets from built-in defaults: protect-main, protect-release-tags, block-sensitive-files'
}

@test "with no owner or repository it exits 2 before touching GitHub" {
  baseline
  assert_failure 2
  assert_output --partial 'repository owner is missing or invalid'
  assert_output --partial 'repository name is missing or invalid'
  assert_no_writes
}

@test "a missing gh exits 3" {
  local path
  path=$(restricted_path gh)
  run env PATH="$path" "$SCRIPT" --log-dir "$LOG_DIR" -o "$OWNER" -r "$REPO"
  assert_failure 3
  assert_output --partial "GitHub CLI 'gh' was not found"
}

@test "an unauthenticated gh exits 3 and names the host" {
  touch "${MOCK_GH_STATE}/auth-fail"
  baseline -o "$OWNER" -r "$REPO"
  assert_failure 3
  assert_output --partial 'gh is not authenticated for github.com'
}

@test "GH_HOST is the host checked for authentication" {
  touch "${MOCK_GH_STATE}/auth-fail"
  GH_HOST=github.example.com baseline -o "$OWNER" -r "$REPO"
  assert_failure 3
  assert_output --partial 'not authenticated for github.example.com'
  grep -Fq 'AUTH auth status --hostname github.example.com' "${MOCK_GH_STATE}/calls.log"
}

@test "the log file is created in --log-dir with the documented name" {
  seed_repo
  baseline -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  local logs=("$LOG_DIR"/gh-repo-baseline_*.log)
  [ "${#logs[@]}" -eq 1 ]
  [[ "$(basename "${logs[0]}")" =~ ^gh-repo-baseline_[0-9]{8}-[0-9]{6}_[0-9]+\.log$ ]]
}

@test "every log line has a timestamp and level, and the file matches the terminal" {
  seed_repo
  baseline -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  local log
  log=$(cat "$LOG_DIR"/gh-repo-baseline_*.log)
  [ -n "$log" ]
  while IFS= read -r line; do
    [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4}\ \[(INFO|WARN|ERROR)\]\  ]] \
      || fail "Badly formed log line: ${line}"
  done <<< "$log"
  [ "$(sort <<< "$log")" = "$(sort <<< "$output")" ]
}

@test "log times are UK time whatever TZ is set to" {
  seed_repo
  TZ=America/New_York baseline -o "$OWNER" -r "$REPO" --dry-run
  local expected
  expected=$(TZ=Europe/London date '+%z')
  assert_output --regexp "T[0-9:]{8}${expected/+/\\+} \[INFO\]"
}

@test "an unwritable log directory exits 3" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  mkdir locked && chmod 500 locked
  run "$SCRIPT" --log-dir locked/logs -o "$OWNER" -r "$REPO"
  assert_failure 3
  assert_output --partial 'Cannot create log directory: locked/logs'
}

@test "argument errors are still logged to the file" {
  baseline --frobnicate
  assert_failure 2
  grep -Fq 'Unknown option: --frobnicate' "$LOG_DIR"/gh-repo-baseline_*.log
}

@test "started from sh, it restarts itself in bash" {
  run sh "$SCRIPT" --version
  assert_success
  assert_output --regexp '^gh-repo-baseline '
}

@test "started from zsh, it restarts itself in bash" {
  command -v zsh > /dev/null || skip "zsh is not installed"
  run zsh "$SCRIPT" --version
  assert_success
  assert_output --regexp '^gh-repo-baseline '
}

@test "sourcing the script from bash is refused" {
  run bash -c "source '$SCRIPT'; echo still-here"
  assert_output --partial 'Run this script, do not source it.'
  refute_output --partial 'Usage:'
}

@test "sourcing the script from zsh is refused" {
  command -v zsh > /dev/null || skip "zsh is not installed"
  run zsh -c "source '$SCRIPT'"
  assert_failure 2
  assert_output --partial 'Run this script, do not source it.'
}

@test "the temporary directory is removed on exit" {
  seed_repo
  baseline -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  [ -z "$(ls "$TMPDIR")" ] || fail "Left behind: $(ls "$TMPDIR")"
}

@test "the temporary directory is removed after a failure too" {
  baseline -o "$OWNER" -r "$REPO"
  assert_failure
  [ -z "$(ls "$TMPDIR")" ] || fail "Left behind: $(ls "$TMPDIR")"
}

@test "the script has Unix line endings" {
  run ! grep -q $'\r' "$SCRIPT"
}
