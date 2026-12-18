#!/usr/bin/env bats
# What the script writes to GitHub, and what it leaves alone.

load helpers/common

setup() {
  common_setup
  seed_repo
}

# settings_only [INI BODY]: a config with no managed rulesets.
settings_only() {
  write_ini settings.ini "${1:-}
${NO_RULESETS}"
}

# ---------------------------------------------------------------------------
# Repository
# ---------------------------------------------------------------------------

@test "a repository that matches the config is left untouched" {
  baseline -c "$(settings_only)"
  assert_success
  assert_no_writes
  assert_summary changed 0
  assert_summary failed 0
  assert_output --partial 'Unchanged: repository settings'
}

@test "only the settings that differ are sent, in one request" {
  patch_api "repos/${OWNER}/${REPO}" '.has_issues = true | .delete_branch_on_merge = false'
  baseline -c "$(settings_only 'description = Payments')"
  assert_success
  assert_output --partial 'Changed: repository settings (description, has_issues, delete_branch_on_merge)'
  [ "$(write_count)" -eq 1 ]
  run jq -cS . <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")"
  assert_output '{"delete_branch_on_merge":true,"description":"Payments","has_issues":false}'
}

@test "a description of true or false is sent as a string" {
  baseline -c "$(settings_only 'description = true')"
  assert_success
  [ "$(jq -r '.description | type' <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")")" = string ]
}

@test "quotes and backslashes in a description are escaped" {
  baseline -c "$(settings_only 'description = The "core" C:\repo')"
  assert_success
  [ "$(jq -r .description <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")")" = 'The "core" C:\repo' ]
}

@test "the squash title is sent whenever the squash message is" {
  patch_api "repos/${OWNER}/${REPO}" '.squash_merge_commit_message = "BLANK"'
  baseline -c "$(settings_only)"
  assert_success
  run jq -cS . <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")"
  assert_output '{"squash_merge_commit_message":"PR_BODY","squash_merge_commit_title":"PR_TITLE"}'
}

@test "visibility is not changed unless change_visibility = true" {
  baseline -c "$(settings_only 'visibility = public')"
  assert_success
  assert_output --partial 'Repository is private but the config says public. Not changed: change_visibility is false'
  assert_no_writes
}

@test "visibility is changed when change_visibility = true" {
  baseline -c "$(settings_only 'visibility = internal
change_visibility = true')"
  assert_success
  [ "$(jq -r .visibility <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")")" = internal ]
}

@test "allow_forking is applied to a private organisation repository" {
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = true'
  baseline -c "$(settings_only)"
  assert_success
  [ "$(jq -c . <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")")" = '{"allow_forking":false}' ]
}

@test "allow_forking is skipped on a public organisation repository" {
  seed_repo Organization public
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = true'
  baseline -c "$(settings_only 'visibility = public')"
  assert_success
  assert_output --partial '[WARN] Skipped: allow_forking applies only to private or internal organisation repositories'
  assert_no_writes
}

@test "allow_forking is skipped on a personal repository" {
  seed_repo User private
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = true'
  baseline -c "$(settings_only)"
  assert_success
  assert_output --partial 'Skipped: allow_forking'
  assert_no_writes
}

@test "allow_forking follows the visibility the run will leave" {
  seed_repo Organization public
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = true'
  baseline -c "$(settings_only 'change_visibility = true')"
  assert_success
  run jq -cS . <<< "$(body_of PATCH "repos/${OWNER}/${REPO}")"
  assert_output '{"allow_forking":false,"visibility":"private"}'
}

@test "discussions are changed with gh repo edit" {
  baseline -c "$(settings_only 'has_discussions = true')"
  assert_success
  assert_output --partial 'Changed: set discussions to true'
  run writes
  assert_output "EDIT repo/${OWNER}/${REPO} --enable-discussions=true"
}

@test "when the combined update is rejected, settings are sent one at a time" {
  patch_api "repos/${OWNER}/${REPO}" '.has_issues = true | .squash_merge_commit_message = "BLANK"'
  fail_call PATCH "repos/${OWNER}/${REPO}" 1 'gh: Validation Failed (HTTP 422)'
  baseline -c "$(settings_only)"
  assert_success
  assert_output --partial '[WARN] Combined settings update rejected, applying one at a time'
  assert_output --partial 'Changed: repository setting has_issues'
  assert_output --partial 'Changed: repository setting squash_merge_commit_message'
  run writes
  assert_line "PATCH repos/${OWNER}/${REPO} {\"has_issues\":false}"
  assert_line "PATCH repos/${OWNER}/${REPO} {\"squash_merge_commit_message\":\"PR_BODY\",\"squash_merge_commit_title\":\"PR_TITLE\"}"
}

