#!/usr/bin/env bash
#
# gh-repo-baseline.sh: apply a repository baseline through the GitHub CLI.
# Built-in defaults, overridden by an INI file. Safe to run repeatedly.
# If the file defines any ruleset, the built-in rulesets are not used.
# A .json config file needs jq. Everything else needs only gh.
# Runs on bash 3.2 or later. If started with zsh or sh, it restarts itself in bash.
#
# Exit codes: 0 success, 1 one or more changes failed, 2 usage or config error,
#             3 missing prerequisite or permission, 130 interrupted.

# This block must stay POSIX compatible and come before any bash syntax.
case "${ZSH_EVAL_CONTEXT:-}" in
  *:file*) echo "Run this script, do not source it." >&2; return 2 ;;
esac
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  echo "Run this script, do not source it." >&2
  return 2
fi

set -u
set -o pipefail

SCRIPT_NAME="gh-repo-baseline"
SCRIPT_VERSION="2.2.0"

DRY_RUN=false
CONFIG_PATH=""
CLI_OWNER=""
CLI_REPO=""
ENFORCEMENT_OVERRIDE=""
LOG_DIR="./logs"
LOG_FILE=""
ARGUMENT_ERROR=""
EXPORT_DIR=""
EXPORTED_NAMES=""
EXPORT_CONFIG=""
ACCEPT_UNVERIFIED=false
CONFIG_DIR="."
RULESETS_EXPLICIT=false
SOURCE_COUNT=0

TMP_DIR=""
STORE=""
OUT_FILE=""
ERR_FILE=""

OWNER=""
REPO=""
SLUG=""

COUNT_CHANGED=0
COUNT_UNCHANGED=0
COUNT_FAILED=0
COUNT_WARNINGS=0
VALIDATION_ERRORS=0
BYPASS_JSON=""
OWNER_TYPE=""
CURRENT_VISIBILITY=""

RULESET_KEYS="enabled source target enforcement include exclude bypass_teams bypass_users rules
required_approving_review_count dismiss_stale_reviews_on_push require_code_owner_review
require_last_push_approval required_review_thread_resolution allowed_merge_methods
strict_required_status_checks status_checks status_check_integration_id
restricted_file_extensions restricted_file_paths max_file_size_mb max_file_path_length"

# ---------------------------------------------------------------------------
# Built-in defaults
# ---------------------------------------------------------------------------

print_defaults() {
  cat <<'DEFAULTS_END'
# In [repository] and [security], a blank value means "do not manage this setting".

[repository]
owner =
name =
create_if_missing = false
visibility = private
# Visibility is only changed on an existing repository when this is true.
change_visibility = false
description =
default_branch = main
allow_forking = false
has_issues = false
has_wiki = false
has_projects = false
has_discussions = false
allow_squash_merge = true
allow_merge_commit = false
allow_rebase_merge = false
allow_auto_merge = false
allow_update_branch = true
delete_branch_on_merge = true
squash_merge_commit_title = PR_TITLE
squash_merge_commit_message = PR_BODY

[security]
vulnerability_alerts = true

[actions]
manage = true
allowed_actions = selected
sha_pinning_required = true
github_owned_allowed = true
verified_allowed = false
patterns_allowed = aws-actions/configure-aws-credentials@*
default_workflow_permissions = read
can_approve_pull_request_reviews = false

# team-slug = pull | triage | push | maintain | admin
[teams]

# The rulesets below apply only when your file has no [ruleset] section.
# If it has any, yours are the only rulesets used and nothing is inherited.

[ruleset "protect-main"]
target = branch
enforcement = active
include = ~DEFAULT_BRANCH
exclude =
# team-slug or team-slug:mode, comma separated. Mode: pull_request | always | exempt
bypass_teams =
# username or username:mode. Prefer a team: personal access is easy to forget.
bypass_users =
rules = deletion, non_fast_forward, required_linear_history, required_signatures, pull_request, required_status_checks
required_approving_review_count = 2
dismiss_stale_reviews_on_push = true
require_code_owner_review = true
require_last_push_approval = true
required_review_thread_resolution = true
allowed_merge_methods = squash
strict_required_status_checks = true
# Workflow job names. The status check rule is skipped while this is blank.
status_checks =
# 15368 is the GitHub Actions app. Blank accepts the check from any source.
status_check_integration_id = 15368

[ruleset "protect-release-tags"]
target = tag
enforcement = active
include = refs/tags/v*
rules = deletion, non_fast_forward, update

# Push rulesets need GitHub Team or Enterprise for private repositories.
[ruleset "block-sensitive-files"]
target = push
enforcement = active
rules = file_extension_restriction, max_file_size
restricted_file_extensions = *.pem, *.key, *.pfx, *.p12, *.tfstate, *.zip
max_file_size_mb = 5
DEFAULTS_END
}

usage() {
  cat <<USAGE_END
Usage: ${SCRIPT_NAME}.sh [options]

  -c, --config FILE      INI or JSON file that overrides the built-in defaults
  -o, --owner ORG        Organisation (overrides the config file)
  -r, --repo NAME        Repository (overrides the config file)
  -n, --dry-run          Report what would change, write nothing to GitHub
      --enforcement MODE Force every ruleset to: active | disabled | evaluate
      --log-dir DIR      Log directory (default: ./logs)
      --export-unmanaged DIR
                         Save rulesets the config does not manage as JSON files
      --export-config FILE
                         Write the repository's settings to a .json config file
                         and stop. Needs --owner and --repo. Changes nothing
      --accept-unverified
                         Without jq, apply ruleset files without prompting
      --print-defaults   Print the built-in defaults as INI and exit
      --version          Print the version and exit
  -h, --help             Show this help
USAGE_END
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

# Every entry has the form: <ISO 8601 UK time> [LEVEL] message
log() {
  local level="$1"
  shift
  local message
  local line
  message=$(printf '%s' "$*" | tr '\r\n\t' '   ')
  line="$(TZ=Europe/London date '+%Y-%m-%dT%H:%M:%S%z') [${level}] ${message}"

  if [ "$level" = "INFO" ]; then
    printf '%s\n' "$line"
  else
    printf '%s\n' "$line" >&2
  fi

  if [ -n "$LOG_FILE" ]; then
    printf '%s\n' "$line" >> "$LOG_FILE"
  fi
}

log_info() { log INFO "$@"; }
log_error() { log ERROR "$@"; }
log_warn() {
  COUNT_WARNINGS=$((COUNT_WARNINGS + 1))
  log WARN "$@"
}

die() {
  local code="$1"
  shift
  log_error "$@"
  exit "$code"
}

init_logging() {
  if ! mkdir -p "$LOG_DIR" 2>/dev/null; then
    die 3 "Cannot create log directory: $LOG_DIR"
  fi
  local stamp
  local candidate
  stamp=$(TZ=Europe/London date '+%Y%m%d-%H%M%S')
  candidate="${LOG_DIR}/${SCRIPT_NAME}_${stamp}_$$.log"
  if ! touch "$candidate" 2>/dev/null; then
    die 3 "Cannot write log file: $candidate"
  fi
  LOG_FILE="$candidate"
}

# Called by the EXIT trap.
# shellcheck disable=SC2317
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

trim() {
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  printf '%s' "$text"
}

# Print each item of a comma separated list on its own line.
split_list() {
  local remaining="$1"
  local item
  while [ -n "$remaining" ]; do
    case "$remaining" in
      *,*)
        item="${remaining%%,*}"
        remaining="${remaining#*,}"
        ;;
      *)
        item="$remaining"
        remaining=""
        ;;
    esac
    item=$(trim "$item")
    if [ -n "$item" ]; then
      printf '%s\n' "$item"
    fi
  done
}

# Never pipe into "grep -q" here. It exits at the first match, the writer can
# then die of SIGPIPE, and pipefail reports a match as a failure.
list_contains() {
  local items
  items=$(split_list "$1")
  grep -Fxq -- "$2" <<< "$items"
}

# True when the first argument equals one of the others.
is_one_of() {
  local wanted="$1"
  local candidate
  shift
  for candidate in "$@"; do
    [ "$candidate" = "$wanted" ] && return 0
  done
  return 1
}

