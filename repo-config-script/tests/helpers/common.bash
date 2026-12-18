# Shared setup for the offline tests. Load with: load helpers/common

bats_require_minimum_version 1.5.0

bats_load_library bats-support
bats_load_library bats-assert

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_DIR="$(cd "${TESTS_DIR}/.." && pwd)"
SCRIPT="${PROJECT_DIR}/gh-repo-baseline.sh"
MOCK_BIN="${TESTS_DIR}/helpers/bin"

# The default target used across the tests.
OWNER=acme
REPO=widgets

common_setup() {
  WORK="${BATS_TEST_TMPDIR}"
  export MOCK_GH_STATE="${WORK}/gh"
  export MOCK_JQ
  MOCK_JQ="$(command -v jq)"
  export TMPDIR="${WORK}/tmp"
  export TZ=UTC
  ORIGINAL_PATH="$PATH"
  export PATH="${MOCK_BIN}:${PATH}"
  unset GH_HOST GH_TOKEN
  LOG_DIR="${WORK}/logs"
  mkdir -p "${MOCK_GH_STATE}/api" "$TMPDIR"
  cd "$WORK" || return 1
}

# Runs the script with its log in the test's own directory.
baseline() {
  run "$SCRIPT" --log-dir "$LOG_DIR" "$@"
}

# ---------------------------------------------------------------------------
# Simulated GitHub state
# ---------------------------------------------------------------------------

api_file() {
  printf '%s/api/%s.json' "$MOCK_GH_STATE" "$1"
}

# seed_api PATH JSON
seed_api() {
  local file
  file=$(api_file "$1")
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$2" | jq . > "$file"
}

# patch_api PATH JQ_FILTER: edit a seeded file in place.
patch_api() {
  local file
  file=$(api_file "$1")
  jq "$2" "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

# seed_repo [OWNER_TYPE] [VISIBILITY] [OWNER] [REPO]
# A repository that already matches every built-in default, with no rulesets.
seed_repo() {
  local type="${1:-Organization}" visibility="${2:-private}" owner="${3:-$OWNER}" repo="${4:-$REPO}"
  local slug="${owner}/${repo}"

  seed_api "users/${owner}" "{\"login\":\"${owner}\",\"id\":1,\"type\":\"${type}\"}"
  if [ "$type" = User ]; then
    seed_api user "{\"login\":\"${owner}\",\"id\":1}"
  else
    seed_api user '{"login":"mock-user","id":99}'
  fi

  seed_api "repos/${slug}" "$(jq -n --arg o "$owner" --arg t "$type" --arg n "$repo" --arg v "$visibility" '{
    id: 1, name: $n, full_name: "\($o)/\($n)", owner: {login: $o, type: $t},
    permissions: {admin: true}, archived: false, visibility: $v, private: ($v != "public"),
    description: null, default_branch: "main", allow_forking: false,
    has_issues: false, has_wiki: false, has_projects: false, has_discussions: false,
    allow_squash_merge: true, allow_merge_commit: false, allow_rebase_merge: false,
    allow_auto_merge: false, allow_update_branch: true, delete_branch_on_merge: true,
    squash_merge_commit_title: "PR_TITLE", squash_merge_commit_message: "PR_BODY"}')"
  enable_alerts "$slug"
  seed_api "repos/${slug}/actions/permissions" '{"enabled":true,"allowed_actions":"selected","sha_pinning_required":true}'
  seed_api "repos/${slug}/actions/permissions/selected-actions" \
    '{"github_owned_allowed":true,"verified_allowed":false,"patterns_allowed":["aws-actions/configure-aws-credentials@*"]}'
  seed_api "repos/${slug}/actions/permissions/workflow" \
    '{"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}'
  seed_api "repos/${slug}/rulesets" '[]'
  [ "$type" = Organization ] && seed_api "repos/${slug}/teams" '[]'
  return 0
}

# GitHub answers 204 with no body when alerts are on, and 404 when off.
enable_alerts() {
  local file
  file=$(api_file "repos/${1:-${OWNER}/${REPO}}/vulnerability-alerts")
  mkdir -p "$(dirname "$file")"
  : > "$file"
}

disable_alerts() {
  rm -f "$(api_file "repos/${1:-${OWNER}/${REPO}}/vulnerability-alerts")"
}

