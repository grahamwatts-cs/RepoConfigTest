#!/usr/bin/env bats
# --export-config: capturing a repository as a JSON config file.

load helpers/common

setup() {
  common_setup
  seed_repo
}

export_config() {
  baseline -o "$OWNER" -r "$REPO" --export-config "${1:-out.json}"
}

@test "the export is valid JSON with every section" {
  export_config
  assert_success
  assert_output --partial 'Exported acme/widgets to out.json with 0 ruleset(s). Nothing on GitHub was changed.'
  run jq -c 'keys' out.json
  assert_output '["actions","repository","rulesets","security","teams"]'
  assert_no_writes
}

@test "the export captures repository settings" {
  patch_api "repos/${OWNER}/${REPO}" '.description = "Payments \"core\"" | .has_wiki = true | .visibility = "internal"'
  export_config
  assert_success
  run jq -c '.repository | {owner, name, description, has_wiki, visibility, allow_squash_merge, squash_merge_commit_title}' out.json
  assert_output '{"owner":"acme","name":"widgets","description":"Payments \"core\"","has_wiki":true,"visibility":"internal","allow_squash_merge":true,"squash_merge_commit_title":"PR_TITLE"}'
}

@test "every exported repository key is one the config accepts" {
  export_config
  "$SCRIPT" --print-defaults > defaults.ini
  local key
  for key in $(jq -r '.repository, .security, .actions | keys[]' out.json); do
    grep -Eq "^${key} =" defaults.ini || fail "Exported key ${key} is not a config key"
  done
}

@test "a blank description is exported as an empty string" {
  export_config
  [ "$(jq -r '.repository.description' out.json)" = "" ]
}

@test "vulnerability alerts are exported" {
  export_config
  [ "$(jq .security.vulnerability_alerts out.json)" = true ]
  disable_alerts
  export_config other.json
  [ "$(jq .security.vulnerability_alerts other.json)" = false ]
}

@test "the selected Actions list is exported" {
  export_config
  run jq -cS '.actions' out.json
  assert_output '{"allowed_actions":"selected","can_approve_pull_request_reviews":false,"default_workflow_permissions":"read","github_owned_allowed":true,"manage":true,"patterns_allowed":["aws-actions/configure-aws-credentials@*"],"sha_pinning_required":true,"verified_allowed":false}'
}

@test "the Actions list is not exported unless allowed_actions is selected" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions" '.allowed_actions = "all"'
  export_config
  run jq -c '.actions | keys' out.json
  assert_output '["allowed_actions","can_approve_pull_request_reviews","default_workflow_permissions","manage","sha_pinning_required"]'
}

@test "a missing sha_pinning_required is exported as false" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions" 'del(.sha_pinning_required)'
  export_config
  [ "$(jq .actions.sha_pinning_required out.json)" = false ]
}

@test "disabled Actions are exported as manage = false with a warning" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions" '.enabled = false'
  export_config
  assert_success
  assert_output --partial '[WARN] Actions are disabled on acme/widgets. Exported with manage = false'
  run jq -c .actions out.json
  assert_output '{"manage":false}'
}

@test "teams are exported with their nearest built-in role" {
  seed_api "repos/${OWNER}/${REPO}/teams" '[
    {"slug":"admins","permissions":{"admin":true,"maintain":true,"push":true,"triage":true,"pull":true}},
    {"slug":"leads","permissions":{"admin":false,"maintain":true,"push":true,"triage":true,"pull":true}},
    {"slug":"devs","permissions":{"admin":false,"maintain":false,"push":true,"triage":true,"pull":true}},
    {"slug":"desk","permissions":{"admin":false,"maintain":false,"push":false,"triage":true,"pull":true}},
    {"slug":"readers","permissions":{"admin":false,"maintain":false,"push":false,"triage":false,"pull":true}}]'
  export_config
  run jq -c .teams out.json
  assert_output '{"admins":"admin","leads":"maintain","devs":"push","desk":"triage","readers":"pull"}'
}

@test "a personal repository exports no teams" {
  seed_repo User public
  export_config
  assert_success
  [ "$(jq -c .teams out.json)" = '{}' ]
  run ! grep -q '/teams' "${MOCK_GH_STATE}/calls.log"
}