json_string() {
  local text="$1"
  text=${text//\\/\\\\}
  text=${text//\"/\\\"}
  printf '"%s"' "$text"
}

json_string_array() {
  local item
  local result=""
  while IFS= read -r item; do
    [ -z "$item" ] && continue
    result="${result:+${result},}$(json_string "$item")"
  done <<LIST_END
$(split_list "$1")
LIST_END
  printf '[%s]' "$result"
}

is_name() {
  case "$1" in
    "" | *[!A-Za-z0-9_.-]*) return 1 ;;
  esac
  return 0
}

is_number() {
  case "$1" in
    "" | *[!0-9]*) return 1 ;;
  esac
  return 0
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

store_value() {
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$STORE"
}

# The last definition wins, so the user file overrides the defaults.
config_get() {
  local section="$1"
  local key="$2"
  local fallback="${3:-}"
  local value

  if value=$(S="$section" K="$key" awk -F '\t' \
    '$1 == ENVIRON["S"] && $2 == ENVIRON["K"] { v = $3; found = 1 }
     END { if (found) print v; else exit 1 }' "$STORE"); then
    printf '%s' "$value"
  else
    printf '%s' "$fallback"
  fi
}

# A blank value in a ruleset means "use the fallback".
ruleset_get() {
  local value
  value=$(config_get "ruleset:$1" "$2")
  printf '%s' "${value:-${3:-}}"
}

ruleset_names() {
  awk -F '\t' '$1 ~ /^ruleset:/ { name = substr($1, 9); if (!seen[name]++) print name }' "$STORE"
}

team_slugs() {
  awk -F '\t' '$1 == "teams" && $2 != "" { if (!seen[$2]++) print $2 }' "$STORE"
}

config_error() {
  VALIDATION_ERRORS=$((VALIDATION_ERRORS + 1))
  log_error "Config: $*"
}

# True when the section and key are ones the script understands. The defaults
# must be loaded first, because they list the valid keys.
known_setting() {
  local section="$1"
  local key="$2"

  case "$section" in
    teams) return 0 ;;
    ruleset:*)
      # shellcheck disable=SC2086 # splitting the key list is intended
      is_one_of "$key" $RULESET_KEYS
      ;;
    *)
      S="$section" K="$key" awk -F '\t' \
        '$1 == ENVIRON["S"] && $2 == ENVIRON["K"] { found = 1 } END { exit !found }' "$STORE"
      ;;
  esac
}

# load_ini FILE LABEL CHECK_KEYS
load_ini() {
  local file="$1"
  local label="$2"
  local check_keys="$3"
  local line
  local number=0
  local section=""
  local key
  local value
  local bom=$'\xef\xbb\xbf'
  local tab=$'\t'

  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    line="${line#"$bom"}"           # byte order mark from Windows editors
    line=$(trim "$line")            # also removes CR from CRLF files

    case "$line" in
      "" | \#* | \;*) continue ;;
      \[*\])
        section="${line#\[}"
        section=$(trim "${section%\]}")
        case "$section" in
          repository | security | actions | teams) ;;
          ruleset\ \"*\")
            section="${section#ruleset \"}"
            section="ruleset:${section%\"}"
            store_value "$section" "" "" # register the ruleset
            ;;
          *)
            config_error "${label} line ${number}: unknown section [${section}]"
            section="invalid"
            ;;
        esac
        continue
        ;;
      *=*) ;;
      *)
        config_error "${label} line ${number}: expected key = value"
        continue
        ;;
    esac

    key=$(trim "${line%%=*}")
    value=$(trim "${line#*=}")
    value="${value%%[[:space:]]#*}" # trailing comment
    value="${value%%[[:space:]];*}"
    case "$value" in
      \#* | \;*) value="" ;; # blank value followed by a comment
    esac
    value=$(trim "${value//$tab/ }")

    if [ -z "$section" ]; then
      config_error "${label} line ${number}: key '${key}' is outside any section"
      continue
    fi

    if [ "$check_keys" = true ] && [ "$section" != "invalid" ] && ! known_setting "$section" "$key"; then
      config_error "${label} line ${number}: unknown key '${key}'"
      continue
    fi

    store_value "$section" "$key" "$value"
  done < "$file"
}

# One line per setting: section, key, value. Lists become comma separated.
# shellcheck disable=SC2016 # $section is a jq variable
JSON_SETTINGS_FILTER='
def text:
  if . == null then "" elif type == "array" then map(tostring) | join(",") else tostring end;
to_entries[] | select(.key != "rulesets") | .key as $section | .value | to_entries[]
  | "\($section)\t\(.key)\t\(.value | text | gsub("[\t\r\n]"; " "))"
'

load_json() {
  local file="$1"
  local settings="${TMP_DIR}/json.settings"
  local rulesets="${TMP_DIR}/json.rulesets"
  local section key value line name ruleset_file
  local number=0

  command -v jq > /dev/null 2>&1 \
    || die 3 "A JSON config file needs jq, which was not found. Install jq, or use an INI file."

  if ! jq -r "$JSON_SETTINGS_FILTER" "$file" > "$settings" 2> "$ERR_FILE" \
    || ! jq -c '.rulesets // [] | .[]' "$file" > "$rulesets" 2> "$ERR_FILE"; then
    die 2 "${file} is not a valid JSON config: $(head -c 300 "$ERR_FILE")"
  fi

  while IFS=$'\t' read -r section key value; do
    case "$section" in
      repository | security | actions | teams) ;;
      *)
        config_error "${file}: unknown section \"${section}\""
        continue
        ;;
    esac
    if ! known_setting "$section" "$key"; then
      config_error "${file}: unknown key '${key}' in ${section}"
      continue
    fi
    store_value "$section" "$key" "$value"
  done < "$settings"

  # An empty list means "no rulesets". A missing key means "use the defaults".
  if jq -e 'has("rulesets")' "$file" > /dev/null; then
    RULESETS_EXPLICIT=true
  fi

  while IFS= read -r line; do
    number=$((number + 1))
    ruleset_file="${TMP_DIR}/json-ruleset-${number}.json"
    printf '%s\n' "$line" > "$ruleset_file"
    name=$(jq -r '.name // empty' "$ruleset_file" 2> /dev/null)
    if [ -z "$name" ]; then
      config_error "${file}: ruleset ${number} has no name"
    elif [ -n "$(config_get "ruleset:${name}" source)" ]; then
      config_error "${file}: ruleset \"${name}\" appears twice"
    else
      store_value "ruleset:${name}" "" ""
      store_value "ruleset:${name}" source "$ruleset_file"
    fi
  done < "$rulesets"
}

# Reads a top level string from format_json output, where top level keys are
# the only ones indented by exactly two spaces.
top_level_string() {
  sed -n "s/^  \"$2\": \"\(.*\)\",\{0,1\}\$/\1/p" "$1" | sed 's/\\"/"/g; s/\\\\/\\/g'
}