# seed_team SLUG ID [ROLE]   ROLE as GitHub reports it: read, write, maintain...
seed_team() {
  seed_api "orgs/${OWNER}/teams/$1" "{\"slug\":\"$1\",\"id\":$2}"
  if [ -n "${3:-}" ]; then
    seed_api "orgs/${OWNER}/teams/$1/repos/${OWNER}/${REPO}" "{\"role_name\":\"$3\"}"
  fi
}

seed_user() {
  seed_api "users/$1" "{\"login\":\"$1\",\"id\":$2,\"type\":\"User\"}"
}

# seed_ruleset ID JSON: a ruleset as GitHub returns it.
seed_ruleset() {
  local id="$1" json="$2"
  seed_api "repos/${OWNER}/${REPO}/rulesets/${id}" "$(jq --argjson id "$id" '. + {id: $id}' <<< "$json")"
  patch_api "repos/${OWNER}/${REPO}/rulesets" \
    ". + [$(jq -c --argjson id "$id" '{id: $id, name, target, enforcement}' <<< "$json")]"
}

# fail_call METHOD PATH COUNT MESSAGE
fail_call() {
  printf '%s %s %s %s\n' "$1" "$2" "$3" "$4" >> "${MOCK_GH_STATE}/failures"
}

# freeze_call METHOD PATH: the write is accepted but GitHub stores nothing.
freeze_call() {
  printf '%s %s\n' "$1" "$2" >> "${MOCK_GH_STATE}/frozen"
}

# ---------------------------------------------------------------------------
# Inspecting what the script did
# ---------------------------------------------------------------------------

writes() {
  cat "${MOCK_GH_STATE}/writes.log" 2> /dev/null || true
}

calls() {
  cat "${MOCK_GH_STATE}/calls.log" 2> /dev/null || true
}

assert_no_writes() {
  local made
  made=$(writes)
  [ -z "$made" ] || fail "Expected no writes to GitHub, got:
${made}"
}

write_count() {
  writes | grep -c . || true
}

# body_of METHOD PATH: the JSON body of the last matching write.
body_of() {
  writes | awk -v m="$1" -v p="$2" '$1 == m && $2 == p { line = $0 } END { sub(/^[^ ]+ [^ ]+ /, "", line); print line }'
}

# summary_value NAME: reads changed, would_change, unchanged, failed or warnings
# from the summary line in $output.
summary_value() {
  local line
  line=$(grep -o 'Summary: .*' <<< "$output" | tail -n 1)
  [ -n "$line" ] || fail "No summary line in output:
${output}"
  sed -n "s/.*[ :]$1=\([0-9]*\).*/\1/p" <<< "$line"
}

assert_summary() {
  local name="$1" expected="$2" actual
  actual=$(summary_value "$name")
  [ "$actual" = "$expected" ] || fail "Expected ${name}=${expected}, got ${name}=${actual}
${output}"
}

# ---------------------------------------------------------------------------
# Config files
# ---------------------------------------------------------------------------

# An INI section that leaves rulesets out of a test. Any [ruleset] section
# stops the defaults applying, and enabled = false skips this one.
NO_RULESETS='[ruleset "unused"]
enabled = false'

# write_ini NAME [CONTENT]: writes CONTENT, or standard input, after a
# [repository] section that names the default target.
write_ini() {
  local file="${WORK}/$1"
  {
    printf '[repository]\nowner = %s\nname = %s\n\n' "$OWNER" "$REPO"
    if [ $# -ge 2 ]; then printf '%s\n' "$2"; else cat; fi
  } > "$file"
  printf '%s' "$file"
}

# A PATH holding only what the script needs, less any tools named.
restricted_path() {
  local dir="${WORK}/restricted-bin" tool found
  rm -rf "$dir"
  mkdir -p "$dir"
  for tool in bash sh env date mkdir touch tr rm awk sed grep wc paste head tail cat sort cp mv cmp \
    mktemp dirname basename jq gh sleep ls; do
    is_excluded "$tool" "$@" && continue
    if [ -x "${MOCK_BIN}/${tool}" ]; then
      found="${MOCK_BIN}/${tool}"
    else
      found=$(PATH="$ORIGINAL_PATH" command -v "$tool") || continue
    fi
    ln -s "$found" "${dir}/${tool}"
  done
  printf '%s' "$dir"
}

is_excluded() {
  local wanted="$1"
  shift
  local item
  for item in "$@"; do
    [ "$item" = "$wanted" ] && return 0
  done
  return 1
}
