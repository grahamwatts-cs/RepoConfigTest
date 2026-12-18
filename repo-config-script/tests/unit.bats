#!/usr/bin/env bats
# The script's helper functions, tested directly.
#
# The script refuses to be sourced and calls main at the end, so this loads a
# copy with the start-up guard and the call to main removed. If the script
# gains a "only run main when executed" guard, this can source it directly.

load helpers/common

setup() {
  common_setup
  local functions="${BATS_TEST_TMPDIR}/functions.bash"
  awk '/^set -u$/ { on = 1; next } /^set -o pipefail$/ { next } /^main "\$@"$/ { next } on' "$SCRIPT" > "$functions"
  grep -q '^format_json()' "$functions" || fail "Could not extract the script's functions"
  # shellcheck source=/dev/null
  source "$functions"
}

# ---------------------------------------------------------------------------
# Text helpers
# ---------------------------------------------------------------------------

@test "trim removes leading and trailing whitespace, including CR" {
  run trim $'  \t value with  spaces \r '
  assert_output 'value with  spaces'
}

@test "trim of blank text is empty" {
  run trim '   '
  assert_output ''
}

@test "split_list puts each trimmed item on its own line and drops blanks" {
  run split_list ' a, b ,,c ,  '
  assert_output $'a\nb\nc'
}

@test "split_list of a single item" {
  run split_list 'only'
  assert_output 'only'
}

@test "list_contains matches whole items only" {
  list_contains 'deletion, pull_request' pull_request
  run list_contains 'deletion, pull_request_x' pull_request
  assert_failure
}

@test "is_one_of" {
  is_one_of b a b c
  run is_one_of d a b c
  assert_failure
}

@test "json_string escapes quotes and backslashes" {
  run json_string 'say "hi" \ bye'
  assert_output '"say \"hi\" \\ bye"'
  jq -e . <<< "$output" > /dev/null
}

@test "json_string_array builds a JSON array from a list" {
  run json_string_array 'a, "b", c\d'
  assert_output '["a","\"b\"","c\\d"]'
  [ "$(jq -c . <<< "$output")" = '["a","\"b\"","c\\d"]' ]
}

@test "json_string_array of a blank list is empty" {
  run json_string_array ''
  assert_output '[]'
}

@test "is_name accepts GitHub names and rejects others" {
  local name
  for name in acme my-org repo.name under_score A1; do
    is_name "$name" || fail "rejected ${name}"
  done
  for name in '' 'a b' 'a/b' 'a:b' 'a;b' '$x'; do
    ! is_name "$name" || fail "accepted ${name}"
  done
}

@test "is_number accepts whole numbers only" {
  is_number 0
  is_number 15368
  run is_number -1
  assert_failure
  run is_number 1.5
  assert_failure
  run is_number ''
  assert_failure
}

@test "default_bypass_mode is pull_request for branches and always otherwise" {
  [ "$(default_bypass_mode branch)" = pull_request ]
  [ "$(default_bypass_mode tag)" = always ]
  [ "$(default_bypass_mode push)" = always ]
}

@test "same_lines ignores line order" {
  printf 'a\nb\n' > one
  printf 'b\na\n' > two
  same_lines one two
  printf 'a\nc\n' > three
  run same_lines one three
  assert_failure
}

# ---------------------------------------------------------------------------
# format_json, which lays out exports and ruleset files for comparison
# ---------------------------------------------------------------------------

@test "format_json indents objects and arrays by two spaces" {
  run format_json <<< '{"a":1,"b":[true,null],"c":{"d":"e"}}'
  assert_output '{
  "a": 1,
  "b": [
    true,
    null
  ],
  "c": {
    "d": "e"
  }
}'
}

@test "format_json keeps empty arrays and objects on one line" {
  run format_json <<< '{"a":[],"b":{}}'
  assert_output '{
  "a": [],
  "b": {}
}'
}

@test "format_json leaves strings untouched, including escapes and brackets" {
  local input='{"s":"a, b: {c} [d] \"q\" \\\\ end","t":"  spaced  "}'
  run format_json <<< "$input"
  [ "$(jq -c . <<< "$output")" = "$(jq -c . <<< "$input")" ]
}

@test "format_json output does not depend on the input layout" {
  local compact pretty
  compact=$(format_json <<< '{"a":[1,2],"b":{"c":"d"}}')
  pretty=$(printf '{\r\n\t"a" : [ 1,\n 2 ],\n  "b": {"c":   "d"}\n}\n' | format_json)
  [ "$compact" = "$pretty" ]
}

@test "format_json matches the layout jq produces with --indent 2" {
  local input='{"name":"x","rules":[{"type":"deletion"},{"type":"pull_request","parameters":{"n":1,"m":["squash"]}}],"e":[]}'
  [ "$(format_json <<< "$input")" = "$(jq --indent 2 . <<< "$input")" ]
}

@test "top_level_string reads only top level keys" {
  format_json <<< '{"rules":[{"name":"inner"}],"name":"outer \"q\"","target":"branch"}' > f.json
  [ "$(top_level_string f.json name)" = 'outer "q"' ]
  [ "$(top_level_string f.json target)" = branch ]
  [ -z "$(top_level_string f.json missing)" ]
}

# ---------------------------------------------------------------------------
# The jq filters that read GitHub's responses
# ---------------------------------------------------------------------------

@test "RULESET_FILTER reads a ruleset into comparison lines" {
  run jq -r "$RULESET_FILTER" <<< '{"target":"branch","enforcement":"active",
    "conditions":{"ref_name":{"include":["~ALL"],"exclude":["refs/heads/x"]}},
    "bypass_actors":[{"actor_type":"Team","actor_id":5,"bypass_mode":"always"}],
    "rules":[{"type":"deletion"},
      {"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":true,
        "required_status_checks":[{"context":"build","integration_id":15368},{"context":"lint"}]}},
      {"type":"max_file_size","parameters":{"max_file_size":5}}]}'
  assert_output 'target=branch
enforcement=active
include=~ALL
exclude=refs/heads/x
bypass=Team:5:always
rule=deletion
rule=required_status_checks
rule=max_file_size
strict=true
check=build:15368
check=lint:any
max_file_size=5'
}

@test "EXPORT_FILTER keeps only the fields the API accepts, and drops nulls" {
  run jq -c "$EXPORT_FILTER" <<< '{"id":1,"name":"n","target":"push","enforcement":"active","bypass_actors":[],
    "conditions":null,"rules":[],"source":"o/r","_links":{}}'
  assert_output '{"name":"n","target":"push","enforcement":"active","bypass_actors":[],"rules":[]}'
}

@test "JSON_SETTINGS_FILTER flattens a JSON config to section, key, value" {
  run jq -r "$JSON_SETTINGS_FILTER" <<< '{"repository":{"owner":"o","description":"a\tb"},
    "actions":{"patterns_allowed":["x","y"],"manage":true},"teams":{"t":"push"},"rulesets":[{"name":"r"}]}'
  assert_output $'repository\towner\to\nrepository\tdescription\ta b\nactions\tpatterns_allowed\tx,y\nactions\tmanage\ttrue\nteams\tt\tpush'
}