# Checks a ruleset source file and makes the copy that will be sent to GitHub.
prepare_source_ruleset() {
  local name="$1"
  local label="ruleset \"$1\""
  local bom=$'\xef\xbb\xbf'
  local source file prepared found target enforcement key

  # The file is the whole definition, so other keys would be silently ignored.
  for key in $RULESET_KEYS; do
    case "$key" in
      source | enabled) continue ;;
    esac
    [ -z "$(ruleset_get "$name" "$key")" ] \
      || config_error "${label}: '${key}' cannot be combined with source"
  done

  source=$(ruleset_get "$name" source)
  case "$source" in
    /*) file="$source" ;;
    *) file="${CONFIG_DIR}/${source}" ;;
  esac
  if [ ! -r "$file" ]; then
    config_error "${label}: source file not found: ${file}"
    return
  fi
  if command -v jq > /dev/null 2>&1 && ! jq -e 'type == "object"' "$file" > /dev/null 2>&1; then
    config_error "${label}: ${file} is not a valid JSON object"
    return
  fi

  SOURCE_COUNT=$((SOURCE_COUNT + 1))
  prepared="${TMP_DIR}/source-${SOURCE_COUNT}.json"
  sed "1s/^${bom}//" "$file" | format_json > "$prepared"

  found=$(top_level_string "$prepared" name)
  [ "$found" = "$name" ] \
    || config_error "${label}: the name in ${file} is '${found}'. The two must match"
  target=$(top_level_string "$prepared" target)
  require_one_of "${label} target in ${file}" "$target" "branch tag push"
  enforcement=$(top_level_string "$prepared" enforcement)
  require_one_of "${label} enforcement in ${file}" "$enforcement" "active disabled evaluate"

  if [ -n "$ENFORCEMENT_OVERRIDE" ]; then
    sed "s/^  \"enforcement\": \"[a-z]*\"/  \"enforcement\": \"${ENFORCEMENT_OVERRIDE}\"/" \
      "$prepared" > "${prepared}.override"
    mv "${prepared}.override" "$prepared"
  fi

  store_value "ruleset:${name}" target "$target"
  store_value "ruleset:${name}" prepared "$prepared"
}

require_one_of() {
  local label="$1"
  local value="$2"
  local allowed="$3"
  local option
  for option in $allowed; do
    [ "$value" = "$option" ] && return 0
  done
  config_error "${label}: '${value}' is not one of: ${allowed}"
}

require_boolean() {
  [ -z "$2" ] && return 0
  require_one_of "$1" "$2" "true false"
}

validate_repository() {
  local key
  local value

  is_name "$OWNER" || config_error "repository owner is missing or invalid (use --owner or [repository] owner)"
  is_name "$REPO" || config_error "repository name is missing or invalid (use --repo or [repository] name)"

  for key in create_if_missing change_visibility allow_forking has_issues has_wiki has_projects \
    has_discussions allow_squash_merge allow_merge_commit allow_rebase_merge allow_auto_merge \
    allow_update_branch delete_branch_on_merge; do
    require_boolean "[repository] ${key}" "$(config_get repository "$key")"
  done

  value=$(config_get repository visibility)
  [ -n "$value" ] && require_one_of "[repository] visibility" "$value" "private internal public"
  value=$(config_get repository squash_merge_commit_title)
  [ -n "$value" ] && require_one_of "squash_merge_commit_title" "$value" "PR_TITLE COMMIT_OR_PR_TITLE"
  value=$(config_get repository squash_merge_commit_message)
  if [ -n "$value" ]; then
    require_one_of "squash_merge_commit_message" "$value" "PR_BODY COMMIT_MESSAGES BLANK"
    [ -n "$(config_get repository squash_merge_commit_title)" ] \
      || config_error "squash_merge_commit_message also needs squash_merge_commit_title"
  fi

  if [ "$(config_get repository allow_squash_merge)" = false ] \
    && [ "$(config_get repository allow_merge_commit)" = false ] \
    && [ "$(config_get repository allow_rebase_merge)" = false ]; then
    config_error "at least one merge method must be enabled"
  fi

  require_boolean "[security] vulnerability_alerts" "$(config_get security vulnerability_alerts)"

  for key in manage sha_pinning_required github_owned_allowed verified_allowed can_approve_pull_request_reviews; do
    require_boolean "[actions] ${key}" "$(config_get actions "$key")"
  done
  if [ "$(config_get actions manage)" = true ]; then
    require_one_of "[actions] allowed_actions" "$(config_get actions allowed_actions)" "all local_only selected"
    require_one_of "[actions] default_workflow_permissions" \
      "$(config_get actions default_workflow_permissions)" "read write"
    for key in sha_pinning_required github_owned_allowed verified_allowed can_approve_pull_request_reviews; do
      [ -n "$(config_get actions "$key")" ] || config_error "[actions] ${key} cannot be blank"
    done
  fi

  local slug
  while IFS= read -r slug; do
    [ -z "$slug" ] && continue
    is_name "$slug" || config_error "[teams] invalid team slug '${slug}'"
    value=$(config_get teams "$slug")
    [ -n "$value" ] && require_one_of "[teams] ${slug}" "$value" "pull triage push maintain admin"
  done <<TEAMS_END
$(team_slugs)
TEAMS_END
}

validate_ruleset() {
  local name="$1"
  local label="ruleset \"$1\""
  local target
  local rules
  local rule
  local key
  local value
  local method
  local entry
  local mode

  [ "$(ruleset_get "$name" enabled true)" = false ] && return 0
  require_boolean "${label} enabled" "$(ruleset_get "$name" enabled true)"

  if [ -n "$(ruleset_get "$name" source)" ]; then
    prepare_source_ruleset "$name"
    return
  fi

  target=$(ruleset_get "$name" target branch)
  require_one_of "${label} target" "$target" "branch tag push"
  require_one_of "${label} enforcement" "$(ruleset_get "$name" enforcement active)" "active disabled evaluate"

  rules=$(ruleset_get "$name" rules)
  [ -n "$rules" ] || config_error "${label}: rules is empty"

  while IFS= read -r rule; do
    [ -z "$rule" ] && continue
    case "$rule" in
      deletion | non_fast_forward | required_linear_history | required_signatures | creation | update | \
        pull_request | required_status_checks)
        [ "$target" = push ] && config_error "${label}: rule '${rule}' is not valid for a push ruleset"
        ;;
      file_extension_restriction | max_file_size | file_path_restriction | max_file_path_length)
        [ "$target" != push ] && config_error "${label}: rule '${rule}' needs target = push"
        ;;
      *) config_error "${label}: unknown rule '${rule}'" ;;
    esac
    case "$rule" in
      file_extension_restriction) key=restricted_file_extensions ;;
      file_path_restriction) key=restricted_file_paths ;;
      max_file_size) key=max_file_size_mb ;;
      max_file_path_length) key=max_file_path_length ;;
      *) key="" ;;
    esac
    if [ -n "$key" ] && [ -z "$(ruleset_get "$name" "$key")" ]; then
      config_error "${label}: rule '${rule}' needs ${key}"
    fi
  done <<RULES_END
$(split_list "$rules")
RULES_END

  if [ "$target" != push ] && [ -z "$(ruleset_get "$name" include)" ]; then
    config_error "${label}: include is required for ${target} rulesets"
  fi

  for key in dismiss_stale_reviews_on_push require_code_owner_review require_last_push_approval \
    required_review_thread_resolution strict_required_status_checks; do
    require_boolean "${label} ${key}" "$(ruleset_get "$name" "$key")"
  done
  for key in required_approving_review_count status_check_integration_id max_file_size_mb max_file_path_length; do
    value=$(ruleset_get "$name" "$key")
    [ -z "$value" ] || is_number "$value" || config_error "${label}: ${key} must be a whole number"
  done

  if list_contains "$rules" pull_request; then
    while IFS= read -r method; do
      [ -z "$method" ] && continue
      require_one_of "${label} allowed_merge_methods" "$method" "merge squash rebase"
      key="allow_${method}_merge"
      [ "$method" = merge ] && key=allow_merge_commit
      [ "$(config_get repository "$key")" = false ] \
        && config_error "${label}: merge method '${method}' is disabled by [repository] ${key}"
    done <<METHODS_END
$(split_list "$(ruleset_get "$name" allowed_merge_methods squash)")
METHODS_END
  fi

  for key in bypass_teams bypass_users; do
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      is_name "${entry%%:*}" || config_error "${label} ${key}: invalid name '${entry%%:*}'"
      case "$entry" in
        *:*) mode="${entry#*:}" ;;
        *) mode=$(default_bypass_mode "$target") ;;
      esac
      require_one_of "${label} ${key} mode" "$mode" "pull_request always exempt"
      if [ "$mode" = pull_request ] && [ "$target" != branch ]; then
        config_error "${label} ${key}: mode pull_request is only valid for branch rulesets"
      fi
    done <<BYPASS_END
$(split_list "$(ruleset_get "$name" "$key")")
BYPASS_END
  done
}

default_bypass_mode() {
  if [ "$1" = branch ]; then
    printf 'pull_request'
  else
    printf 'always'
  fi
}

# Rulesets are all or nothing: if the user file (the store lines after
# DEFAULT_LINES) defines any, every built-in ruleset is removed.
select_rulesets() {
  local default_lines="$1"
  local filtered="${TMP_DIR}/config.filtered"
  local source="built-in defaults"
  local names

  if [ "$RULESETS_EXPLICIT" = true ] || awk -F '\t' -v last="$default_lines" \
    'NR > last && $1 ~ /^ruleset:/ { found = 1 } END { exit !found }' "$STORE"; then
    awk -F '\t' -v last="$default_lines" 'NR > last || $1 !~ /^ruleset:/' "$STORE" > "$filtered"
    mv "$filtered" "$STORE"
    source="config file"
  fi

  names=$(ruleset_names | paste -s -d, -)
  names="${names//,/, }"
  log_info "Rulesets from ${source}: ${names:-none}"
}

load_configuration() {
  local defaults="${TMP_DIR}/defaults.ini"
  local default_lines
  local name

  print_defaults > "$defaults"
  load_ini "$defaults" "defaults" false
  default_lines=$(wc -l < "$STORE")

  if [ -n "$CONFIG_PATH" ]; then
    [ -r "$CONFIG_PATH" ] || die 2 "Config file not found or unreadable: $CONFIG_PATH"
    log_info "Loading config file: $CONFIG_PATH"
    case "$CONFIG_PATH" in
      */*) CONFIG_DIR="${CONFIG_PATH%/*}" ;;
    esac
    case "$CONFIG_PATH" in
      *.json) load_json "$CONFIG_PATH" ;;
      *) load_ini "$CONFIG_PATH" "$CONFIG_PATH" true ;;
    esac
  else
    log_warn "No config file supplied, using built-in defaults"
  fi

  select_rulesets "$default_lines"

  OWNER="${CLI_OWNER:-$(config_get repository owner)}"
  REPO="${CLI_REPO:-$(config_get repository name)}"
  SLUG="${OWNER}/${REPO}"

  validate_repository
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    validate_ruleset "$name"
  done <<NAMES_END
