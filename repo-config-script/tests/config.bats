#!/usr/bin/env bats
# INI and JSON parsing, validation, and how config files combine with the
# built-in defaults. A config error must exit 2 before anything is written.

load helpers/common

setup() {
  common_setup
  seed_repo
}

# rejects CONTENT MESSAGE: the INI body (after [repository]) fails validation.
rejects() {
  local file
  file=$(write_ini bad.ini "$1")
  baseline -c "$file"
  assert_failure 2
  assert_output --partial "$2"
  assert_output --partial 'configuration error(s). Nothing was changed.'
  assert_no_writes
}

# accepts CONTENT: the INI body passes validation in a dry run.
accepts() {
  local file
  file=$(write_ini good.ini "$1")
  baseline -c "$file" --dry-run
  assert_success
}

# ---------------------------------------------------------------------------
# Syntax
# ---------------------------------------------------------------------------

@test "comments with # and ; on their own lines are ignored" {
  accepts "# a comment
; another
${NO_RULESETS}"
}

@test "a trailing ' #' or ' ;' comment is removed from a value" {
  local file
  file=$(write_ini c.ini "description = Payments service # who owns it
${NO_RULESETS}")
  patch_api "repos/${OWNER}/${REPO}" '.description = "Payments service"'
  baseline -c "$file" --dry-run
  assert_success
  assert_output --partial 'Unchanged: repository settings'
}

@test "a blank value followed by a comment is blank" {
  local file
  file=$(write_ini c.ini "[security]
vulnerability_alerts = # leave alone
${NO_RULESETS}")
  disable_alerts
  baseline -c "$file" --dry-run
  assert_success
  refute_output --partial 'vulnerability alerts'
}

@test "a # without a space before it stays part of the value" {
  local file
  file=$(write_ini c.ini "description = Ticket#42
${NO_RULESETS}")
  baseline -c "$file" --dry-run
  assert_success
  assert_output --partial 'would apply: repository settings (description)'
}

@test "CRLF line endings and a byte order mark are accepted" {
  printf '\xef\xbb\xbf[repository]\r\nowner = %s\r\nname = %s\r\nhas_wiki = true\r\n[ruleset "unused"]\r\nenabled = false\r\n' \
    "$OWNER" "$REPO" > crlf.ini
  baseline -c crlf.ini --dry-run
  assert_success
  assert_output --partial 'Target repository: acme/widgets'
  assert_output --partial 'would apply: repository settings (has_wiki)'
}

@test "a file without a final newline keeps its last line" {
  printf '[repository]\nowner = %s\nname = %s\n[ruleset "unused"]\nenabled = false\n[repository]\nhas_wiki = true' \
    "$OWNER" "$REPO" > nonl.ini
  baseline -c nonl.ini --dry-run
  assert_success
  assert_output --partial 'repository settings (has_wiki)'
}

@test "spaces around keys, values and section names are ignored" {
  printf '  [ repository ]  \n  owner   =   %s  \n name=%s\n[ruleset "unused"]\n enabled =false\n' "$OWNER" "$REPO" > spaced.ini
  baseline -c spaced.ini --dry-run
  assert_success
  assert_output --partial 'Target repository: acme/widgets'
}

@test "the last definition of a key wins" {
  accepts "has_wiki = true
has_wiki = false
${NO_RULESETS}"
  assert_output --partial 'Unchanged: repository settings'
}

@test "an unknown section is rejected" {
  rejects "[repo]
owner = x" 'unknown section [repo]'
}

@test "an unknown key is rejected, with its line number" {
  rejects "has_wikis = true" "line 5: unknown key 'has_wikis'"
}

@test "an unknown ruleset key is rejected" {
  rejects '[ruleset "r"]
include = ~ALL
rules = deletion
approvals = 2' "unknown key 'approvals'"
}

@test "a line that is not key = value is rejected" {
  rejects "has_wiki" 'expected key = value'
}

@test "a key before any section is rejected" {
  printf 'owner = %s\n' "$OWNER" > nosection.ini
  baseline -c nosection.ini -r "$REPO"
  assert_failure 2
  assert_output --partial "key 'owner' is outside any section"
}

@test "every problem is reported, not just the first" {
  rejects "has_wiki = maybe
visibility = secret
[teams]
devs = write" "[repository] has_wiki: 'maybe' is not one of: true false"
  assert_output --partial "[repository] visibility: 'secret' is not one of"
  assert_output --partial "[teams] devs: 'write' is not one of"
  assert_output --partial '3 configuration error(s)'
}

# ---------------------------------------------------------------------------
# [repository], [security], [actions], [teams]
# ---------------------------------------------------------------------------

@test "booleans must be lower case true or false" {
  rejects "allow_forking = True" "[repository] allow_forking: 'True' is not one of: true false"
}

@test "visibility must be private, internal or public" {
  rejects "visibility = hidden" "'hidden' is not one of: private internal public"
}

@test "squash_merge_commit_title must be a known value" {
  rejects "squash_merge_commit_title = TITLE" "squash_merge_commit_title: 'TITLE' is not one of"
}

@test "squash_merge_commit_message must be a known value" {
  rejects "squash_merge_commit_message = BODY" "squash_merge_commit_message: 'BODY' is not one of"
}

@test "squash_merge_commit_message needs a title" {
  rejects "squash_merge_commit_title =
squash_merge_commit_message = BLANK" 'squash_merge_commit_message also needs squash_merge_commit_title'
}

@test "at least one merge method must be enabled" {
  rejects "allow_squash_merge = false" 'at least one merge method must be enabled'
}

@test "a blank merge method is not counted as disabled" {
  accepts "allow_squash_merge =
${NO_RULESETS}"
}

@test "[security] vulnerability_alerts must be boolean" {
  rejects "[security]
vulnerability_alerts = on" "[security] vulnerability_alerts: 'on' is not one of"
}

@test "[actions] allowed_actions must be a known value" {
  rejects "[actions]
allowed_actions = some" "[actions] allowed_actions: 'some' is not one of: all local_only selected"
}

@test "[actions] default_workflow_permissions must be read or write" {
  rejects "[actions]
default_workflow_permissions = admin" "[actions] default_workflow_permissions: 'admin' is not one of: read write"
}

@test "[actions] booleans cannot be blank while managed" {
  rejects "[actions]
sha_pinning_required =" '[actions] sha_pinning_required cannot be blank'
}

@test "[actions] values are not checked when manage = false" {
  accepts "[actions]
manage = false
allowed_actions = nonsense
${NO_RULESETS}"
}

@test "[teams] permission must be a known value" {
  rejects "[teams]
platform = write" "[teams] platform: 'write' is not one of: pull triage push maintain admin"
}

@test "[teams] slug must be a valid name" {
  rejects "[teams]
bad/slug = push" "[teams] invalid team slug 'bad/slug'"
}

@test "owner and repository names are checked" {
  local file
  file=$(write_ini n.ini "$NO_RULESETS")
  baseline -c "$file" -o 'bad owner' -r 'bad/repo'
  assert_failure 2
  assert_output --partial 'repository owner is missing or invalid'
  assert_output --partial 'repository name is missing or invalid'
}

@test "--owner and --repo override the file" {
  seed_repo Organization private other-org other-repo
  local file
  file=$(write_ini n.ini "$NO_RULESETS")
  baseline -c "$file" -o other-org -r other-repo --dry-run
  assert_success
  assert_output --partial 'Target repository: other-org/other-repo'
}

# ---------------------------------------------------------------------------
# Rulesets
# ---------------------------------------------------------------------------

@test "a ruleset needs rules" {
  rejects '[ruleset "r"]
include = ~ALL' 'ruleset "r": rules is empty'
}

@test "an unknown rule is rejected" {
  rejects '[ruleset "r"]
include = ~ALL
rules = deletion, no_force_push' "ruleset \"r\": unknown rule 'no_force_push'"
}

@test "branch rules are rejected in a push ruleset" {
  rejects '[ruleset "r"]
target = push
rules = deletion' "rule 'deletion' is not valid for a push ruleset"
}

@test "push rules are rejected in a branch ruleset" {
  rejects '[ruleset "r"]
include = ~ALL
rules = max_file_size
max_file_size_mb = 5' "rule 'max_file_size' needs target = push"
}

@test "branch and tag rulesets need include" {
  rejects '[ruleset "r"]
target = tag
rules = deletion' 'include is required for tag rulesets'
}

@test "push rulesets do not need include" {
  accepts '[ruleset "r"]
target = push
rules = max_file_path_length
max_file_path_length = 200'
}

@test "each push rule needs its value" {
  rejects '[ruleset "r"]
target = push
rules = file_extension_restriction, file_path_restriction, max_file_size, max_file_path_length' \
    "rule 'file_extension_restriction' needs restricted_file_extensions"
  assert_output --partial "rule 'file_path_restriction' needs restricted_file_paths"
  assert_output --partial "rule 'max_file_size' needs max_file_size_mb"
  assert_output --partial "rule 'max_file_path_length' needs max_file_path_length"
}

@test "ruleset target must be known" {
  rejects '[ruleset "r"]
target = commit
include = ~ALL
rules = deletion' "ruleset \"r\" target: 'commit' is not one of: branch tag push"
}

@test "ruleset enforcement must be known" {
  rejects '[ruleset "r"]
enforcement = on
include = ~ALL
rules = deletion' "ruleset \"r\" enforcement: 'on' is not one of: active disabled evaluate"
}

@test "numbers must be whole numbers" {
  rejects '[ruleset "r"]
include = ~ALL
rules = pull_request
required_approving_review_count = two' 'required_approving_review_count must be a whole number'
}

@test "ruleset booleans are checked" {
  rejects '[ruleset "r"]
include = ~ALL
rules = pull_request
require_code_owner_review = yes' "require_code_owner_review: 'yes' is not one of: true false"
}

@test "allowed_merge_methods must be known" {
  rejects '[ruleset "r"]
include = ~ALL
rules = pull_request
allowed_merge_methods = squash, fast_forward' "allowed_merge_methods: 'fast_forward' is not one of"
}

@test "an allowed merge method must be enabled on the repository" {
  rejects '[ruleset "r"]
include = ~ALL
rules = pull_request
allowed_merge_methods = squash, rebase' "merge method 'rebase' is disabled by [repository] allow_rebase_merge"
}

@test "merge method 'merge' is checked against allow_merge_commit" {
  rejects '[ruleset "r"]
include = ~ALL
rules = pull_request
allowed_merge_methods = merge' "merge method 'merge' is disabled by [repository] allow_merge_commit"
}

@test "bypass modes must be known" {
  rejects '[ruleset "r"]
include = ~ALL
rules = deletion
bypass_teams = admins:sometimes' "bypass_teams mode: 'sometimes' is not one of"
}

@test "bypass mode pull_request is for branch rulesets only" {
  rejects '[ruleset "r"]
target = tag
include = ~ALL
rules = deletion
bypass_users = someone:pull_request' 'bypass_users: mode pull_request is only valid for branch rulesets'
}

@test "bypass names are checked" {
  rejects '[ruleset "r"]
include = ~ALL
rules = deletion
bypass_teams = bad name' "bypass_teams: invalid name 'bad name'"
}

@test "a disabled ruleset is not validated" {
  accepts '[ruleset "r"]
enabled = false
target = nonsense'
}

@test "ruleset enabled must be boolean" {
  rejects '[ruleset "r"]
enabled = yes
include = ~ALL
rules = deletion' "ruleset \"r\" enabled: 'yes' is not one of"
}

# ---------------------------------------------------------------------------
# How files combine with the defaults
# ---------------------------------------------------------------------------

@test "with no [ruleset] section the built-in rulesets apply" {
  local file
  file=$(write_ini n.ini "has_wiki = false")
  baseline -c "$file" --dry-run
  assert_success
  assert_output --partial 'Rulesets from built-in defaults: protect-main, protect-release-tags, block-sensitive-files'
}

@test "any [ruleset] section replaces all the built-in rulesets" {
  local file
  file=$(write_ini n.ini '[ruleset "protect-main"]
include = ~DEFAULT_BRANCH
rules = deletion')
  baseline -c "$file" --dry-run
  assert_success
  assert_output --partial 'Rulesets from config file: protect-main'
  refute_output --partial 'protect-release-tags'
}

@test "a ruleset with the default's name inherits nothing from it" {
  rejects '[ruleset "protect-main"]
bypass_teams = admins' 'ruleset "protect-main": rules is empty'
  assert_output --partial 'ruleset "protect-main": include is required'
}

@test "[repository] settings merge key by key with the defaults" {
  local file
  file=$(write_ini n.ini "has_wiki = true
${NO_RULESETS}")
  patch_api "repos/${OWNER}/${REPO}" '.has_issues = true | .has_wiki = true'
  baseline -c "$file" --dry-run
  assert_success
  # has_wiki now matches; has_issues still takes the default false.
  assert_output --partial 'would apply: repository settings (has_issues)'
}

@test "a blank [repository] value leaves that setting alone" {
  local file
  file=$(write_ini n.ini "has_issues =
${NO_RULESETS}")
  patch_api "repos/${OWNER}/${REPO}" '.has_issues = true'
  baseline -c "$file" --dry-run
  assert_success
  assert_output --partial 'Unchanged: repository settings'
}

@test "a list in the file replaces the default list" {
  local file
  file=$(write_ini n.ini "[actions]
patterns_allowed = my-org/*
${NO_RULESETS}")
  baseline -c "$file"
  assert_success
  [ "$(jq -c .patterns_allowed <<< "$(body_of PUT "repos/${OWNER}/${REPO}/actions/permissions/selected-actions")")" = '["my-org/*"]' ]
}

@test "a blank patterns_allowed means an empty list" {
  local file
  file=$(write_ini n.ini "[actions]
patterns_allowed =
${NO_RULESETS}")
  baseline -c "$file"
  assert_success
  [ "$(jq -c .patterns_allowed <<< "$(body_of PUT "repos/${OWNER}/${REPO}/actions/permissions/selected-actions")")" = '[]' ]
}

# ---------------------------------------------------------------------------
# JSON config
# ---------------------------------------------------------------------------

json_config() {
  printf '%s\n' "$1" > "${WORK}/config.json"
  baseline -c "${WORK}/config.json" "${@:2}"
}

@test "a JSON config is read like an INI file" {
  json_config '{"repository":{"owner":"acme","name":"widgets","has_wiki":true},"rulesets":[]}' --dry-run
  assert_success
  assert_output --partial 'would apply: repository settings (has_wiki)'
}

@test "JSON with no rulesets key uses the default rulesets" {
  json_config '{"repository":{"owner":"acme","name":"widgets"}}' --dry-run
  assert_success
  assert_output --partial 'Rulesets from built-in defaults'
}

@test "JSON with an empty rulesets list applies none" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"rulesets":[]}' --dry-run
  assert_success
  assert_output --partial 'Rulesets from config file: none'
}

@test "JSON lists become comma separated values" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"actions":{"patterns_allowed":["a/*","b/*"]},"rulesets":[]}'
  assert_success
  [ "$(jq -c .patterns_allowed <<< "$(body_of PUT "repos/${OWNER}/${REPO}/actions/permissions/selected-actions")")" = '["a/*","b/*"]' ]
}

@test "JSON null is a blank value" {
  patch_api "repos/${OWNER}/${REPO}" '.has_issues = true'
  json_config '{"repository":{"owner":"acme","name":"widgets","has_issues":null},"rulesets":[]}' --dry-run
  assert_success
  assert_output --partial 'Unchanged: repository settings'
}

@test "JSON with an unknown section is rejected" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"webhooks":{"x":1}}'
  assert_failure 2
  assert_output --partial 'unknown section "webhooks"'
}

@test "JSON with an unknown key is rejected" {
  json_config '{"repository":{"owner":"acme","name":"widgets","wiki":true}}'
  assert_failure 2
  assert_output --partial "unknown key 'wiki' in repository"
}

@test "invalid JSON is rejected" {
  json_config '{"repository": {'
  assert_failure 2
  assert_output --partial 'is not a valid JSON config'
}

@test "a JSON ruleset without a name is rejected" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"rulesets":[{"target":"branch"}]}'
  assert_failure 2
  assert_output --partial 'ruleset 1 has no name'
}

@test "a JSON ruleset name used twice is rejected" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"rulesets":[
    {"name":"r","target":"branch","enforcement":"active"},{"name":"r","target":"branch","enforcement":"active"}]}'
  assert_failure 2
  assert_output --partial 'ruleset "r" appears twice'
}

@test "a JSON ruleset with a bad target is rejected" {
  json_config '{"repository":{"owner":"acme","name":"widgets"},"rulesets":[{"name":"r","target":"commit","enforcement":"active"}]}'
  assert_failure 2
  assert_output --partial "target in"
  assert_output --partial "'commit' is not one of: branch tag push"
}

@test "a JSON config without jq exits 3" {
  local path
  path=$(restricted_path jq)
  printf '{"repository":{"owner":"acme","name":"widgets"}}\n' > c.json
  run env PATH="$path" "$SCRIPT" --log-dir "$LOG_DIR" -c c.json
  assert_failure 3
  assert_output --partial 'A JSON config file needs jq'
}
