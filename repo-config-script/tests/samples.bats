#!/usr/bin/env bats
# The sample configs shipped with the script: each must load, apply cleanly to
# a suitable repository, and report no changes on a second run.

load helpers/common

setup() {
  common_setup
}

# The teams the samples refer to.
seed_sample_teams() {
  local id=100 slug
  for slug in platform-engineers platform-leads cloud-security service-desk auditors repository-admins lza-break-glass; do
    id=$((id + 1))
    seed_team "$slug" "$id"
  done
}

# apply_twice CONFIG [ARGS...]: apply, then check a second run changes nothing.
apply_twice() {
  baseline -c "$@"
  assert_success
  assert_summary failed 0
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$@"
  assert_success
  assert_summary changed 0
  assert_no_writes
}

@test "repo-baseline.example.ini names example-org/lza-config-preprod" {
  OWNER=example-org REPO=lza-config-preprod
  seed_repo
  seed_sample_teams
  baseline -c "${PROJECT_DIR}/repo-baseline.example.ini" --dry-run
  assert_success
  assert_output --partial 'Target repository: example-org/lza-config-preprod'
  assert_output --partial 'Rulesets from config file: protect-main, protect-release-branches, protect-release-tags, block-sensitive-files'
}

@test "repo-baseline.example.ini applies to an organisation repository and is idempotent" {
  seed_repo
  seed_sample_teams
  apply_twice "${PROJECT_DIR}/repo-baseline.example.ini" -o "$OWNER" -r "$REPO"
}

@test "repo-baseline.example.ini creates the documented rulesets" {
  seed_repo
  seed_sample_teams
  baseline -c "${PROJECT_DIR}/repo-baseline.example.ini" -o "$OWNER" -r "$REPO"
  assert_success
  assert_output --partial '[WARN] Ruleset "protect-main": status_checks is blank, so required_status_checks is left out'
  run jq -c '[.[] | {name, target}]' "$(api_file "repos/${OWNER}/${REPO}/rulesets")"
  assert_output '[{"name":"protect-main","target":"branch"},{"name":"protect-release-branches","target":"branch"},{"name":"protect-release-tags","target":"tag"},{"name":"block-sensitive-files","target":"push"}]'
}

@test "repo-baseline.full.ini loads with every option" {
  OWNER=example-org REPO=example-repo
  seed_repo
  seed_sample_teams
  baseline -c "${PROJECT_DIR}/repo-baseline.full.ini" --dry-run
  assert_success
  assert_output --partial 'Target repository: example-org/example-repo'
  assert_output --partial 'Rulesets from config file: protect-main, protect-release-tags, block-sensitive-files, restrict-release-branches'
}

@test "repo-baseline.full.ini applies to an organisation repository and is idempotent" {
  seed_repo
  seed_sample_teams
  apply_twice "${PROJECT_DIR}/repo-baseline.full.ini" -o "$OWNER" -r "$REPO"
}

@test "repo-baseline.full.ini sets every team" {
  seed_repo
  seed_sample_teams
  baseline -c "${PROJECT_DIR}/repo-baseline.full.ini" -o "$OWNER" -r "$REPO"
  assert_success
  run jq -c 'map({(.slug): (.permissions | if .admin then "admin" elif .maintain then "maintain" elif .push then "push" elif .triage then "triage" else "pull" end)}) | add' \
    "$(api_file "repos/${OWNER}/${REPO}/teams")"
  assert_output '{"platform-engineers":"push","platform-leads":"maintain","cloud-security":"push","service-desk":"triage","auditors":"pull","repository-admins":"admin"}'
}

@test "repo-baseline.full.ini creates restrict-release-branches disabled" {
  seed_repo
  seed_sample_teams
  baseline -c "${PROJECT_DIR}/repo-baseline.full.ini" -o "$OWNER" -r "$REPO"
  assert_success
  [ "$(jq -r '.enforcement' "$(api_file "repos/${OWNER}/${REPO}/rulesets/1003")")" = disabled ]
}

@test "RepoConfigTest.ini applies to a personal public repository and is idempotent" {
  seed_repo User public
  seed_user grahamwatts-cs 316223625
  mkdir -p "${WORK}/sample" && cp -r "${PROJECT_DIR}/RepoConfigTest.ini" "${PROJECT_DIR}/rulesets" "${WORK}/sample/"
  apply_twice "${WORK}/sample/RepoConfigTest.ini" -o "$OWNER" -r "$REPO"
}

@test "test.json applies to a personal public repository and is idempotent" {
  seed_repo User public
  apply_twice "${PROJECT_DIR}/test.json" -o "$OWNER" -r "$REPO"
}

@test "test.json warns that allow_forking cannot be set on a personal repository" {
  seed_repo User public
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = false'
  baseline -c "${PROJECT_DIR}/test.json" -o "$OWNER" -r "$REPO"
  assert_success
  assert_output --partial 'Skipped: allow_forking applies only to private or internal organisation repositories'
}

@test "test.json names its four rulesets" {
  seed_repo User public
  baseline -c "${PROJECT_DIR}/test.json" -o "$OWNER" -r "$REPO" --dry-run
  assert_success
  assert_output --partial 'Rulesets from config file: Test1, Test2, protect-main, protect-release-tags'
}

@test "the files in rulesets/ are valid ruleset sources" {
  seed_repo User public
  mkdir -p "${WORK}/sample" && cp -r "${PROJECT_DIR}/rulesets" "${WORK}/sample/"
  local file name config="${WORK}/sample/sources.ini"
  printf '[repository]\nowner = %s\nname = %s\n' "$OWNER" "$REPO" > "$config"
  for file in "${WORK}"/sample/rulesets/*.json; do
    name=$(jq -r .name "$file")
    [ "$name.json" = "$(basename "$file")" ] || fail "$(basename "$file") holds ruleset \"${name}\""
    printf '\n[ruleset "%s"]\nsource = rulesets/%s\n' "$name" "$(basename "$file")" >> "$config"
  done
  apply_twice "$config"
}

@test "the files in rulesets/ match the same rulesets in test.json" {
  local file name
  for file in "${PROJECT_DIR}"/rulesets/*.json; do
    name=$(jq -r .name "$file")
    [ "$(jq -S . "$file")" = "$(jq -S --arg n "$name" '.rulesets[] | select(.name == $n)' "${PROJECT_DIR}/test.json")" ] \
      || fail "rulesets/$(basename "$file") differs from \"${name}\" in test.json"
  done
}

@test "the built-in defaults apply to an organisation repository and are idempotent" {
  seed_repo
  baseline -o "$OWNER" -r "$REPO"
  assert_success
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -o "$OWNER" -r "$REPO"
  assert_success
  assert_summary changed 0
  assert_no_writes
}

@test "every key in repo-baseline.full.ini is documented in the README" {
  local key
  # Every section but [teams], whose keys are team slugs.
  for key in $(awk '/^\[/ { teams = ($0 == "[teams]") } !teams && /^[a-z_]+ =/ { print $1 }' \
    "${PROJECT_DIR}/repo-baseline.full.ini" | sort -u); do
    grep -Fq "| \`${key}\` |" "${PROJECT_DIR}/README.md" || fail "${key} is not in the README tables"
  done
}

@test "the sample files have Unix line endings" {
  run grep -l $'\r' "${PROJECT_DIR}"/*.ini "${PROJECT_DIR}"/*.json "${PROJECT_DIR}"/rulesets/*.json
  assert_failure 1
}