$(ruleset_names)
NAMES_END

  if [ "$VALIDATION_ERRORS" -gt 0 ]; then
    die 2 "${VALIDATION_ERRORS} configuration error(s). Nothing was changed."
  fi
}

# ---------------------------------------------------------------------------
# GitHub CLI wrappers
# ---------------------------------------------------------------------------

# Run gh, capturing output. Retries gateway errors, except for POST.
gh_run() {
  local attempt=1
  local status
  local retryable=true

  case " $* " in
    *" POST "*) retryable=false ;;
  esac

  while true; do
    gh "$@" > "$OUT_FILE" 2> "$ERR_FILE" < /dev/null
    status=$?
    [ "$status" -eq 0 ] && return 0
    if [ "$retryable" = true ] && [ "$attempt" -lt 3 ] && grep -Eq 'HTTP 50[234]' "$ERR_FILE"; then
      log_warn "GitHub gateway error, retry ${attempt} of 2"
      sleep $((attempt * 2))
      attempt=$((attempt + 1))
      continue
    fi
    return "$status"
  done
}

gh_error() {
  printf '%s %s' "$(head -c 300 "$ERR_FILE")" "$(head -c 500 "$OUT_FILE")"
}

not_found() {
  grep -q 'HTTP 404' "$ERR_FILE"
}

read_failed() {
  COUNT_FAILED=$((COUNT_FAILED + 1))
  log_error "Failed to read $1: $(gh_error)"
}

unchanged() {
  COUNT_UNCHANGED=$((COUNT_UNCHANGED + 1))
  log_info "Unchanged: $*"
}

# apply_change DESCRIPTION gh-arguments...
# The only place that writes to GitHub.
apply_change() {
  local description="$1"
  shift

  if [ "$DRY_RUN" = true ]; then
    COUNT_CHANGED=$((COUNT_CHANGED + 1))
    log_info "Dry run, would apply: ${description}"
    return 0
  fi

  if gh_run "$@"; then
    COUNT_CHANGED=$((COUNT_CHANGED + 1))
    log_info "Changed: ${description}"
    return 0
  fi

  COUNT_FAILED=$((COUNT_FAILED + 1))
  log_error "Failed: ${description}: $(gh_error)"
  return 1
}

# True when two files hold the same set of lines.
same_lines() {
  [ "$(LC_ALL=C sort "$1")" = "$(LC_ALL=C sort "$2")" ]
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

check_prerequisites() {
  local host="${GH_HOST:-github.com}"

  if [ "${BASH_VERSINFO[0]}" -lt 3 ] \
    || { [ "${BASH_VERSINFO[0]}" -eq 3 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then
    die 3 "bash 3.2 or later is required, found ${BASH_VERSION}"
  fi

  if ! command -v gh > /dev/null 2>&1; then
    die 3 "GitHub CLI 'gh' was not found. Install it from https://cli.github.com and run 'gh auth login'."
  fi

  if ! gh_run auth status --hostname "$host"; then
    die 3 "gh is not authenticated for ${host}. Run 'gh auth login --hostname ${host}'. $(gh_error)"
  fi

  log_info "Prerequisites met: bash ${BASH_VERSION}, $(gh --version 2>/dev/null | head -n 1)"
}

# Creates the repository for an organisation, or for your own user account.
create_repository() {
  local visibility
  local endpoint="orgs/${OWNER}/repos"
  local body="${TMP_DIR}/create.json"

  visibility=$(config_get repository visibility)
  visibility="${visibility:-private}"

  gh_run api "users/${OWNER}" --jq '.type' || die 1 "Cannot find owner ${OWNER}: $(gh_error)"
  OWNER_TYPE=$(cat "$OUT_FILE")
  CURRENT_VISIBILITY="$visibility"

  if [ "$OWNER_TYPE" = User ]; then
    gh_run api user --jq '.login' || die 1 "Cannot read your GitHub login: $(gh_error)"
    [ "$(tr "[:upper:]" "[:lower:]" < "$OUT_FILE")" = "$(printf '%s' "$OWNER" | tr '[:upper:]' '[:lower:]')" ] \
      || die 3 "You can only create a personal repository under your own account"
    [ "$visibility" != internal ] || die 2 "Personal repositories cannot be internal"
    endpoint="user/repos"
    local private=true
    [ "$visibility" = public ] && private=false
    printf '{"name":%s,"private":%s,"auto_init":true}\n' "$(json_string "$REPO")" "$private" > "$body"
  else
    printf '{"name":%s,"visibility":%s,"auto_init":true}\n' \
      "$(json_string "$REPO")" "$(json_string "$visibility")" > "$body"
  fi

  apply_change "create ${visibility} repository ${SLUG}" api -X POST "$endpoint" --input "$body" \
    || die 1 "Cannot continue without the repository"
}

# Returns 1 when the repository does not exist yet and this is a dry run.
ensure_repository() {
  local admin archived

  if gh_run api "repos/${SLUG}" --jq '"\(.permissions.admin) \(.archived) \(.owner.type) \(.visibility)"'; then
    read -r admin archived OWNER_TYPE CURRENT_VISIBILITY < "$OUT_FILE"
    [ "$admin" = true ] || die 3 "Admin permission on ${SLUG} is required"
    [ "$archived" = false ] || die 3 "Repository ${SLUG} is archived"
    unchanged "repository ${SLUG} exists (owner type ${OWNER_TYPE}, ${CURRENT_VISIBILITY})"
    return 0
  fi

  not_found || die 1 "Failed to read repository ${SLUG}: $(gh_error)"

  if [ "$(config_get repository create_if_missing)" != true ]; then
    die 1 "Repository ${SLUG} was not found, or you cannot see it. Create it, or set create_if_missing = true."
  fi

  create_repository
  [ "$DRY_RUN" = true ] && return 1
  return 0
}

# Forking control and push rulesets exist only for organisation repositories
# that are private or internal, judged on the visibility the run will leave.
is_org_private() {
  local visibility="$CURRENT_VISIBILITY"
  if [ "$(config_get repository change_visibility)" = true ] && [ -n "$(config_get repository visibility)" ]; then
    visibility=$(config_get repository visibility)
  fi
  [ "$OWNER_TYPE" = Organization ] && [ "$visibility" != public ]
}

# One rejected setting fails the whole request, so fall back to one at a time.
update_repository() {
  local fields="$1"
  local changes="$2"
  local body="${TMP_DIR}/repository.json"
  local line key payload

  printf '{%s}\n' "$(paste -s -d, "$fields")" > "$body"

  if [ "$DRY_RUN" = true ]; then
    apply_change "repository settings (${changes})"
    return 0
  fi

  if gh_run api -X PATCH "repos/${SLUG}" --input "$body"; then
    COUNT_CHANGED=$((COUNT_CHANGED + 1))
    log_info "Changed: repository settings (${changes})"
    return 0
  fi

  log_warn "Combined settings update rejected, applying one at a time: $(gh_error)"
  while IFS= read -r line; do
    key="${line#\"}"
    key="${key%%\"*}"
    payload="$line"
    if [ "$key" = squash_merge_commit_message ]; then
      payload="${line},\"squash_merge_commit_title\":$(json_string "$(config_get repository squash_merge_commit_title)")"
    fi
    printf '{%s}\n' "$payload" > "$body"
    apply_change "repository setting ${key}" api -X PATCH "repos/${SLUG}" --input "$body"
  done < "$fields"
}

apply_repository_settings() {
  local current="${TMP_DIR}/repository.current"
  local fields="${TMP_DIR}/repository.fields"
  local changes=""
  local key
  local value

  # shellcheck disable=SC2016 # $r is a jq variable
  if ! gh_run api "repos/${SLUG}" --jq \
    '. as $r | ["visibility","description","default_branch","allow_forking","has_issues","has_wiki",
      "has_projects","has_discussions","allow_squash_merge","allow_merge_commit","allow_rebase_merge",
      "allow_auto_merge","allow_update_branch","delete_branch_on_merge","squash_merge_commit_title",
      "squash_merge_commit_message"][] | "\(.)=\($r[.])"'; then
    read_failed "repository settings"
    return 1
  fi
  cp "$OUT_FILE" "$current"
  : > "$fields"

  for key in visibility description default_branch allow_forking has_issues has_wiki has_projects \
    allow_squash_merge allow_merge_commit allow_rebase_merge allow_auto_merge allow_update_branch \
    delete_branch_on_merge squash_merge_commit_title squash_merge_commit_message; do

    value=$(config_get repository "$key")
    [ -z "$value" ] && continue
    grep -Fxq -- "${key}=${value}" "$current" && continue

    if [ "$key" = visibility ] && [ "$(config_get repository change_visibility)" != true ]; then
      log_warn "Repository is ${CURRENT_VISIBILITY} but the config says ${value}. Not changed: change_visibility is false"
      continue
    fi

    if [ "$key" = allow_forking ] && ! is_org_private; then
      log_warn "Skipped: allow_forking applies only to private or internal organisation repositories"
      continue
    fi

    case "$value" in
      true | false)
        if [ "$key" = description ]; then
          value=$(json_string "$value")
        fi
        ;;
      *) value=$(json_string "$value") ;;
    esac
    printf '"%s":%s\n' "$key" "$value" >> "$fields"
    changes="${changes:+${changes}, }${key}"
  done

  # GitHub requires the squash title whenever the squash message is sent.
  if grep -q '^"squash_merge_commit_message"' "$fields" \
    && ! grep -q '^"squash_merge_commit_title"' "$fields"; then
    printf '"squash_merge_commit_title":%s\n' \
      "$(json_string "$(config_get repository squash_merge_commit_title)")" >> "$fields"
  fi

  if [ -s "$fields" ]; then
    update_repository "$fields" "$changes"
  else
    unchanged "repository settings"
  fi

  # The REST update call does not document has_discussions, so use gh repo edit.
  value=$(config_get repository has_discussions)
  if [ -n "$value" ]; then
    if grep -Fxq -- "has_discussions=${value}" "$current"; then
      unchanged "discussions"
    else
      apply_change "set discussions to ${value}" repo edit "$SLUG" "--enable-discussions=${value}"
    fi
  fi
}

