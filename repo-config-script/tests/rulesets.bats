#!/usr/bin/env bats
# Rulesets: the request bodies, comparison with GitHub, rulesets the config
# does not manage, --export-unmanaged, and rulesets read from files.

load helpers/common

setup() {
  common_setup
  seed_repo
}

RULESETS_PATH="repos/acme/widgets/rulesets"

# rulesets_ini BODY: a config whose only content is BODY.
rulesets_ini() {
  write_ini rulesets.ini "$1"
}

created_body() {
  body_of POST "$RULESETS_PATH" | jq -cS "${1:-.}"
}

# ---------------------------------------------------------------------------
# Building rulesets
# ---------------------------------------------------------------------------

@test "a branch ruleset is created with every option in the request" {
  seed_team breakglass 501
  seed_user alice 701
  baseline -c "$(rulesets_ini '[ruleset "protect-main"]
include = ~DEFAULT_BRANCH, refs/heads/main
exclude = refs/heads/tmp/*
bypass_teams = breakglass
bypass_users = alice:always
rules = deletion, non_fast_forward, required_linear_history, required_signatures, creation, update, pull_request, required_status_checks
required_approving_review_count = 3
dismiss_stale_reviews_on_push = false
require_code_owner_review = true
require_last_push_approval = false
required_review_thread_resolution = false
allowed_merge_methods = squash
strict_required_status_checks = false
status_checks = build, "lint"
status_check_integration_id = 15368')"
  assert_success
  assert_output --partial 'Changed: create ruleset "protect-main"'
  assert_output --partial "[WARN] Ruleset \"protect-main\": user 'alice' is configured to bypass it (mode always)"

  run created_body '{name, target, enforcement}'
  assert_output '{"enforcement":"active","name":"protect-main","target":"branch"}'
  run created_body .conditions
  assert_output '{"ref_name":{"exclude":["refs/heads/tmp/*"],"include":["~DEFAULT_BRANCH","refs/heads/main"]}}'
  run created_body .bypass_actors
  assert_output '[{"actor_id":501,"actor_type":"Team","bypass_mode":"pull_request"},{"actor_id":701,"actor_type":"User","bypass_mode":"always"}]'
  run created_body '[.rules[].type]'
  assert_output '["deletion","non_fast_forward","required_linear_history","required_signatures","creation","update","pull_request","required_status_checks"]'
  run created_body '.rules[] | select(.type == "pull_request") | .parameters'
  assert_output '{"allowed_merge_methods":["squash"],"dismiss_stale_reviews_on_push":false,"require_code_owner_review":true,"require_last_push_approval":false,"required_approving_review_count":3,"required_review_thread_resolution":false}'
  run created_body '.rules[] | select(.type == "required_status_checks") | .parameters'
  assert_output '{"required_status_checks":[{"context":"build","integration_id":15368},{"context":"\"lint\"","integration_id":15368}],"strict_required_status_checks_policy":false}'
  run created_body '.rules[] | select(.type == "update") | .parameters'
  assert_output '{"update_allows_fetch_and_merge":false}'
}

@test "pull_request options take the documented fallbacks" {
  baseline -c "$(rulesets_ini '[ruleset "r"]
include = ~ALL
rules = pull_request')"
  assert_success
  run created_body '.rules[0].parameters'
  assert_output '{"allowed_merge_methods":["squash"],"dismiss_stale_reviews_on_push":true,"require_code_owner_review":false,"require_last_push_approval":true,"required_approving_review_count":1,"required_review_thread_resolution":true}'
  run created_body '{target, enforcement}'
  assert_output '{"enforcement":"active","target":"branch"}'
}

@test "a status check without an integration ID accepts any source" {
  baseline -c "$(rulesets_ini '[ruleset "r"]
include = ~ALL
rules = required_status_checks
status_checks = build')"
  assert_success
  run created_body '.rules[0].parameters'
  assert_output '{"required_status_checks":[{"context":"build"}],"strict_required_status_checks_policy":true}'
}

@test "blank status_checks leaves the rule out with a warning" {
  baseline -c "$(rulesets_ini '[ruleset "r"]
include = ~ALL
rules = deletion, required_status_checks')"
  assert_success
  assert_output --partial '[WARN] Ruleset "r": status_checks is blank, so required_status_checks is left out'
  run created_body '[.rules[].type]'
  assert_output '["deletion"]'
}

@test "a push ruleset has no conditions and carries each push rule's value" {
  seed_team security 9
  baseline -c "$(rulesets_ini '[ruleset "files"]
target = push
bypass_teams = security
rules = file_extension_restriction, file_path_restriction, max_file_size, max_file_path_length
restricted_file_extensions = *.pem, *.key
restricted_file_paths = .env, **/.aws/**
max_file_size_mb = 5
max_file_path_length = 255')"
  assert_success
  run created_body 'has("conditions")'
  assert_output false
  run created_body .bypass_actors
  assert_output '[{"actor_id":9,"actor_type":"Team","bypass_mode":"always"}]'
  run created_body .rules
  assert_output '[{"parameters":{"restricted_file_extensions":["*.pem","*.key"]},"type":"file_extension_restriction"},{"parameters":{"restricted_file_paths":[".env","**/.aws/**"]},"type":"file_path_restriction"},{"parameters":{"max_file_size":5},"type":"max_file_size"},{"parameters":{"max_file_path_length":255},"type":"max_file_path_length"}]'
}

@test "the default bypass mode is always for tag rulesets" {
  seed_team leads 4
  baseline -c "$(rulesets_ini '[ruleset "tags"]
target = tag
include = refs/tags/v*
bypass_teams = leads
rules = deletion')"
  assert_success
  run created_body '.bypass_actors[0].bypass_mode'
  assert_output '"always"'
}

@test "the built-in rulesets are created as documented" {
  baseline -o "$OWNER" -r "$REPO"
  assert_success
  run jq -r '.[].name' "$(api_file "$RULESETS_PATH")"
  assert_output "protect-main
protect-release-tags
block-sensitive-files"
  local main
  main=$(jq -cS '.rules[] | select(.type == "pull_request") | .parameters' "$(api_file "${RULESETS_PATH}/1000")")
  [ "$(jq .required_approving_review_count <<< "$main")" = 2 ]
  [ "$(jq .require_code_owner_review <<< "$main")" = true ]
  [ "$(jq -c '[.rules[].type]' "$(api_file "${RULESETS_PATH}/1002")")" = '["file_extension_restriction","max_file_size"]' ]
}

@test "--enforcement overrides every ruleset" {
  baseline -c "$(rulesets_ini '[ruleset "a"]
include = ~ALL
rules = deletion

[ruleset "b"]
enforcement = evaluate
include = ~ALL
rules = deletion')" --enforcement disabled
  assert_success
  run jq -r '.enforcement' "$(api_file "${RULESETS_PATH}/1000")" "$(api_file "${RULESETS_PATH}/1001")"
  assert_output "disabled
disabled"
}

@test "a missing bypass team fails that ruleset only" {
  baseline -c "$(rulesets_ini '[ruleset "a"]
include = ~ALL
bypass_teams = ghosts
rules = deletion

[ruleset "b"]
include = ~ALL
rules = deletion')"
  assert_failure 1
  assert_output --partial "Ruleset \"a\": cannot find bypass_teams entry 'ghosts'"
  assert_output --partial 'Changed: create ruleset "b"'
  assert_summary failed 1
}

@test "bypass_teams is skipped with a warning on a personal repository" {
  seed_repo User public
  baseline -c "$(rulesets_ini '[ruleset "a"]
include = ~ALL
bypass_teams = admins
rules = deletion')"
  assert_success
  assert_output --partial '[WARN] Ruleset "a": bypass_teams skipped, personal repositories have no teams'
  run created_body .bypass_actors
  assert_output '[]'
}

# ---------------------------------------------------------------------------
# Comparing with GitHub
# ---------------------------------------------------------------------------

@test "a second run finds every ruleset unchanged" {
  seed_team breakglass 501
  seed_user alice 701
  local config
  config=$(rulesets_ini '[ruleset "main"]
include = ~DEFAULT_BRANCH
exclude = refs/heads/x
bypass_teams = breakglass:exempt
bypass_users = alice
rules = deletion, pull_request, required_status_checks, update
status_checks = build, test
status_check_integration_id = 15368

[ruleset "push"]
target = push
rules = file_extension_restriction, max_file_size
restricted_file_extensions = *.zip
max_file_size_mb = 10')
  baseline -c "$config"
  assert_success
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config"
  assert_success
  assert_output --partial 'Unchanged: ruleset "main"'
  assert_output --partial 'Unchanged: ruleset "push"'
  assert_no_writes
}

@test "a ruleset changed on GitHub is put back with PUT to its ID" {
  local config
  config=$(rulesets_ini '[ruleset "main"]
include = ~ALL
rules = deletion, non_fast_forward')
  baseline -c "$config"
  patch_api "${RULESETS_PATH}/1000" '.rules = [{"type":"deletion"}] | .enforcement = "disabled"'
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config"
  assert_success
  assert_output --partial 'Changed: update ruleset "main"'
  run jq -c '[.rules[].type]' <<< "$(body_of PUT "${RULESETS_PATH}/1000")"
  assert_output '["deletion","non_fast_forward"]'
}

@test "rule order and list order do not count as a change" {
  seed_ruleset 7 '{"name":"main","target":"branch","enforcement":"active","bypass_actors":[],
    "conditions":{"ref_name":{"include":["refs/heads/b","refs/heads/a"],"exclude":[]}},
    "rules":[{"type":"non_fast_forward"},{"type":"deletion"}]}'
  baseline -c "$(rulesets_ini '[ruleset "main"]
include = refs/heads/a, refs/heads/b
rules = deletion, non_fast_forward')"
  assert_success
  assert_output --partial 'Unchanged: ruleset "main"'
  assert_no_writes
}

@test "a ruleset name that appears twice on GitHub is a failure" {
  seed_ruleset 1 '{"name":"main","target":"branch","enforcement":"active","rules":[]}'
  seed_ruleset 2 '{"name":"main","target":"branch","enforcement":"active","rules":[]}'
  baseline -c "$(rulesets_ini '[ruleset "main"]
include = ~ALL
rules = deletion')"
  assert_failure 1
  assert_output --partial 'Ruleset "main" exists 2 times. Remove the duplicates, then run again.'
  assert_no_writes
}

@test "a failure to list rulesets mentions the plan" {
  fail_call GET "$RULESETS_PATH" 1 'gh: Upgrade to GitHub Pro (HTTP 403)'
  baseline -c "$(rulesets_ini '[ruleset "main"]
include = ~ALL
rules = deletion')"
  assert_failure 1
  assert_output --partial 'Failed to read rulesets (private repositories need a paid GitHub plan)'
}

@test "enabled = false skips the ruleset" {
  baseline -c "$(rulesets_ini '[ruleset "main"]
enabled = false
include = ~ALL
rules = deletion')"
  assert_success
  assert_output --partial 'Skipped: ruleset "main" has enabled = false'
  assert_no_writes
}

@test "push rulesets are skipped with a warning on public and personal repositories" {
  local config
  config=$(rulesets_ini '[ruleset "files"]
target = push
rules = max_file_size
max_file_size_mb = 1')
  seed_repo Organization public
  baseline -c "$config"
  assert_success
  assert_output --partial '[WARN] Skipped: ruleset "files", push rulesets need a private or internal organisation repository'
  seed_repo User private
  baseline -c "$config"
  assert_output --partial 'Skipped: ruleset "files"'
  assert_no_writes
}

# ---------------------------------------------------------------------------
# Rulesets the config does not manage
# ---------------------------------------------------------------------------

@test "a ruleset not in the config is left alone with a warning" {
  seed_ruleset 5 '{"name":"hand made","target":"branch","enforcement":"active","rules":[{"type":"deletion"}]}'
  baseline -c "$(rulesets_ini "$NO_RULESETS")"
  assert_success
  assert_output --partial '[WARN] Ruleset "hand made" exists on the repository but is not in the config. Left unchanged.'
  assert_no_writes
}

@test "a ruleset with enabled = false is reported as unmanaged" {
  seed_ruleset 5 '{"name":"main","target":"branch","enforcement":"active","rules":[]}'
  baseline -c "$(rulesets_ini '[ruleset "main"]
enabled = false')"
  assert_output --partial 'Ruleset "main" exists on the repository but has enabled = false in the config. Left unchanged.'
}

@test "a push ruleset on a repository that cannot use it is reported as unmanaged" {
  seed_repo Organization public
  seed_ruleset 5 '{"name":"files","target":"push","enforcement":"active","rules":[]}'
  baseline -c "$(rulesets_ini '[ruleset "files"]
target = push
rules = max_file_size
max_file_size_mb = 1')"
  assert_output --partial 'Ruleset "files" exists on the repository but is a push ruleset in the config, which this repository cannot use.'
}

LIVE_HAND_MADE='{"name":"hand made","target":"branch","enforcement":"evaluate",
  "conditions":{"ref_name":{"include":["~ALL"],"exclude":[]}},"rules":[{"type":"deletion"}],
  "bypass_actors":[],"source":"acme/widgets","source_type":"Repository",
  "created_at":"2026-01-01T00:00:00Z","_links":{"self":{"href":"x"}}}'

@test "--export-unmanaged saves an unmanaged ruleset in the creatable fields only" {
  seed_ruleset 5 "$LIVE_HAND_MADE"
  baseline -c "$(rulesets_ini "$NO_RULESETS")" --export-unmanaged exported
  assert_success
  assert_output --partial 'Exported ruleset "hand made" to exported/hand-made.json'
  run jq -c 'keys' exported/hand-made.json
  assert_output '["bypass_actors","conditions","enforcement","name","rules","target"]'
  # Laid out for review: one value per line, two space indent, keys sorted by gh.
  run head -n 2 exported/hand-made.json
  assert_output '{
  "bypass_actors": [],'
  assert_no_writes
}

@test "--export-unmanaged reports an export that is already current" {
  seed_ruleset 5 "$LIVE_HAND_MADE"
  local config
  config=$(rulesets_ini "$NO_RULESETS")
  baseline -c "$config" --export-unmanaged exported
  baseline -c "$config" --export-unmanaged exported
  assert_success
  assert_output --partial 'Export already current: exported/hand-made.json'
}

@test "--export-unmanaged works in a dry run" {
  seed_ruleset 5 "$LIVE_HAND_MADE"
  baseline -c "$(rulesets_ini "$NO_RULESETS")" --export-unmanaged exported --dry-run
  assert_success
  [ -f exported/hand-made.json ]
}

@test "--export-unmanaged keeps names that reduce to the same file apart" {
  seed_ruleset 5 '{"name":"a b","target":"branch","enforcement":"active","rules":[]}'
  seed_ruleset 6 '{"name":"A/B","target":"branch","enforcement":"active","rules":[]}'
  seed_ruleset 7 '{"name":"..hidden","target":"branch","enforcement":"active","rules":[]}'
  baseline -c "$(rulesets_ini "$NO_RULESETS")" --export-unmanaged exported
  assert_success
  run env LC_ALL=C ls exported
  assert_output "A-B-6.json
a-b.json
ruleset-7.json"
}

@test "--export-unmanaged does not export managed rulesets" {
  seed_ruleset 5 '{"name":"main","target":"branch","enforcement":"active","bypass_actors":[],
    "conditions":{"ref_name":{"include":["~ALL"],"exclude":[]}},"rules":[{"type":"deletion"}]}'
  baseline -c "$(rulesets_ini '[ruleset "main"]
include = ~ALL
rules = deletion')" --export-unmanaged exported
  assert_success
  [ -z "$(ls exported)" ]
}

@test "an unwritable export directory exits 3 before anything is written" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  disable_alerts
  mkdir locked && chmod 500 locked
  baseline -c "$(rulesets_ini "$NO_RULESETS")" --export-unmanaged locked/out
  assert_failure 3
  assert_output --partial 'Cannot write to export directory: locked/out'
  assert_no_writes
}

# ---------------------------------------------------------------------------
# Rulesets from files
# ---------------------------------------------------------------------------

# Keys in the order an export writes them: gh prints them sorted.
SOURCE_RULESET='{
  "bypass_actors": [],
  "conditions": {"ref_name": {"exclude": [], "include": ["~DEFAULT_BRANCH"]}},
  "enforcement": "active",
  "name": "from-file",
  "rules": [{"type": "deletion"}, {"type": "non_fast_forward"}],
  "target": "branch"
}'

# source_config [JSON]: writes rulesets/from-file.json and a config using it.
source_config() {
  mkdir -p "${WORK}/rulesets"
  printf '%s\n' "${1:-$SOURCE_RULESET}" > "${WORK}/rulesets/from-file.json"
  rulesets_ini '[ruleset "from-file"]
source = rulesets/from-file.json'
}

@test "a ruleset file is created as written" {
  baseline -c "$(source_config)"
  assert_success
  assert_output --partial 'Changed: create ruleset "from-file" from file'
  [ "$(created_body)" = "$(jq -cS . <<< "$SOURCE_RULESET")" ]
}

@test "a ruleset file path is relative to the config file, not the current directory" {
  local config
  config=$(source_config)
  mkdir elsewhere && cd elsewhere
  baseline -c "$config"
  assert_success
}

@test "a ruleset file that matches GitHub is unchanged" {
  local config
  config=$(source_config)
  baseline -c "$config"
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config"
  assert_success
  assert_output --partial 'Unchanged: ruleset "from-file"'
  assert_no_writes
}

@test "a ruleset file that differs from GitHub is sent with PUT" {
  local config
  config=$(source_config)
  baseline -c "$config"
  patch_api "${RULESETS_PATH}/1000" '.enforcement = "disabled"'
  baseline -c "$config"
  assert_success
  assert_output --partial 'Changed: update ruleset "from-file"'
  [ "$(jq -r .enforcement <<< "$(body_of PUT "${RULESETS_PATH}/1000")")" = active ]
}

@test "a ruleset file that differs only in key order is sent on every run, with a warning" {
  local config
  config=$(source_config "$(jq '{name, target, enforcement, bypass_actors, conditions, rules}' <<< "$SOURCE_RULESET")")
  baseline -c "$config"
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config"
  assert_success
  assert_output --partial '[WARN] Ruleset "from-file": GitHub stored no change, but the file differs from its copy and will be sent on every run. Export it again to stop that.'
  assert_summary changed 0
  [ "$(write_count)" -eq 1 ]
}

@test "a dry run reports a differing ruleset file as an update" {
  local config
  config=$(source_config)
  baseline -c "$config"
  patch_api "${RULESETS_PATH}/1000" '.enforcement = "disabled"'
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config" --dry-run
  assert_success
  assert_output --partial 'Dry run, would apply: update ruleset "from-file" (file differs from GitHub)'
  assert_no_writes
}

@test "an update GitHub does not store is warned about and counted unchanged" {
  local config
  config=$(source_config)
  baseline -c "$config"
  patch_api "${RULESETS_PATH}/1000" '.enforcement = "disabled"'
  freeze_call PUT "${RULESETS_PATH}/1000"
  baseline -c "$config"
  assert_success
  assert_output --partial '[WARN] Ruleset "from-file": GitHub stored no change'
  assert_summary changed 0
}

@test "--enforcement overrides the enforcement in a ruleset file" {
  baseline -c "$(source_config)" --enforcement evaluate
  assert_success
  [ "$(created_body .enforcement)" = '"evaluate"' ]
}

@test "a byte order mark in a ruleset file is removed" {
  local config
  config=$(source_config)
  printf '\xef\xbb\xbf%s\n' "$SOURCE_RULESET" > "${WORK}/rulesets/from-file.json"
  baseline -c "$config"
  assert_success
  [ "$(created_body .name)" = '"from-file"' ]
}

@test "named users in a ruleset file are warned about" {
  baseline -c "$(source_config "$(jq '.bypass_actors = [{"actor_id":1,"actor_type":"User","bypass_mode":"always"},
    {"actor_id":2,"actor_type":"User","bypass_mode":"always"}]' <<< "$SOURCE_RULESET")")"
  assert_success
  assert_output --partial '[WARN] Ruleset "from-file": its source file lets 2 named user(s) bypass it'
}

@test "source cannot be combined with other ruleset keys" {
  mkdir -p rulesets && printf '%s\n' "$SOURCE_RULESET" > rulesets/from-file.json
  baseline -c "$(rulesets_ini '[ruleset "from-file"]
source = rulesets/from-file.json
enforcement = disabled
rules = deletion')"
  assert_failure 2
  assert_output --partial "ruleset \"from-file\": 'enforcement' cannot be combined with source"
  assert_output --partial "ruleset \"from-file\": 'rules' cannot be combined with source"
}

@test "source can be combined with enabled = false" {
  baseline -c "$(rulesets_ini '[ruleset "from-file"]
source = rulesets/missing.json
enabled = false')"
  assert_success
}

@test "a missing ruleset file is a config error" {
  baseline -c "$(rulesets_ini '[ruleset "from-file"]
source = rulesets/missing.json')"
  assert_failure 2
  assert_output --partial 'ruleset "from-file": source file not found:'
}

@test "the name in a ruleset file must match the section" {
  baseline -c "$(source_config "$(jq '.name = "other"' <<< "$SOURCE_RULESET")")"
  assert_failure 2
  assert_output --partial "the name in ${WORK}/rulesets/from-file.json is 'other'. The two must match"
}

@test "a ruleset file must be a JSON object" {
  baseline -c "$(source_config '[1, 2]')"
  assert_failure 2
  assert_output --partial 'is not a valid JSON object'
}

@test "a ruleset file must have a valid target and enforcement" {
  baseline -c "$(source_config "$(jq '.target = "x" | .enforcement = "y"' <<< "$SOURCE_RULESET")")"
  assert_failure 2
  assert_output --partial "'x' is not one of: branch tag push"
  assert_output --partial "'y' is not one of: active disabled evaluate"
}

@test "an absolute source path is used as given" {
  mkdir -p abs && printf '%s\n' "$SOURCE_RULESET" > "${WORK}/abs/r.json"
  baseline -c "$(rulesets_ini "[ruleset \"from-file\"]
source = ${WORK}/abs/r.json")"
  assert_success
}

@test "an exported ruleset can be brought under management unchanged" {
  seed_ruleset 5 "$LIVE_HAND_MADE"
  baseline -c "$(rulesets_ini "$NO_RULESETS")" --export-unmanaged rulesets
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$(rulesets_ini '[ruleset "hand made"]
source = rulesets/hand-made.json')"
  assert_success
  assert_output --partial 'Unchanged: ruleset "hand made"'
  assert_no_writes
}

# ---------------------------------------------------------------------------
# Without jq
# ---------------------------------------------------------------------------

no_jq() {
  run env PATH="$(restricted_path jq)" "$SCRIPT" --log-dir "$LOG_DIR" "$@" < /dev/null
}

@test "without jq and without a terminal, ruleset files stop the run" {
  no_jq -c "$(source_config)"
  assert_failure 3
  assert_output --partial 'jq was not found, so 1 ruleset file(s) cannot be checked here'
  assert_output --partial 'No terminal to confirm at. Install jq or use --accept-unverified. Nothing was changed.'
  assert_no_writes
}

@test "without jq, --accept-unverified applies ruleset files" {
  no_jq -c "$(source_config)" --accept-unverified
  assert_success
  assert_output --partial 'Proceeding: --accept-unverified was given'
  assert_output --partial 'Changed: create ruleset "from-file" from file'
}

@test "without jq, a dry run goes ahead with a warning" {
  no_jq -c "$(source_config)" --dry-run
  assert_success
  assert_output --partial '[WARN] jq was not found'
  assert_no_writes
}

@test "without jq, an INI file with no ruleset files needs no confirmation" {
  no_jq -c "$(rulesets_ini "$NO_RULESETS")"
  assert_success
  refute_output --partial 'jq was not found'
}
