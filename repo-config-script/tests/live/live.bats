#!/usr/bin/env bats
# Tests against a real GitHub repository, using your gh login.
#
#   RUN_LIVE_TESTS=1 tests/run.sh tests/live
#
# These read from GitHub and use --dry-run, so they change nothing. The one test
# that writes also needs RUN_LIVE_WRITE_TESTS=1. It applies the repository's
# own export back to it, which should change nothing.
#
# LIVE_OWNER and LIVE_REPO choose the repository. Use a sandbox you admin.

bats_require_minimum_version 1.5.0

bats_load_library bats-support
bats_load_library bats-assert

LIVE_OWNER="${LIVE_OWNER:-grahamwatts-cs}"
LIVE_REPO="${LIVE_REPO:-RepoConfigTest}"
PROJECT_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
SCRIPT="${PROJECT_DIR}/gh-repo-baseline.sh"

setup_file() {
  [ "${RUN_LIVE_TESTS:-}" = 1 ] || skip "set RUN_LIVE_TESTS=1 to run tests against GitHub"
  # One export, shared by the tests below.
  "$SCRIPT" --log-dir "${BATS_FILE_TMPDIR}/logs" -o "$LIVE_OWNER" -r "$LIVE_REPO" \
    --export-config "${BATS_FILE_TMPDIR}/snapshot.json" > "${BATS_FILE_TMPDIR}/export.out" 2>&1
}

setup() {
  [ "${RUN_LIVE_TESTS:-}" = 1 ] || skip "set RUN_LIVE_TESTS=1 to run tests against GitHub"
  cd "$BATS_TEST_TMPDIR" || return 1
  SNAPSHOT="${BATS_FILE_TMPDIR}/snapshot.json"
}

baseline() {
  run "$SCRIPT" --log-dir "${BATS_TEST_TMPDIR}/logs" "$@"
}

summary_value() {
  grep -o 'Summary: .*' <<< "$output" | tail -n 1 | sed -n "s/.*[ :]$1=\([0-9]*\).*/\1/p"
}

@test "live: the repository can be exported" {
  [ -s "$SNAPSHOT" ] || fail "$(cat "${BATS_FILE_TMPDIR}/export.out")"
  run jq -r '"\(.repository.owner)/\(.repository.name)"' "$SNAPSHOT"
  assert_output "${LIVE_OWNER}/${LIVE_REPO}"
  run jq -c 'keys' "$SNAPSHOT"
  assert_output '["actions","repository","rulesets","security","teams"]'
}

@test "live: a dry run of the repository's own export would change nothing" {
  baseline -c "$SNAPSHOT" --dry-run
  assert_success
  [ "$(summary_value would_change)" = 0 ] || fail "Expected would_change=0:
${output}"
  [ "$(summary_value failed)" = 0 ]
}

@test "live: a dry run with no config file reads everything it needs" {
  baseline -o "$LIVE_OWNER" -r "$LIVE_REPO" --dry-run
  assert_success
  [ "$(summary_value failed)" = 0 ]
  assert_output --partial "Target repository: ${LIVE_OWNER}/${LIVE_REPO}"
}

@test "live: a dry run of repo-baseline.example.ini succeeds" {
  baseline -c "${PROJECT_DIR}/repo-baseline.example.ini" -o "$LIVE_OWNER" -r "$LIVE_REPO" --dry-run
  assert_success
  [ "$(summary_value failed)" = 0 ]
}

@test "live: a dry run of repo-baseline.full.ini succeeds" {
  baseline -c "${PROJECT_DIR}/repo-baseline.full.ini" -o "$LIVE_OWNER" -r "$LIVE_REPO" --dry-run
  assert_success
  [ "$(summary_value failed)" = 0 ]
}

@test "live: a dry run of RepoConfigTest.ini succeeds" {
  baseline -c "${PROJECT_DIR}/RepoConfigTest.ini" -o "$LIVE_OWNER" -r "$LIVE_REPO" --dry-run
  assert_success
  [ "$(summary_value failed)" = 0 ]
}

@test "live: a dry run of test.json succeeds" {
  baseline -c "${PROJECT_DIR}/test.json" -o "$LIVE_OWNER" -r "$LIVE_REPO" --dry-run
  assert_success
  [ "$(summary_value failed)" = 0 ]
}

@test "live: --export-unmanaged in a dry run writes only local files" {
  baseline -c "${PROJECT_DIR}/repo-baseline.example.ini" -o "$LIVE_OWNER" -r "$LIVE_REPO" \
    --dry-run --export-unmanaged exported
  assert_success
  local file
  for file in exported/*.json; do
    [ -e "$file" ] || continue
    jq -e 'has("name") and has("target") and has("rules")' "$file" > /dev/null || fail "Bad export: ${file}"
  done
}

@test "live: each exported ruleset matches the same ruleset in the full export" {
  baseline -c "${PROJECT_DIR}/repo-baseline.example.ini" -o "$LIVE_OWNER" -r "$LIVE_REPO" \
    --dry-run --export-unmanaged exported
  local file name
  for file in exported/*.json; do
    [ -e "$file" ] || continue
    name=$(jq -r .name "$file")
    [ "$(jq -S . "$file")" = "$(jq -S --arg n "$name" '.rulesets[] | select(.name == $n)' "$SNAPSHOT")" ] \
      || fail "${file} differs from the export of \"${name}\""
  done
}

@test "live: a repository that does not exist exits 1" {
  baseline -o "$LIVE_OWNER" -r "gh-repo-baseline-no-such-repo-$$" --dry-run
  assert_failure 1
  assert_output --partial 'was not found, or you cannot see it'
}

@test "live (writes): applying the repository's own export changes nothing" {
  [ "${RUN_LIVE_WRITE_TESTS:-}" = 1 ] || skip "set RUN_LIVE_WRITE_TESTS=1 to apply to ${LIVE_OWNER}/${LIVE_REPO}"
  baseline -c "$SNAPSHOT" --dry-run
  [ "$(summary_value would_change)" = 0 ] || skip "the dry run shows changes, so this would write to GitHub"
  baseline -c "$SNAPSHOT"
  assert_success
  [ "$(summary_value changed)" = 0 ] || fail "Expected changed=0:
${output}"
  baseline -o "$LIVE_OWNER" -r "$LIVE_REPO" --export-config after.json
  assert_success
  [ "$(jq -S . "$SNAPSHOT")" = "$(jq -S . after.json)" ] || fail "$(diff <(jq -S . "$SNAPSHOT") <(jq -S . after.json))"
}