apply_security_settings() {
  local wanted
  local current

  wanted=$(config_get security vulnerability_alerts)
  [ -z "$wanted" ] && return 0

  if gh_run api "repos/${SLUG}/vulnerability-alerts"; then
    current=true
  elif not_found; then
    current=false
  else
    read_failed "vulnerability alert status"
    return 1
  fi

  if [ "$current" = "$wanted" ]; then
    unchanged "vulnerability alerts (${wanted})"
  elif [ "$wanted" = true ]; then
    apply_change "enable vulnerability alerts" api -X PUT "repos/${SLUG}/vulnerability-alerts"
  else
    apply_change "disable vulnerability alerts" api -X DELETE "repos/${SLUG}/vulnerability-alerts"
  fi
}

# sync_json LABEL ENDPOINT JQ_FILTER DESIRED_LINES_FILE BODY_FILE
sync_json() {
  local label="$1"
  local endpoint="$2"
  local filter="$3"
  local desired="$4"
  local body="$5"

  if gh_run api "$endpoint" --jq "$filter"; then
    if same_lines "$OUT_FILE" "$desired"; then
      unchanged "$label"
      return 0
    fi
  elif [ "$DRY_RUN" != true ]; then
    read_failed "$label"
    return 1
  fi

  apply_change "$label" api -X PUT "$endpoint" --input "$body"
}

apply_actions_settings() {
  [ "$(config_get actions manage)" = true ] || return 0

  local desired="${TMP_DIR}/actions.desired"
  local body="${TMP_DIR}/actions.json"
  local allowed
  local pinned
  local owned
  local verified
  local patterns
  local permissions
  local approve
  local item

  allowed=$(config_get actions allowed_actions)
  pinned=$(config_get actions sha_pinning_required)

  printf 'enabled=true\nallowed_actions=%s\nsha_pinning_required=%s\n' "$allowed" "$pinned" > "$desired"
  printf '{"enabled":true,"allowed_actions":"%s","sha_pinning_required":%s}\n' "$allowed" "$pinned" > "$body"
  sync_json "Actions permissions" "repos/${SLUG}/actions/permissions" \
    '"enabled=\(.enabled)", "allowed_actions=\(.allowed_actions)", "sha_pinning_required=\(.sha_pinning_required)"' \
    "$desired" "$body" || return 1

  if [ "$allowed" = selected ]; then
    owned=$(config_get actions github_owned_allowed)
    verified=$(config_get actions verified_allowed)
    patterns=$(config_get actions patterns_allowed)

    printf 'github_owned_allowed=%s\nverified_allowed=%s\n' "$owned" "$verified" > "$desired"
    while IFS= read -r item; do
      [ -z "$item" ] && continue
      printf 'pattern=%s\n' "$item" >> "$desired"
    done <<PATTERNS_END
$(split_list "$patterns")
PATTERNS_END
    printf '{"github_owned_allowed":%s,"verified_allowed":%s,"patterns_allowed":%s}\n' \
      "$owned" "$verified" "$(json_string_array "$patterns")" > "$body"

    sync_json "allowed Actions list" "repos/${SLUG}/actions/permissions/selected-actions" \
      '"github_owned_allowed=\(.github_owned_allowed)", "verified_allowed=\(.verified_allowed)", (.patterns_allowed[]? | "pattern=\(.)")' \
      "$desired" "$body"
  fi

  permissions=$(config_get actions default_workflow_permissions)
  approve=$(config_get actions can_approve_pull_request_reviews)
  printf 'default_workflow_permissions=%s\ncan_approve_pull_request_reviews=%s\n' "$permissions" "$approve" > "$desired"
  printf '{"default_workflow_permissions":"%s","can_approve_pull_request_reviews":%s}\n' "$permissions" "$approve" > "$body"
  sync_json "workflow token permissions" "repos/${SLUG}/actions/permissions/workflow" \
    '"default_workflow_permissions=\(.default_workflow_permissions)", "can_approve_pull_request_reviews=\(.can_approve_pull_request_reviews)"' \
    "$desired" "$body"
}

apply_team_access() {
  local slug
  local permission
  local role
  local current
  local body="${TMP_DIR}/team.json"

  if [ "$OWNER_TYPE" = User ]; then
    [ -z "$(team_slugs)" ] || log_warn "Skipped: [teams] needs an organisation, and ${OWNER} is a user account"
    return 0
  fi

  while IFS= read -r slug; do
    [ -z "$slug" ] && continue
    permission=$(config_get teams "$slug")
    [ -z "$permission" ] && continue

    case "$permission" in
      pull) role="read" ;;
      push) role="write" ;;
      *) role="$permission" ;;
    esac

    if gh_run api -H "Accept: application/vnd.github.v3.repository+json" \
      "orgs/${OWNER}/teams/${slug}/repos/${SLUG}" --jq '.role_name'; then
      current=$(cat "$OUT_FILE")
    elif not_found; then
      current=none
    else
      read_failed "access for team ${slug}"
      continue
    fi

    if [ "$current" = "$role" ]; then
      unchanged "team ${slug} (${permission})"
    else
      printf '{"permission":"%s"}\n' "$permission" > "$body"
      apply_change "team ${slug} access from ${current} to ${permission}" \
        api -X PUT "orgs/${OWNER}/teams/${slug}/repos/${SLUG}" --input "$body"
    fi
  done <<TEAMS_END
$(team_slugs)
TEAMS_END
}

# Reads a ruleset into the same line format that build_ruleset writes.
RULESET_FILTER='
"target=\(.target)",
"enforcement=\(.enforcement)",
(.conditions.ref_name.include[]? | "include=\(.)"),
(.conditions.ref_name.exclude[]? | "exclude=\(.)"),
(.bypass_actors[]? | "bypass=\(.actor_type):\(.actor_id):\(.bypass_mode)"),
(.rules[]? | "rule=\(.type)"),
(.rules[]? | select(.type == "pull_request") | .parameters |
  "required_approving_review_count=\(.required_approving_review_count)",
  "dismiss_stale_reviews_on_push=\(.dismiss_stale_reviews_on_push)",
  "require_code_owner_review=\(.require_code_owner_review)",
  "require_last_push_approval=\(.require_last_push_approval)",
  "required_review_thread_resolution=\(.required_review_thread_resolution)",
  (.allowed_merge_methods[]? | "allowed_merge_method=\(.)")),
(.rules[]? | select(.type == "required_status_checks") | .parameters |
  "strict=\(.strict_required_status_checks_policy)",
  (.required_status_checks[]? | "check=\(.context):\(.integration_id // "any")")),
(.rules[]? | select(.type == "file_extension_restriction") |
  .parameters.restricted_file_extensions[]? | "extension=\(.)"),