@test "a setting rejected on its own counts as failed and the run exits 1" {
  patch_api "repos/${OWNER}/${REPO}" '.allow_forking = true | .has_wiki = true'
  fail_call PATCH "repos/${OWNER}/${REPO}" 2 'gh: forking is controlled by the organisation (HTTP 422)'
  baseline -c "$(settings_only)"
  assert_failure 1
  assert_output --partial '[ERROR] Failed: repository setting allow_forking'
  assert_output --partial 'Changed: repository setting has_wiki'
  assert_summary failed 1
  # Later steps still run.
  assert_output --partial 'Unchanged: workflow token permissions'
}

# ---------------------------------------------------------------------------
# Finding or creating the repository
# ---------------------------------------------------------------------------

@test "a missing repository stops the run with exit 1" {
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only)"
  assert_failure 1
  assert_output --partial 'Repository acme/widgets was not found, or you cannot see it'
  assert_no_writes
}

@test "an error other than 404 reading the repository exits 1" {
  fail_call GET "repos/${OWNER}/${REPO}" 1 'gh: Bad credentials (HTTP 401)'
  baseline -c "$(settings_only)"
  assert_failure 1
  assert_output --partial 'Failed to read repository acme/widgets'
  assert_output --partial 'HTTP 401'
}

@test "without admin permission it exits 3" {
  patch_api "repos/${OWNER}/${REPO}" '.permissions.admin = false'
  baseline -c "$(settings_only)"
  assert_failure 3
  assert_output --partial 'Admin permission on acme/widgets is required'
  assert_no_writes
}

@test "an archived repository exits 3" {
  patch_api "repos/${OWNER}/${REPO}" '.archived = true'
  baseline -c "$(settings_only)"
  assert_failure 3
  assert_output --partial 'Repository acme/widgets is archived'
}

@test "create_if_missing creates an organisation repository with the configured visibility" {
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true
visibility = internal')"
  assert_success
  assert_output --partial 'Changed: create internal repository acme/widgets'
  run jq -cS . <<< "$(body_of POST "orgs/${OWNER}/repos")"
  assert_output '{"auto_init":true,"name":"widgets","visibility":"internal"}'
}

@test "a created repository then has the baseline applied, and a second run changes nothing" {
  rm -rf "$(api_file "repos/${OWNER}/${REPO}")" "${MOCK_GH_STATE}/api/repos/${OWNER}/${REPO}"
  local config
  config=$(settings_only 'create_if_missing = true')
  baseline -c "$config"
  assert_success
  assert_output --partial 'Changed: repository settings'
  assert_output --partial 'Changed: enable vulnerability alerts'
  assert_output --partial 'Changed: Actions permissions'
  : > "${MOCK_GH_STATE}/writes.log"
  baseline -c "$config"
  assert_success
  assert_summary changed 0
  assert_no_writes
}

@test "create_if_missing creates a personal repository under your own account" {
  seed_repo User private
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true
visibility = public')"
  assert_success
  run jq -cS . <<< "$(body_of POST user/repos)"
  assert_output '{"auto_init":true,"name":"widgets","private":false}'
}

@test "a personal repository can only be created under your own account" {
  seed_repo User private
  seed_api user '{"login":"someone-else"}'
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true')"
  assert_failure 3
  assert_output --partial 'You can only create a personal repository under your own account'
  assert_no_writes
}

@test "the owner login comparison ignores case" {
  seed_repo User private
  seed_api user '{"login":"ACME"}'
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true')"
  refute_output --partial 'You can only create a personal repository'
  assert_output --partial 'Changed: create private repository acme/widgets'
}

@test "a personal repository cannot be internal" {
  seed_repo User private
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true
visibility = internal')"
  assert_failure 2
  assert_output --partial 'Personal repositories cannot be internal'
}

@test "a dry run only reports that a missing repository would be created" {
  rm "$(api_file "repos/${OWNER}/${REPO}")"
  baseline -c "$(settings_only 'create_if_missing = true')" --dry-run
  assert_success
  assert_output --partial 'Dry run, would apply: create private repository acme/widgets'
  assert_output --partial 'Dry run: the repository does not exist, so there is nothing to compare'
  assert_summary would_change 1
  assert_no_writes
}