@test "rulesets are exported in the creatable fields only" {
  seed_ruleset 5 '{"name":"main","target":"branch","enforcement":"active","bypass_actors":[],
    "conditions":{"ref_name":{"include":["~ALL"],"exclude":[]}},"rules":[{"type":"deletion"}],
    "source":"acme/widgets","created_at":"2026-01-01T00:00:00Z","node_id":"x"}'
  seed_ruleset 6 '{"name":"tags","target":"tag","enforcement":"disabled","rules":[]}'
  export_config
  assert_success
  assert_output --partial 'with 2 ruleset(s)'
  run jq -c '[.rulesets[] | keys]' out.json
  assert_output '[["bypass_actors","conditions","enforcement","name","rules","target"],["enforcement","name","rules","target"]]'
}

@test "the export file is laid out for review" {
  export_config
  run head -n 3 out.json
  assert_output '{
  "repository": {
    "allow_auto_merge": false,'
}

@test "--export-config needs --owner and --repo" {
  baseline --export-config out.json -o "$OWNER"
  assert_failure 2
  assert_output --partial '--export-config needs a valid --owner and --repo'
}

@test "--export-config needs admin permission" {
  patch_api "repos/${OWNER}/${REPO}" '.permissions.admin = false'
  export_config
  assert_failure 3
  assert_output --partial 'Admin permission on acme/widgets is required'
  [ ! -e out.json ]
}

@test "a failed read writes no file and exits 1" {
  fail_call GET "repos/${OWNER}/${REPO}/actions/permissions/workflow" 1 'gh: Forbidden (HTTP 403)'
  export_config
  assert_failure 1
  assert_output --partial 'Export failed reading repos/acme/widgets/actions/permissions/workflow, no file written'
  [ ! -e out.json ]
}

@test "a missing repository exits 1" {
  export_config
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  rm out.json
  export_config
  assert_failure 1
  [ ! -e out.json ]
}

@test "an unwritable export file exits 3" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  mkdir locked && chmod 500 locked
  export_config locked/out.json
  assert_failure 3
  assert_output --partial 'Cannot write locked/out.json'
}

@test "the export overwrites an existing file" {
  echo stale > out.json
  export_config
  assert_success
  jq -e . out.json > /dev/null
}

# ---------------------------------------------------------------------------
# Round trips: the README's "capture a repository, then apply it elsewhere"
# ---------------------------------------------------------------------------

seed_varied_repo() {
  seed_team platform 11 write
  seed_api "repos/${OWNER}/${REPO}/teams" \
    '[{"slug":"platform","permissions":{"admin":false,"maintain":false,"push":true,"triage":true,"pull":true}}]'
  patch_api "repos/${OWNER}/${REPO}" '.description = "Payments" | .has_issues = true | .allow_rebase_merge = true'
  seed_ruleset 5 '{"name":"main","target":"branch","enforcement":"active",
    "bypass_actors":[{"actor_id":11,"actor_type":"Team","bypass_mode":"pull_request"}],
    "conditions":{"ref_name":{"include":["~DEFAULT_BRANCH"],"exclude":[]}},
    "rules":[{"type":"deletion"},{"type":"pull_request","parameters":{"required_approving_review_count":1,
      "dismiss_stale_reviews_on_push":true,"require_code_owner_review":false,"require_last_push_approval":true,
      "required_review_thread_resolution":true,"allowed_merge_methods":["squash","rebase"]}}]}'
  seed_ruleset 6 '{"name":"files","target":"push","enforcement":"evaluate","bypass_actors":[],
    "rules":[{"type":"max_file_size","parameters":{"max_file_size":10}}]}'
}

@test "applying an export to the same repository changes nothing" {
  seed_varied_repo
  export_config
  assert_success
  baseline -c out.json
  assert_success
  assert_summary changed 0
  assert_no_writes
}

@test "an export applied to another repository reproduces it" {
  seed_varied_repo
  export_config
  seed_repo Organization private "$OWNER" copy
  baseline -c out.json -r copy
  assert_success
  assert_output --partial 'Target repository: acme/copy'
  assert_output --partial 'Changed: create ruleset "main" from file'
  assert_output --partial 'Changed: create ruleset "files" from file'
  assert_output --partial 'Changed: team platform access from none to push'

  # The copy now exports the same, apart from its name.
  baseline -o "$OWNER" -r copy --export-config copy.json
  assert_success
  [ "$(jq -S 'del(.repository.name)' out.json)" = "$(jq -S 'del(.repository.name)' copy.json)" ] \
    || fail "$(diff <(jq -S 'del(.repository.name)' out.json) <(jq -S 'del(.repository.name)' copy.json))"
}

@test "create_if_missing can be added to an export to create the target" {
  seed_varied_repo
  export_config
  jq '.repository.create_if_missing = true' out.json > create.json
  baseline -c create.json -r brand-new
  assert_success
  assert_output --partial 'Changed: create private repository acme/brand-new'
}