(.rules[]? | select(.type == "file_path_restriction") |
  .parameters.restricted_file_paths[]? | "path=\(.)"),
(.rules[]? | select(.type == "max_file_size") | "max_file_size=\(.parameters.max_file_size)"),
(.rules[]? | select(.type == "max_file_path_length") | "max_file_path_length=\(.parameters.max_file_path_length)")
'

# fingerprint_list PREFIX COMMA_LIST
fingerprint_list() {
  local item
  while IFS= read -r item; do
    [ -z "$item" ] && continue
    printf '%s=%s\n' "$1" "$item"
  done <<ITEMS_END
$(split_list "$2")
ITEMS_END
}

# add_bypass_actors RULESET TARGET Team|User DESIRED_LINES_FILE
# Looks up each numeric ID and appends to BYPASS_JSON.
add_bypass_actors() {
  local name="$1"
  local target="$2"
  local kind="$3"
  local desired="$4"
  local key endpoint entry actor mode id

  if [ "$kind" = Team ]; then
    key=bypass_teams
  else
    key=bypass_users
  fi

  if [ "$kind" = Team ] && [ "$OWNER_TYPE" = User ]; then
    [ -z "$(ruleset_get "$name" "$key")" ] \
      || log_warn "Ruleset \"${name}\": bypass_teams skipped, personal repositories have no teams"
    return 0
  fi

  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    actor="${entry%%:*}"
    case "$entry" in
      *:*) mode="${entry#*:}" ;;
      *) mode=$(default_bypass_mode "$target") ;;
    esac
    if [ "$kind" = Team ]; then
      endpoint="orgs/${OWNER}/teams/${actor}"
    else
      endpoint="users/${actor}"
    fi
    if ! gh_run api "$endpoint" --jq '.id'; then
      log_error "Ruleset \"${name}\": cannot find ${key} entry '${actor}': $(gh_error)"
      return 1
    fi
    id=$(cat "$OUT_FILE")
    if [ "$kind" = User ]; then
      log_warn "Ruleset \"${name}\": user '${actor}' is configured to bypass it (mode ${mode})"
    fi
    printf 'bypass=%s:%s:%s\n' "$kind" "$id" "$mode" >> "$desired"
    BYPASS_JSON="${BYPASS_JSON:+${BYPASS_JSON},}{\"actor_id\":${id},\"actor_type\":\"${kind}\",\"bypass_mode\":\"${mode}\"}"
  done <<ACTORS_END
$(split_list "$(ruleset_get "$name" "$key")")
ACTORS_END
}

# Writes the API request body and the matching comparison lines for one ruleset.
build_ruleset() {
  local name="$1"
  local body="$2"
  local desired="$3"
  local target
  local enforcement
  local include
  local exclude
  local conditions=""
  local actors=""
  local rules=""
  local rule
  local parameters
  local entry
  local rule_json

  target=$(ruleset_get "$name" target branch)
  enforcement="${ENFORCEMENT_OVERRIDE:-$(ruleset_get "$name" enforcement active)}"
  printf 'target=%s\nenforcement=%s\n' "$target" "$enforcement" > "$desired"

  if [ "$target" != push ]; then
    include=$(ruleset_get "$name" include)
    exclude=$(ruleset_get "$name" exclude)
    fingerprint_list include "$include" >> "$desired"
    fingerprint_list exclude "$exclude" >> "$desired"
    conditions="\"conditions\":{\"ref_name\":{\"include\":$(json_string_array "$include"),\"exclude\":$(json_string_array "$exclude")}},"
  fi

  BYPASS_JSON=""
  add_bypass_actors "$name" "$target" Team "$desired" || return 1
  add_bypass_actors "$name" "$target" User "$desired" || return 1
  actors="$BYPASS_JSON"

  while IFS= read -r rule; do
    [ -z "$rule" ] && continue
    parameters=""
    case "$rule" in
      pull_request)
        local count stale owner_review last_push threads methods
        count=$(ruleset_get "$name" required_approving_review_count 1)
        stale=$(ruleset_get "$name" dismiss_stale_reviews_on_push true)
        owner_review=$(ruleset_get "$name" require_code_owner_review false)
        last_push=$(ruleset_get "$name" require_last_push_approval true)
        threads=$(ruleset_get "$name" required_review_thread_resolution true)
        methods=$(ruleset_get "$name" allowed_merge_methods squash)
        {
          printf 'required_approving_review_count=%s\n' "$count"
          printf 'dismiss_stale_reviews_on_push=%s\n' "$stale"
          printf 'require_code_owner_review=%s\n' "$owner_review"
          printf 'require_last_push_approval=%s\n' "$last_push"
          printf 'required_review_thread_resolution=%s\n' "$threads"
          fingerprint_list allowed_merge_method "$methods"
        } >> "$desired"
        parameters="{\"required_approving_review_count\":${count},\"dismiss_stale_reviews_on_push\":${stale},\"require_code_owner_review\":${owner_review},\"require_last_push_approval\":${last_push},\"required_review_thread_resolution\":${threads},\"allowed_merge_methods\":$(json_string_array "$methods")}"
        ;;
      required_status_checks)
        local checks integration strict check list
        checks=$(ruleset_get "$name" status_checks)
        if [ -z "$checks" ]; then
          log_warn "Ruleset \"${name}\": status_checks is blank, so required_status_checks is left out"
          continue
        fi
        integration=$(ruleset_get "$name" status_check_integration_id)
        strict=$(ruleset_get "$name" strict_required_status_checks true)
        list=""
        printf 'strict=%s\n' "$strict" >> "$desired"
        while IFS= read -r check; do
          [ -z "$check" ] && continue
          printf 'check=%s:%s\n' "$check" "${integration:-any}" >> "$desired"
          rule_json="\"context\":$(json_string "$check")"
          if [ -n "$integration" ]; then
            rule_json="${rule_json},\"integration_id\":${integration}"
          fi
          list="${list:+${list},}{${rule_json}}"
        done <<CHECKS_END
$(split_list "$checks")
CHECKS_END
        parameters="{\"strict_required_status_checks_policy\":${strict},\"required_status_checks\":[${list}]}"
        ;;
      update)
        parameters='{"update_allows_fetch_and_merge":false}'
        ;;
      file_extension_restriction)
        fingerprint_list extension "$(ruleset_get "$name" restricted_file_extensions)" >> "$desired"
        parameters="{\"restricted_file_extensions\":$(json_string_array "$(ruleset_get "$name" restricted_file_extensions)")}"
        ;;
      file_path_restriction)
        fingerprint_list path "$(ruleset_get "$name" restricted_file_paths)" >> "$desired"
        parameters="{\"restricted_file_paths\":$(json_string_array "$(ruleset_get "$name" restricted_file_paths)")}"
        ;;
      max_file_size)
        printf 'max_file_size=%s\n' "$(ruleset_get "$name" max_file_size_mb)" >> "$desired"
        parameters="{\"max_file_size\":$(ruleset_get "$name" max_file_size_mb)}"
        ;;
      max_file_path_length)
        printf 'max_file_path_length=%s\n' "$(ruleset_get "$name" max_file_path_length)" >> "$desired"
        parameters="{\"max_file_path_length\":$(ruleset_get "$name" max_file_path_length)}"
        ;;
    esac
    printf 'rule=%s\n' "$rule" >> "$desired"
    rule_json="\"type\":\"${rule}\""
    if [ -n "$parameters" ]; then
      rule_json="${rule_json},\"parameters\":${parameters}"
    fi
    rules="${rules:+${rules},}{${rule_json}}"
  done <<RULES_END
$(split_list "$(ruleset_get "$name" rules)")
RULES_END

  printf '{"name":%s,"target":"%s","enforcement":"%s",%s"bypass_actors":[%s],"rules":[%s]}\n' \
    "$(json_string "$name")" "$target" "$enforcement" "$conditions" "$actors" "$rules" > "$body"
}

# The fields the ruleset API accepts when creating a ruleset.
EXPORT_FILTER='{name, target, enforcement, bypass_actors, conditions, rules}
  | with_entries(select(.value != null))'

# Indent JSON so that it can be reviewed and compared. Reads standard input.
format_json() {
  awk '
    function newline(   i) {
      printf "\n"
      for (i = 0; i < depth; i++) printf "  "
    }
    {
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (in_string) {
          printf "%s", c
          if (escaped) escaped = 0
          else if (c == "\\") escaped = 1
          else if (c == "\"") in_string = 0
          continue
        }
        if (c == " " || c == "\t" || c == "\r") continue
        if (opened) {
          opened = 0
          if (c == "}" || c == "]") { depth--; printf "%s", c; continue }
          newline()
        }
        if (c == "\"") { in_string = 1; printf "%s", c }
        else if (c == "{" || c == "[") { printf "%s", c; depth++; opened = 1 }
        else if (c == "}" || c == "]") { depth--; newline(); printf "%s", c }
        else if (c == ",") { printf "%s", c; newline() }
        else if (c == ":") printf ": "
        else printf "%s", c
      }
    }
    END { printf "\n" }'
}