# ---------------------------------------------------------------------------
# Dry run
# ---------------------------------------------------------------------------

@test "a dry run writes nothing and reports would_change" {
  patch_api "repos/${OWNER}/${REPO}" '.has_wiki = true'
  disable_alerts
  seed_team platform 11 read
  baseline -c "$(write_ini d.ini '[teams]
platform = push')" --dry-run
  assert_success
  assert_no_writes
  assert_output --partial 'Starting gh-repo-baseline 2.2.0 (dry_run=true)'
  assert_output --partial 'Dry run, would apply: repository settings (has_wiki)'
  assert_output --partial 'Dry run, would apply: enable vulnerability alerts'
  assert_output --partial 'Dry run, would apply: team platform access from read to push'
  assert_output --partial 'Dry run, would apply: create ruleset "protect-main"'
  refute_output --partial 'Summary: changed='
}

@test "a dry run reports the same changes a real run makes" {
  patch_api "repos/${OWNER}/${REPO}" '.has_wiki = true'
  disable_alerts
  local config
  config=$(write_ini d.ini '')
  baseline -c "$config" --dry-run
  local planned
  planned=$(grep -o 'would apply: .*' <<< "$output" | sed 's/would apply: //' | sort)
  baseline -c "$config"
  assert_success
  [ "$planned" = "$(grep -o 'Changed: .*' <<< "$output" | sed 's/Changed: //' | sort)" ]
}

# ---------------------------------------------------------------------------
# Retries and failures
# ---------------------------------------------------------------------------

@test "gateway errors on reads are retried twice" {
  fail_call GET "repos/${OWNER}/${REPO}/actions/permissions" 2 'gh: Bad Gateway (HTTP 502)'
  baseline -c "$(settings_only)"
  assert_success
  assert_output --partial '[WARN] GitHub gateway error, retry 1 of 2'
  assert_output --partial '[WARN] GitHub gateway error, retry 2 of 2'
  assert_output --partial 'Unchanged: Actions permissions'
}

@test "a third gateway error is a failure" {
  fail_call GET "repos/${OWNER}/${REPO}/actions/permissions" 3 'gh: Gateway Timeout (HTTP 504)'
  baseline -c "$(settings_only)"
  assert_failure 1
  assert_output --partial 'Failed to read Actions permissions'
}

@test "errors other than gateway errors are not retried" {
  fail_call GET "repos/${OWNER}/${REPO}/actions/permissions" 1 'gh: Not Allowed (HTTP 403)'
  baseline -c "$(settings_only)"
  assert_failure 1
  refute_output --partial 'retry'
}

@test "POST requests are never retried" {
  fail_call POST "repos/${OWNER}/${REPO}/rulesets" 1 'gh: Bad Gateway (HTTP 502)'
  baseline -c "$(write_ini r.ini '[ruleset "r"]
include = ~ALL
rules = deletion')"
  assert_failure 1
  refute_output --partial 'retry'
  [ "$(grep -c "^POST repos/${OWNER}/${REPO}/rulesets$" "${MOCK_GH_STATE}/calls.log")" -eq 1 ]
}

@test "a failed write does not stop later steps" {
  disable_alerts
  fail_call PUT "repos/${OWNER}/${REPO}/vulnerability-alerts" 1 'gh: Forbidden (HTTP 403)'
  patch_api "repos/${OWNER}/${REPO}/actions/permissions/workflow" '.default_workflow_permissions = "write"'
  baseline -c "$(settings_only)"
  assert_failure 1
  assert_output --partial '[ERROR] Failed: enable vulnerability alerts'
  assert_output --partial 'Changed: workflow token permissions'
  assert_summary changed 1
  assert_summary failed 1
}

# ---------------------------------------------------------------------------
# Security
# ---------------------------------------------------------------------------

@test "vulnerability alerts are enabled" {
  disable_alerts
  baseline -c "$(settings_only)"
  assert_success
  run writes
  assert_output "PUT repos/${OWNER}/${REPO}/vulnerability-alerts "
}

@test "vulnerability alerts are disabled" {
  baseline -c "$(settings_only '[security]
vulnerability_alerts = false')"
  assert_success
  run writes
  assert_output "DELETE repos/${OWNER}/${REPO}/vulnerability-alerts "
}