# export_ruleset ID NAME
# Writes a local file only, so it also runs during a dry run.
export_ruleset() {
  local id="$1"
  local name="$2"
  local formatted="${TMP_DIR}/export.json"
  local file_name
  local target

  file_name=$(printf '%s' "$name" | LC_ALL=C tr -c 'A-Za-z0-9_.-' '-')
  case "$file_name" in
    "" | .*) file_name="ruleset-${id}" ;;
  esac
  # Two names can reduce to one file name, especially on macOS which ignores case.
  if grep -Fixq -- "$file_name" "$EXPORTED_NAMES"; then
    file_name="${file_name}-${id}"
  fi
  printf '%s\n' "$file_name" >> "$EXPORTED_NAMES"
  target="${EXPORT_DIR}/${file_name}.json"

  if ! gh_run api "repos/${SLUG}/rulesets/${id}" --jq "$EXPORT_FILTER"; then
    read_failed "ruleset \"${name}\""
    return 1
  fi
  format_json < "$OUT_FILE" > "$formatted"

  if cmp -s "$formatted" "$target"; then
    log_info "Export already current: ${target}"
  elif cp "$formatted" "$target" 2>/dev/null; then
    log_info "Exported ruleset \"${name}\" to ${target}"
  else
    COUNT_FAILED=$((COUNT_FAILED + 1))
    log_error "Cannot write export file: ${target}"
    return 1
  fi
}

# Reads a live ruleset in the same shape and layout as an export.
read_live_ruleset() {
  local id="$1"
  local out="$2"
  gh_run api "repos/${SLUG}/rulesets/${id}" --jq "$EXPORT_FILTER" || return 1
  format_json < "$OUT_FILE" > "$out"
}

# apply_source_ruleset NAME ID    ID is blank when the ruleset does not exist.
apply_source_ruleset() {
  local name="$1"
  local id="$2"
  local before="${TMP_DIR}/ruleset.before"
  local after="${TMP_DIR}/ruleset.after"
  local prepared users

  prepared=$(ruleset_get "$name" prepared)
  users=$(grep -c '"actor_type": "User"' "$prepared")
  [ "$users" -eq 0 ] \
    || log_warn "Ruleset \"${name}\": its source file lets ${users} named user(s) bypass it"

  if [ -z "$id" ]; then
    apply_change "create ruleset \"${name}\" from file" \
      api -X POST "repos/${SLUG}/rulesets" --input "$prepared"
    return
  fi

  if ! read_live_ruleset "$id" "$before"; then
    read_failed "ruleset \"${name}\""
    return 1
  fi
  if cmp -s "$prepared" "$before"; then
    unchanged "ruleset \"${name}\""
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    apply_change "update ruleset \"${name}\" (file differs from GitHub)"
    return 0
  fi

  if ! gh_run api -X PUT "repos/${SLUG}/rulesets/${id}" --input "$prepared"; then
    COUNT_FAILED=$((COUNT_FAILED + 1))
    log_error "Failed: update ruleset \"${name}\": $(gh_error)"
    return 1
  fi

  # A hand edited file can differ in layout only, or omit values GitHub fills in.
  if read_live_ruleset "$id" "$after" && cmp -s "$before" "$after"; then
    COUNT_UNCHANGED=$((COUNT_UNCHANGED + 1))
    log_warn "Ruleset \"${name}\": GitHub stored no change, but the file differs from its copy and will be sent on every run. Export it again to stop that."
  else
    COUNT_CHANGED=$((COUNT_CHANGED + 1))
    log_info "Changed: update ruleset \"${name}\""
  fi
}

# Without jq, source files cannot be checked before GitHub receives them.
confirm_unverified() {
  local answer=""

  [ "$SOURCE_COUNT" -gt 0 ] || return 0
  command -v jq > /dev/null 2>&1 && return 0

  log_warn "jq was not found, so ${SOURCE_COUNT} ruleset file(s) cannot be checked here. GitHub validates them on upload."
  [ "$DRY_RUN" = true ] && return 0
  if [ "$ACCEPT_UNVERIFIED" = true ]; then
    log_info "Proceeding: --accept-unverified was given"
    return 0
  fi

  [ -t 0 ] || die 3 "No terminal to confirm at. Install jq or use --accept-unverified. Nothing was changed."
  printf 'Apply the unverified ruleset file(s)? [y/N] ' >&2
  read -r answer
  case "$answer" in
    [yY] | [yY][eE][sS]) log_info "Proceeding: confirmed at the prompt" ;;
    *) die 3 "Not confirmed. Nothing was changed." ;;
  esac
}

# ---------------------------------------------------------------------------
# Export a whole repository
# ---------------------------------------------------------------------------

# These filters print one "key":value line per setting.
PAIRS_FILTER='to_entries[] | "\(.key | tojson):\(.value | tojson)"'
REPOSITORY_EXPORT_FILTER='{owner: .owner.login, name, visibility, description: (.description // ""),
  default_branch, allow_forking, has_issues, has_wiki, has_projects, has_discussions,
  allow_squash_merge, allow_merge_commit, allow_rebase_merge, allow_auto_merge,
  allow_update_branch, delete_branch_on_merge, squash_merge_commit_title,
  squash_merge_commit_message}'
TEAMS_EXPORT_FILTER='.[] | "\(.slug | tojson):\(
  if .permissions.admin then "admin" elif .permissions.maintain then "maintain"
  elif .permissions.push then "push" elif .permissions.triage then "triage"
  else "pull" end | tojson)"'

export_failed() {
  die 1 "Export failed reading $1, no file written: $(gh_error)"
}

# append_pairs DRAFT ENDPOINT JQ_FILTER
append_pairs() {
  gh_run api --paginate "$2" --jq "$3" || export_failed "$2"
  paste -s -d, "$OUT_FILE" >> "$1"
}

export_config() {
  local draft="${TMP_DIR}/export.draft"
  local formatted="${TMP_DIR}/export.formatted"
  local ids="${TMP_DIR}/export.ids"
  local admin owner_type enabled allowed pinned alerts id
  local separator=""
  local count=0

  OWNER="$CLI_OWNER"
  REPO="$CLI_REPO"
  SLUG="${OWNER}/${REPO}"
  if ! is_name "$OWNER" || ! is_name "$REPO"; then
    die 2 "--export-config needs a valid --owner and --repo"
  fi

  gh_run api "repos/${SLUG}" --jq '"\(.permissions.admin) \(.owner.type)"' \
    || export_failed "repos/${SLUG}"
  read -r admin owner_type < "$OUT_FILE"
  [ "$admin" = true ] || die 3 "Admin permission on ${SLUG} is required"

  printf '{"repository":{' > "$draft"
  append_pairs "$draft" "repos/${SLUG}" "${REPOSITORY_EXPORT_FILTER} | ${PAIRS_FILTER}"

  if gh_run api "repos/${SLUG}/vulnerability-alerts"; then
    alerts=true
  elif not_found; then
    alerts=false
  else
    export_failed "vulnerability alert status"
  fi
  printf '},"security":{"vulnerability_alerts":%s},"actions":{' "$alerts" >> "$draft"

  gh_run api "repos/${SLUG}/actions/permissions" \
    --jq '"\(.enabled) \(.allowed_actions) \(.sha_pinning_required // false)"' \
    || export_failed "Actions permissions"
  read -r enabled allowed pinned < "$OUT_FILE"
  if [ "$enabled" = true ]; then
    printf '"manage":true,"allowed_actions":"%s","sha_pinning_required":%s,' "$allowed" "$pinned" >> "$draft"
    if [ "$allowed" = selected ]; then
      append_pairs "$draft" "repos/${SLUG}/actions/permissions/selected-actions" \
        "{github_owned_allowed, verified_allowed, patterns_allowed} | ${PAIRS_FILTER}"
      printf ',' >> "$draft"
    fi
    append_pairs "$draft" "repos/${SLUG}/actions/permissions/workflow" \
      "{default_workflow_permissions, can_approve_pull_request_reviews} | ${PAIRS_FILTER}"
  else
    log_warn "Actions are disabled on ${SLUG}. Exported with manage = false"
    printf '"manage":false' >> "$draft"
  fi

  printf '},"teams":{' >> "$draft"
  if [ "$owner_type" = Organization ]; then
    append_pairs "$draft" "repos/${SLUG}/teams?per_page=100" "$TEAMS_EXPORT_FILTER"
  fi

  printf '},"rulesets":[' >> "$draft"
  gh_run api --paginate "repos/${SLUG}/rulesets?includes_parents=false&per_page=100" --jq '.[].id' \
    || export_failed "rulesets"
  cp "$OUT_FILE" "$ids"
  while IFS= read -r id; do
    [ -z "$id" ] && continue
    gh_run api "repos/${SLUG}/rulesets/${id}" --jq "$EXPORT_FILTER" || export_failed "ruleset ${id}"
    printf '%s' "$separator" >> "$draft"
    cat "$OUT_FILE" >> "$draft"
    separator=","
    count=$((count + 1))
  done < "$ids"
  printf ']}\n' >> "$draft"

  format_json < "$draft" > "$formatted"
  cp "$formatted" "$EXPORT_CONFIG" 2> /dev/null || die 3 "Cannot write ${EXPORT_CONFIG}"
  log_info "Exported ${SLUG} to ${EXPORT_CONFIG} with ${count} ruleset(s). Nothing on GitHub was changed."
}

# Prints why a ruleset on the repository is not managed, or nothing if it is.
unmanaged_reason() {
  local name="$1"
  local names
  names=$(ruleset_names)
  if ! grep -Fxq -- "$name" <<< "$names"; then
    printf 'is not in the config'
  elif [ "$(ruleset_get "$name" enabled true)" = false ]; then
    printf 'has enabled = false in the config'
  elif [ "$(ruleset_get "$name" target branch)" = push ] && ! is_org_private; then
    printf 'is a push ruleset in the config, which this repository cannot use'
  fi
}

apply_rulesets() {
  local existing="${TMP_DIR}/rulesets.list"
  local body="${TMP_DIR}/ruleset.json"
  local desired="${TMP_DIR}/ruleset.desired"
  local name
  local id
  local ids
  local matches
  local listed_name
  local reason

  if ! gh_run api --paginate "repos/${SLUG}/rulesets?includes_parents=false&per_page=100" \
    --jq '.[] | "\(.id)\t\(.name)"'; then
    read_failed "rulesets (private repositories need a paid GitHub plan)"
    return 1
  fi
  cp "$OUT_FILE" "$existing"

  while IFS= read -r name; do
    [ -z "$name" ] && continue
    if [ "$(ruleset_get "$name" enabled true)" = false ]; then
      log_info "Skipped: ruleset \"${name}\" has enabled = false"
      continue
    fi

    if [ "$(ruleset_get "$name" target branch)" = push ] && ! is_org_private; then
      log_warn "Skipped: ruleset \"${name}\", push rulesets need a private or internal organisation repository"
      continue
    fi

    ids=""
    matches=0
    while IFS=$'\t' read -r id listed_name; do
      if [ "$listed_name" = "$name" ]; then
        ids="$id"
        matches=$((matches + 1))
      fi
    done < "$existing"

    if [ "$matches" -gt 1 ]; then
      COUNT_FAILED=$((COUNT_FAILED + 1))
      log_error "Ruleset \"${name}\" exists ${matches} times. Remove the duplicates, then run again."
      continue
    fi

    if [ -n "$(ruleset_get "$name" source)" ]; then
      apply_source_ruleset "$name" "$ids"
      continue
    fi

    if ! build_ruleset "$name" "$body" "$desired"; then
      COUNT_FAILED=$((COUNT_FAILED + 1))
      continue
    fi

    if [ "$matches" -eq 0 ]; then
      apply_change "create ruleset \"${name}\"" api -X POST "repos/${SLUG}/rulesets" --input "$body"
      continue
    fi

    if ! gh_run api "repos/${SLUG}/rulesets/${ids}" --jq "$RULESET_FILTER"; then
      read_failed "ruleset \"${name}\""
    elif same_lines "$OUT_FILE" "$desired"; then
      unchanged "ruleset \"${name}\""
    else
      apply_change "update ruleset \"${name}\"" api -X PUT "repos/${SLUG}/rulesets/${ids}" --input "$body"
    fi
  done <<NAMES_END
$(ruleset_names)
NAMES_END

  while IFS=$'\t' read -r id listed_name; do
    [ -z "$id" ] && continue
    reason=$(unmanaged_reason "$listed_name")
    [ -z "$reason" ] && continue
    log_warn "Ruleset \"${listed_name}\" exists on the repository but ${reason}. Left unchanged."
    if [ -n "$EXPORT_DIR" ]; then
      export_ruleset "$id" "$listed_name"
    fi
  done < "$existing"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

parse_arguments() {
  while [ $# -gt 0 ]; do
    case "$1" in
      -c | --config | -o | --owner | -r | --repo | --enforcement | --log-dir | --export-unmanaged | --export-config)
        if [ $# -lt 2 ]; then
          ARGUMENT_ERROR="Option $1 needs a value"
          return
        fi
        case "$1" in
          -c | --config) CONFIG_PATH="$2" ;;
          -o | --owner) CLI_OWNER="$2" ;;
          -r | --repo) CLI_REPO="$2" ;;
          --enforcement) ENFORCEMENT_OVERRIDE="$2" ;;
          --log-dir) LOG_DIR="$2" ;;
          --export-unmanaged) EXPORT_DIR="$2" ;;
          --export-config) EXPORT_CONFIG="$2" ;;
        esac
        shift 2
        ;;
      --accept-unverified)
        ACCEPT_UNVERIFIED=true
        shift
        ;;
      -n | --dry-run)
        DRY_RUN=true
        shift
        ;;
      --print-defaults)
        print_defaults
        exit 0
        ;;
      --version)
        echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
        exit 0
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        ARGUMENT_ERROR="Unknown option: $1 (see --help)"
        return
        ;;
    esac
  done

  case "$ENFORCEMENT_OVERRIDE" in
    "" | active | disabled | evaluate) ;;
    *) ARGUMENT_ERROR="--enforcement must be active, disabled or evaluate" ;;
  esac

  if [ -n "$EXPORT_CONFIG" ]; then
    case "$EXPORT_CONFIG" in
      *.json) ;;
      *) ARGUMENT_ERROR="--export-config needs a file name ending in .json" ;;
    esac
    [ -z "${CONFIG_PATH}${EXPORT_DIR}" ] \
      || ARGUMENT_ERROR="--export-config cannot be combined with --config or --export-unmanaged"
  fi
}

main() {
  parse_arguments "$@"
  init_logging
  [ -z "$ARGUMENT_ERROR" ] || die 2 "$ARGUMENT_ERROR"

  trap cleanup EXIT
  trap 'log_warn "Interrupted. Run again to complete."; exit 130' INT TERM

  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/${SCRIPT_NAME}.XXXXXX") || die 3 "Cannot create a temporary directory"
  STORE="${TMP_DIR}/config.tsv"
  OUT_FILE="${TMP_DIR}/gh.out"
  ERR_FILE="${TMP_DIR}/gh.err"
  : > "$STORE"

  EXPORTED_NAMES="${TMP_DIR}/exported.names"
  : > "$EXPORTED_NAMES"

  log_info "Starting ${SCRIPT_NAME} ${SCRIPT_VERSION} (dry_run=${DRY_RUN}), log file: ${LOG_FILE}"
  check_prerequisites

  # Exporting only reads from GitHub, so it stops here.
  if [ -n "$EXPORT_CONFIG" ]; then
    export_config
    exit 0
  fi

  load_configuration
  log_info "Target repository: ${SLUG}"

  # Checked before anything is written to GitHub.
  if [ -n "$EXPORT_DIR" ]; then
    if ! mkdir -p "$EXPORT_DIR" 2>/dev/null || [ ! -w "$EXPORT_DIR" ]; then
      die 3 "Cannot write to export directory: ${EXPORT_DIR}"
    fi
  fi

  confirm_unverified

  if ensure_repository; then
    apply_repository_settings
    apply_security_settings
    apply_actions_settings
    apply_team_access
    apply_rulesets
  else
    log_info "Dry run: the repository does not exist, so there is nothing to compare"
  fi

  local label=changed
  [ "$DRY_RUN" = true ] && label=would_change
  log_info "Summary: ${label}=${COUNT_CHANGED} unchanged=${COUNT_UNCHANGED} failed=${COUNT_FAILED} warnings=${COUNT_WARNINGS}"

  [ "$COUNT_FAILED" -eq 0 ] || exit 1
  exit 0
}

main "$@"