@test "a blank vulnerability_alerts is not read or changed" {
  baseline -c "$(settings_only '[security]
vulnerability_alerts =')"
  assert_success
  refute_output --partial 'vulnerability alerts'
  run ! grep -q vulnerability-alerts "${MOCK_GH_STATE}/calls.log"
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

@test "manage = false leaves Actions alone" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions" '.allowed_actions = "all"'
  baseline -c "$(settings_only '[actions]
manage = false')"
  assert_success
  run ! grep -q actions "${MOCK_GH_STATE}/calls.log"
}

@test "Actions permissions are sent when they differ" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions" '.allowed_actions = "all" | .sha_pinning_required = false'
  baseline -c "$(settings_only)"
  assert_success
  run jq -cS . <<< "$(body_of PUT "repos/${OWNER}/${REPO}/actions/permissions")"
  assert_output '{"allowed_actions":"selected","enabled":true,"sha_pinning_required":true}'
}

@test "the allowed list is not managed unless allowed_actions = selected" {
  baseline -c "$(settings_only '[actions]
allowed_actions = local_only')"
  assert_success
  run ! grep -q selected-actions "${MOCK_GH_STATE}/calls.log"
}

@test "the allowed list compares patterns in any order" {
  local config
  config=$(settings_only '[actions]
patterns_allowed = b/*, a/*')
  seed_api "repos/${OWNER}/${REPO}/actions/permissions/selected-actions" \
    '{"github_owned_allowed":true,"verified_allowed":false,"patterns_allowed":["a/*","b/*"]}'
  baseline -c "$config"
  assert_success
  assert_output --partial 'Unchanged: allowed Actions list'
}

@test "workflow token permissions are sent when they differ" {
  patch_api "repos/${OWNER}/${REPO}/actions/permissions/workflow" '.can_approve_pull_request_reviews = true'
  baseline -c "$(settings_only)"
  assert_success
  run jq -cS . <<< "$(body_of PUT "repos/${OWNER}/${REPO}/actions/permissions/workflow")"
  assert_output '{"can_approve_pull_request_reviews":false,"default_workflow_permissions":"read"}'
}

@test "a failed Actions read is reported as would apply in a dry run" {
  fail_call GET "repos/${OWNER}/${REPO}/actions/permissions" 1 'gh: Conflict (HTTP 409)'
  baseline -c "$(settings_only)" --dry-run
  assert_success
  assert_output --partial 'Dry run, would apply: Actions permissions'
}

# ---------------------------------------------------------------------------
# Teams
# ---------------------------------------------------------------------------

@test "a team with the right access is unchanged, using GitHub's role names" {
  seed_team readers 1 read
  seed_team writers 2 write
  seed_team leads 3 maintain
  baseline -c "$(settings_only '[teams]
readers = pull
writers = push
leads = maintain')"
  assert_success
  assert_output --partial 'Unchanged: team readers (pull)'
  assert_output --partial 'Unchanged: team writers (push)'
  assert_output --partial 'Unchanged: team leads (maintain)'
  assert_no_writes
}

@test "a team's access is changed" {
  seed_team platform 1 read
  baseline -c "$(settings_only '[teams]
platform = admin')"
  assert_success
  assert_output --partial 'Changed: team platform access from read to admin'
  [ "$(body_of PUT "orgs/${OWNER}/teams/platform/repos/${OWNER}/${REPO}")" = '{"permission":"admin"}' ]
}

@test "a team without access is given it" {
  seed_team platform 1
  baseline -c "$(settings_only '[teams]
platform = triage')"
  assert_success
  assert_output --partial 'Changed: team platform access from none to triage'
}

@test "a blank team permission is left alone" {
  baseline -c "$(settings_only '[teams]
platform =')"
  assert_success
  run ! grep -q teams/platform "${MOCK_GH_STATE}/calls.log"
}

@test "teams are skipped with a warning on a personal repository" {
  seed_repo User private
  baseline -c "$(settings_only '[teams]
platform = push')"
  assert_success
  assert_output --partial '[WARN] Skipped: [teams] needs an organisation, and acme is a user account'
  assert_no_writes
}

@test "a failed team read is reported and the next team still runs" {
  seed_team first 1 read
  seed_team second 2 read
  fail_call GET "orgs/${OWNER}/teams/first/repos/${OWNER}/${REPO}" 1 'gh: Forbidden (HTTP 403)'
  baseline -c "$(settings_only '[teams]
first = push
second = push')"
  assert_failure 1
  assert_output --partial 'Failed to read access for team first'
  assert_output --partial 'Changed: team second access from read to push'
}
