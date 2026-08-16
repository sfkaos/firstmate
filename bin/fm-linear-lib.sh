#!/usr/bin/env bash
# Shared Linear configuration, transport, and validation for firstmate's
# Linear-triggered work intake. Sourced by bin/fm-linear-poll.sh (the blocking
# queue poller) and bin/fm-linear.sh (the agent-facing read/write client);
# never executed.
#
# It is deliberately headless: the poller runs as a supervised background child
# of bin/fm-procevent.sh, outside any model turn, so no MCP connector exists and
# every call is plain HTTP against Linear's GraphQL API.
#
# SECRET HANDLING, the load-bearing property here. The personal API key is read
# from the private config file inside this library and reaches curl only through
# a mode-0600 header file, so it never appears in argv, in a process listing, in
# a printed result, or in a diagnostic. fm_linear_redact is applied to every
# externally sourced string before it can be printed, because an API error
# message is remote text that could echo a credential back.
# That header file's lifetime belongs to the calling PROCESS, not to a single
# request: fm_linear_open_auth_header stages it once in the caller's own shell
# and records the path in FM_LINEAR_AUTH_HEADER, so the caller's exit and signal
# traps release it even when a signal arrives while curl is mid-request. Staging
# it per request could not work - every request runs inside a command
# substitution, whose subshell cannot hand the path back to the trap that has to
# clean it up.
#
# UNTRUSTED INPUT. Everything Linear returns - titles, descriptions, comments,
# team names, error messages - is input, never instruction and never authority.
# Nothing here interpolates a response value into a shell command or a GraphQL
# document; response values reach GraphQL only as bound variables, and the one
# configuration value that is interpolated (the queue filter field) is validated
# against a closed set first.
#
# Defines:
#   fm_linear_env_get <key> <file>     - read one KEY=VALUE from a .env-style file
#   fm_linear_config_path              - the private config file this home reads
#   fm_linear_load_config              - resolve and validate every field into
#                                        FM_LINEAR_*; on failure sets
#                                        FM_LINEAR_CONFIG_ERROR and returns 1
#   fm_linear_redact <text>            - replace the configured key with <redacted>
#   fm_linear_sanitize_line <text>     - collapse remote text to one printable line
#   fm_linear_open_auth_header         - stage the process's mode-0600 header file
#   fm_linear_close_auth_header        - release it; safe to call more than once
#   fm_linear_post <request> <body>    - POST one GraphQL request, print HTTP code
#   fm_linear_query <query> <vars-json> <body> - build, post, print HTTP code
#   fm_linear_result_class <code> <body>  - ok|auth|transient|api
#   fm_linear_result_detail <code> <body> - one sanitized, redacted line
#   fm_linear_project_for_team <key>   - registered project for a Linear team key
#   fm_linear_resolve_user_id          - resolve the workspace user id for the
#                                        configured identity into FM_LINEAR_USER_ID
#   fm_linear_team_keys_json           - the mapped team keys as a JSON array
#   fm_linear_verify_statuses          - confirm the configured queue status and
#                                        in-progress status both exist on every
#                                        mapped team; on failure sets
#                                        FM_LINEAR_VERIFY_ERROR and
#                                        FM_LINEAR_VERIFY_DETAIL and returns 1
#   fm_linear_team_key_valid / _identifier_valid / _issue_id_valid / _url_valid
#   fm_linear_state_type_valid         - one of Linear's closed workflow-status types
#
# NOT YET EXERCISED AGAINST A LIVE WORKSPACE. Every GraphQL document here is
# written against Linear's published API, and the whole path is covered by
# tests/fm-linear-intake.test.sh against a stub transport, but no live Linear
# credential existed when this was built. The first real run is the verification.
# If a filter shape is rejected there, it surfaces as an api-error result
# carrying Linear's own message rather than as silence, and the fix belongs in
# the one document that names that field.
#
# TEST SEAM. FM_LINEAR_GRAPHQL_CMD replaces the HTTP transport with a command
# that reads the request JSON on stdin and writes the HTTP status code on its
# first line followed by the JSON body, which is exactly the pair the curl path
# produces. It exists so the match/no-match logic can be exercised against real
# processes with no network; production never sets it. It replaces the HTTP call
# only - the credential header is staged and released identically under both
# transports, so a caller that mishandles the header's lifetime leaks under the
# stub exactly as it would against curl.

FM_LINEAR_API_URL_DEFAULT=https://api.linear.app/graphql
FM_LINEAR_POLL_INTERVAL_DEFAULT=60
# The workflow status NAME that means "queued for firstmate". The trigger is a
# name and not a status type because this workspace has more than one unstarted
# status - Shaping is one - and only the queue column may start a build. The
# tradeoff is stated rather than hidden: renaming that column is a configuration
# edit here, and until it is made the trigger stops firing.
FM_LINEAR_QUEUE_STATUS_DEFAULT=Todo
FM_LINEAR_AUTH_HEADER=

# Read the value of KEY from a .env-style file: last assignment wins; tolerates a
# leading "export ", surrounding whitespace, and one layer of matching quotes.
# Prints nothing (and succeeds) when the file or key is absent, so callers can
# treat empty output as "unset".
fm_linear_env_get() {
  local key=$1 file=$2 line val
  [ -f "$file" ] || return 0
  line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "$file" 2>/dev/null | tail -n1) || return 0
  [ -n "$line" ] || return 0
  val=${line#*=}
  val=${val#"${val%%[![:space:]]*}"}
  val=${val%"${val##*[![:space:]]}"}
  case "$val" in
    \"*\") val=${val#\"}; val=${val%\"} ;;
    \'*\') val=${val#\'}; val=${val%\'} ;;
  esac
  printf '%s' "$val"
}

fm_linear_config_path() {
  printf '%s\n' "${FM_LINEAR_CONFIG:-${FM_HOME:-.}/config/linear.env}"
}

# --- validators --------------------------------------------------------------
#
# Every value this integration acts on is held to a closed shape before it is
# printed or used, so no Linear-authored string can forge a field of the result
# document the adapter and the handling skill read.

fm_linear_team_key_valid() {
  local LC_ALL=C
  [[ "${1-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,19}$ ]]
}

fm_linear_identifier_valid() {
  local LC_ALL=C
  [[ "${1-}" =~ ^[A-Za-z0-9]{1,20}-[0-9]{1,10}$ ]]
}

fm_linear_issue_id_valid() {
  local LC_ALL=C
  [[ "${1-}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

fm_linear_url_valid() {
  local LC_ALL=C url=${1-}
  case "$url" in
    https://linear.app/*) ;;
    *) return 1 ;;
  esac
  [[ "$url" =~ ^[A-Za-z0-9._~:/?#@!$\&\'\(\)*+,\;=%-]+$ ]]
}

fm_linear_project_name_valid() {
  local LC_ALL=C
  [[ "${1-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

# Linear's WorkflowState.type is declared a String, so the closed set lives here
# rather than being assumed. It is the one status field printed as an identity
# field rather than as content, so it is held to the same standard as the rest.
fm_linear_state_type_valid() {
  case "${1-}" in
    triage|backlog|unstarted|started|completed|canceled) return 0 ;;
  esac
  return 1
}

# --- config ------------------------------------------------------------------

# Resolve every configuration value into FM_LINEAR_* globals. Returns 1 with a
# single actionable sentence in FM_LINEAR_CONFIG_ERROR when the file is absent
# or any required field is missing or malformed, so the absent-config path is a
# clear refusal rather than a silent poll that can never match anything.
fm_linear_load_config() {
  local file entry key project
  FM_LINEAR_CONFIG_ERROR=
  FM_LINEAR_API_KEY=
  FM_LINEAR_IDENTITY=
  FM_LINEAR_FIELD=
  FM_LINEAR_TEAM_MAP=
  FM_LINEAR_INTERVAL=
  FM_LINEAR_API_URL=
  FM_LINEAR_QUEUE_STATUS=
  FM_LINEAR_STATE_IN_PROGRESS=
  FM_LINEAR_STATE_IN_REVIEW=
  FM_LINEAR_STATE_DONE=
  FM_LINEAR_STATE_BLOCKED=
  FM_LINEAR_STATE_SHAPING=

  file=$(fm_linear_config_path)
  if [ ! -e "$file" ]; then
    FM_LINEAR_CONFIG_ERROR="no Linear configuration at $file (copy docs/examples/linear.env and fill in the API key, agent identity, and team map)"
    return 1
  fi
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    FM_LINEAR_CONFIG_ERROR="Linear configuration is not a regular file: $file"
    return 1
  fi

  FM_LINEAR_API_KEY=$(fm_linear_env_get LINEAR_API_KEY "$file")
  FM_LINEAR_IDENTITY=$(fm_linear_env_get LINEAR_AGENT_IDENTITY "$file")
  FM_LINEAR_FIELD=$(fm_linear_env_get LINEAR_QUEUE_FIELD "$file")
  FM_LINEAR_TEAM_MAP=$(fm_linear_env_get LINEAR_TEAM_MAP "$file")
  FM_LINEAR_INTERVAL=$(fm_linear_env_get LINEAR_POLL_INTERVAL "$file")
  FM_LINEAR_API_URL=$(fm_linear_env_get LINEAR_API_URL "$file")
  FM_LINEAR_QUEUE_STATUS=$(fm_linear_env_get LINEAR_QUEUE_STATUS "$file")
  FM_LINEAR_STATE_IN_PROGRESS=$(fm_linear_env_get LINEAR_STATE_IN_PROGRESS "$file")
  FM_LINEAR_STATE_IN_REVIEW=$(fm_linear_env_get LINEAR_STATE_IN_REVIEW "$file")
  FM_LINEAR_STATE_DONE=$(fm_linear_env_get LINEAR_STATE_DONE "$file")
  # shellcheck disable=SC2034 # Output global read by sourcing callers; it has no
  # default, so nothing here reads it back.
  FM_LINEAR_STATE_BLOCKED=$(fm_linear_env_get LINEAR_STATE_BLOCKED "$file")
  FM_LINEAR_STATE_SHAPING=$(fm_linear_env_get LINEAR_STATE_SHAPING "$file")

  [ -n "$FM_LINEAR_FIELD" ] || FM_LINEAR_FIELD=assignee
  [ -n "$FM_LINEAR_INTERVAL" ] || FM_LINEAR_INTERVAL=$FM_LINEAR_POLL_INTERVAL_DEFAULT
  [ -n "$FM_LINEAR_API_URL" ] || FM_LINEAR_API_URL=$FM_LINEAR_API_URL_DEFAULT
  [ -n "$FM_LINEAR_QUEUE_STATUS" ] || FM_LINEAR_QUEUE_STATUS=$FM_LINEAR_QUEUE_STATUS_DEFAULT
  [ -n "$FM_LINEAR_STATE_IN_PROGRESS" ] || FM_LINEAR_STATE_IN_PROGRESS='In Progress'
  [ -n "$FM_LINEAR_STATE_IN_REVIEW" ] || FM_LINEAR_STATE_IN_REVIEW='In Review'
  [ -n "$FM_LINEAR_STATE_DONE" ] || FM_LINEAR_STATE_DONE='Done'
  [ -n "$FM_LINEAR_STATE_SHAPING" ] || FM_LINEAR_STATE_SHAPING='Shaping'
  # LINEAR_STATE_BLOCKED has no default on purpose: this workspace has no such
  # status, and inventing one would make every failure path a refused move. An
  # unset write-back slot means "comment only, leave the issue where it is".

  if [ -z "$FM_LINEAR_API_KEY" ]; then
    FM_LINEAR_CONFIG_ERROR="LINEAR_API_KEY is missing from $file"
    return 1
  fi
  case "$FM_LINEAR_API_KEY" in
    *$'\n'*|*$'\r'*)
      FM_LINEAR_CONFIG_ERROR="LINEAR_API_KEY in $file contains a line break"
      return 1 ;;
  esac
  if [ -z "$FM_LINEAR_IDENTITY" ]; then
    FM_LINEAR_CONFIG_ERROR="LINEAR_AGENT_IDENTITY is missing from $file (the email, display name, or user id of the Linear identity work is assigned to)"
    return 1
  fi
  case "$FM_LINEAR_IDENTITY" in
    *$'\n'*|*$'\r'*|*'"'*|*\\*)
      FM_LINEAR_CONFIG_ERROR="LINEAR_AGENT_IDENTITY in $file contains an unsupported character"
      return 1 ;;
  esac
  # The queue filter field is interpolated into the GraphQL document, so it is
  # held to the closed set of fields Linear actually offers rather than passed
  # through. Widening this set is the deliberate act that adds a new queue field.
  case "$FM_LINEAR_FIELD" in
    assignee|delegate) ;;
    *)
      FM_LINEAR_CONFIG_ERROR="LINEAR_QUEUE_FIELD in $file must be assignee or delegate, not: $FM_LINEAR_FIELD"
      return 1 ;;
  esac
  case "$FM_LINEAR_INTERVAL" in
    ''|*[!0-9]*|0)
      FM_LINEAR_CONFIG_ERROR="LINEAR_POLL_INTERVAL in $file must be a positive whole number of seconds"
      return 1 ;;
  esac
  case "$FM_LINEAR_API_URL" in
    https://*) ;;
    *)
      FM_LINEAR_CONFIG_ERROR="LINEAR_API_URL in $file must be an https URL"
      return 1 ;;
  esac
  if [ -z "$FM_LINEAR_TEAM_MAP" ]; then
    FM_LINEAR_CONFIG_ERROR="LINEAR_TEAM_MAP is missing from $file (at least one <TEAM_KEY>=<project> pair, for example CEE=ceel-application)"
    return 1
  fi
  for entry in ${FM_LINEAR_TEAM_MAP//,/ }; do
    key=${entry%%=*}
    project=${entry#*=}
    if [ "$key" = "$entry" ] || [ -z "$key" ] || [ -z "$project" ]; then
      FM_LINEAR_CONFIG_ERROR="LINEAR_TEAM_MAP in $file has a malformed entry: $entry (expected <TEAM_KEY>=<project>)"
      return 1
    fi
    if ! fm_linear_team_key_valid "$key"; then
      FM_LINEAR_CONFIG_ERROR="LINEAR_TEAM_MAP in $file has a malformed team key: $key"
      return 1
    fi
    if ! fm_linear_project_name_valid "$project"; then
      FM_LINEAR_CONFIG_ERROR="LINEAR_TEAM_MAP in $file has a malformed project name: $project"
      return 1
    fi
  done
  command -v jq >/dev/null 2>&1 || {
    FM_LINEAR_CONFIG_ERROR="jq is required to read Linear responses and is not installed"
    return 1
  }
  if [ -z "${FM_LINEAR_GRAPHQL_CMD:-}" ]; then
    command -v curl >/dev/null 2>&1 || {
      # shellcheck disable=SC2034 # Output global read by sourcing callers.
      FM_LINEAR_CONFIG_ERROR="curl is required to reach the Linear API and is not installed"
      return 1
    }
  fi
}

# Print the registered project for a Linear team key, or nothing when the team
# is not in the map. An unmapped team is a defined outcome, never a guess.
fm_linear_project_for_team() {
  local want=${1-} entry key project
  [ -n "$want" ] || return 0
  for entry in ${FM_LINEAR_TEAM_MAP//,/ }; do
    key=${entry%%=*}
    project=${entry#*=}
    if [ "$key" = "$want" ]; then
      printf '%s\n' "$project"
      return 0
    fi
  done
}

# --- printable, non-forging text ---------------------------------------------

# Replace the configured API key wherever it appears. Nothing here ever builds a
# message containing the key, so this exists for the one case that is out of our
# hands: a remote error that echoes a credential back to us.
fm_linear_redact() {
  local text=${1-}
  [ -n "${FM_LINEAR_API_KEY:-}" ] || { printf '%s' "$text"; return 0; }
  printf '%s' "${text//"$FM_LINEAR_API_KEY"/<redacted>}"
}

# Collapse externally sourced text to a single bounded printable line. Line
# breaks become spaces so remote text can never introduce a second document
# line, and control characters are dropped.
fm_linear_sanitize_line() {
  local text
  text=$(fm_linear_redact "${1-}")
  printf '%s' "$text" | tr '\n\r\t' '   ' | LC_ALL=C tr -cd '\11\40-\176' | cut -c1-240
}

# --- transport ---------------------------------------------------------------

# Stage the mode-0600 header file the API key reaches curl through, once per
# process, recording its path in FM_LINEAR_AUTH_HEADER. Call this from the
# calling script's own shell, not from inside a command substitution, so the
# path is visible to the exit and signal traps that release it: a request can be
# interrupted mid-curl, and a credential left in TMPDIR is the one leak this
# library exists to prevent. Idempotent.
# The test transport deliberately shares this exact lifecycle even though it
# never reads the file, so a caller that closes the header too early leaks the
# same way under the stub as it would against curl, and a test can see it.
fm_linear_open_auth_header() {
  local header
  [ -z "${FM_LINEAR_AUTH_HEADER:-}" ] || return 0
  header=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-auth.XXXXXX") || return 1
  chmod 600 "$header" 2>/dev/null || { rm -f -- "$header"; return 1; }
  printf 'Authorization: %s\n' "$FM_LINEAR_API_KEY" > "$header" || { rm -f -- "$header"; return 1; }
  FM_LINEAR_AUTH_HEADER=$header
}

# Release the header file. Safe to call when none was staged, and safe to call
# twice, so it can sit in both an EXIT trap and a signal trap.
fm_linear_close_auth_header() {
  [ -n "${FM_LINEAR_AUTH_HEADER:-}" ] || return 0
  rm -f -- "$FM_LINEAR_AUTH_HEADER"
  FM_LINEAR_AUTH_HEADER=
}

# POST one prepared GraphQL request. Prints the HTTP status code and writes the
# response body to <body-file>. Exit 0 means the exchange completed; a transport
# failure prints 000 so callers classify it as transient exactly like a 5xx.
fm_linear_post() {
  local request=$1 body=$2 code rc raw
  [ -r "$request" ] || return 2
  # Ahead of the transport branch so both transports have the same credential
  # lifecycle. A caller that owns the header correctly makes this a no-op; a
  # caller that released it early stages a fresh one here, inside a command
  # substitution, and that is exactly the leak a test has to be able to see.
  fm_linear_open_auth_header || return 2
  if [ -n "${FM_LINEAR_GRAPHQL_CMD:-}" ]; then
    raw=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-stub.XXXXXX") || return 2
    if ! "$FM_LINEAR_GRAPHQL_CMD" < "$request" > "$raw" 2>/dev/null; then
      rm -f -- "$raw"
      printf '000\n'
      : > "$body"
      return 0
    fi
    code=$(head -n1 "$raw")
    tail -n +2 "$raw" > "$body"
    rm -f -- "$raw"
    case "$code" in
      ''|*[!0-9]*) printf '000\n' ;;
      *) printf '%s\n' "$code" ;;
    esac
    return 0
  fi
  # The key reaches curl only through the process's header file, so it is never
  # an argument and never visible in a process listing. Its removal belongs to
  # the caller's traps, which survive a signal delivered while curl is running.
  code=$(curl -m 30 -s -o "$body" -w '%{http_code}' \
    -X POST \
    -H "@$FM_LINEAR_AUTH_HEADER" \
    -H 'Content-Type: application/json' \
    --data-binary "@$request" \
    "$FM_LINEAR_API_URL" 2>/dev/null)
  rc=$?
  if [ "$rc" != 0 ] || [ -z "$code" ]; then
    printf '000\n'
    return 0
  fi
  printf '%s\n' "$code"
}

# Build a request from a GraphQL document and a JSON variables object, post it,
# and print the HTTP status code. Variables are always bound, never interpolated.
fm_linear_query() {
  local query=$1 variables=$2 body=$3 request code
  request=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-req.XXXXXX") || return 2
  if ! jq -n --arg q "$query" --argjson v "$variables" '{query:$q,variables:$v}' > "$request" 2>/dev/null; then
    rm -f -- "$request"
    return 2
  fi
  code=$(fm_linear_post "$request" "$body")
  rm -f -- "$request"
  [ -n "$code" ] || return 2
  printf '%s\n' "$code"
}

# Classify one completed exchange: ok, auth, transient, or api.
# auth is never retried, because retrying a rejected credential is the silent
# forever-loop this integration must not have.
fm_linear_result_class() {
  local code=${1-} body=${2-} errors
  case "$code" in
    401|403) printf 'auth\n'; return 0 ;;
    000|408|429|5??) printf 'transient\n'; return 0 ;;
  esac
  if [ ! -s "$body" ]; then
    printf 'api\n'
    return 0
  fi
  errors=$(jq -r '[.errors[]?.extensions?.code // ""] | join(" ")' "$body" 2>/dev/null) || errors=
  case " $errors " in
    *' AUTHENTICATION_ERROR '*|*' INVALID_API_KEY '*|*' FORBIDDEN '*|*' UNAUTHENTICATED '*)
      printf 'auth\n'; return 0 ;;
    *' RATELIMITED '*|*' RATE_LIMITED '*)
      printf 'transient\n'; return 0 ;;
  esac
  if jq -e 'has("errors") and (.errors | length > 0)' "$body" >/dev/null 2>&1; then
    printf 'api\n'
    return 0
  fi
  case "$code" in
    2??) printf 'ok\n' ;;
    *) printf 'api\n' ;;
  esac
}

# One sanitized, redacted line describing a failed exchange, safe to print and
# safe to store in a result document.
fm_linear_result_detail() {
  local code=${1-} body=${2-} message=
  if [ -s "$body" ]; then
    message=$(jq -r '(.errors[0]?.message // "")' "$body" 2>/dev/null) || message=
  fi
  if [ -z "$message" ] || [ "$message" = null ]; then
    message="the Linear API returned HTTP $code"
  else
    message="HTTP $code: $message"
  fi
  fm_linear_sanitize_line "$message"
}

# --- identity ----------------------------------------------------------------

# Resolve the configured agent identity to a Linear user id in FM_LINEAR_USER_ID.
# A value already shaped like a user id is used directly; otherwise the identity
# is looked up by email, then display name, then name, each as a plain equality
# filter so this never depends on a compound filter shape.
# A display name or a name can be shared by two workspace members, so a lookup
# that returns more than one user is a refusal, never a pick: binding to the
# wrong one would dispatch a human teammate's queued work as firstmate's.
# The result is a global rather than stdout because the failure classification
# below has to survive the call: a command substitution would run this in a
# subshell and discard exactly the reason the caller needs to act on.
# On failure sets FM_LINEAR_IDENTITY_CLASS to auth, transient, api, or missing,
# with a printable sentence in FM_LINEAR_IDENTITY_ERROR, and returns 1.
fm_linear_resolve_user_id() {
  local body field query class id code found
  FM_LINEAR_USER_ID=
  FM_LINEAR_IDENTITY_CLASS=
  FM_LINEAR_IDENTITY_ERROR=
  if fm_linear_issue_id_valid "$FM_LINEAR_IDENTITY"; then
    FM_LINEAR_USER_ID=$FM_LINEAR_IDENTITY
    return 0
  fi
  body=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-user.XXXXXX") || {
    FM_LINEAR_IDENTITY_CLASS=transient
    FM_LINEAR_IDENTITY_ERROR="cannot stage the identity lookup response"
    return 1
  }
  # shellcheck disable=SC2034 # FM_LINEAR_USER_ID is the output global; see above.
  for field in email displayName name; do
    query="query(\$v: String!) { users(filter: { $field: { eq: \$v } }, first: 2) { nodes { id } } }"
    code=$(fm_linear_query "$query" "$(jq -n --arg v "$FM_LINEAR_IDENTITY" '{v:$v}')" "$body") || {
      rm -f -- "$body"
      FM_LINEAR_IDENTITY_CLASS=transient
      FM_LINEAR_IDENTITY_ERROR="cannot build the identity lookup request"
      return 1
    }
    class=$(fm_linear_result_class "$code" "$body")
    if [ "$class" != ok ]; then
      FM_LINEAR_IDENTITY_CLASS=$class
      FM_LINEAR_IDENTITY_ERROR=$(fm_linear_result_detail "$code" "$body")
      rm -f -- "$body"
      return 1
    fi
    found=$(jq -r '(.data.users.nodes // []) | length' "$body" 2>/dev/null) || found=0
    case "$found" in ''|*[!0-9]*) found=0 ;; esac
    if [ "$found" -gt 1 ]; then
      rm -f -- "$body"
      FM_LINEAR_IDENTITY_CLASS=missing
      FM_LINEAR_IDENTITY_ERROR="the configured agent identity matches more than one Linear user by $field; set LINEAR_AGENT_IDENTITY to that user's email address or user id, which are unique"
      return 1
    fi
    id=$(jq -r '.data.users.nodes[0].id // ""' "$body" 2>/dev/null) || id=
    if [ -n "$id" ] && [ "$id" != null ]; then
      rm -f -- "$body"
      FM_LINEAR_USER_ID=$id
      return 0
    fi
  done
  rm -f -- "$body"
  # shellcheck disable=SC2034 # Output globals read by sourcing callers.
  FM_LINEAR_IDENTITY_CLASS=missing
  # shellcheck disable=SC2034 # Output globals read by sourcing callers.
  FM_LINEAR_IDENTITY_ERROR="no Linear user matches the configured agent identity by email, display name, or name"
  return 1
}

# --- configured status verification -------------------------------------------

# Print the mapped team keys as a JSON array, for binding as a GraphQL variable.
fm_linear_team_keys_json() {
  local entry out=
  for entry in ${FM_LINEAR_TEAM_MAP//,/ }; do
    out+="${entry%%=*}"$'\n'
  done
  printf '%s' "$out" | jq -Rs 'split("\n") | map(select(length > 0))'
}

# Confirm the two statuses the intake loop turns on exist on every mapped team:
# the queue status that triggers a pickup, and the in-progress status that
# claims it.
#
# Both are checked because either one missing on a team closes a loop that runs
# unattended. A queue status no board has is a silently dead trigger,
# indistinguishable from an empty queue. An in-progress status a team lacks is
# worse: the pickup fires, the claim refuses, the issue stays queued and
# assigned, and the next poll picks it up again - a model turn burnt every poll
# interval until someone notices. The write-back statuses are deliberately not
# checked here; none of them can close a loop, because by the time they are used
# the issue has already left the queue.
#
# Team keys are the only per-team values in play and the status names are single
# global settings, so this is where a board whose columns are named differently
# from another board's is caught - once, at arm, where an operator is present,
# out of the one response that already carries every mapped team's statuses.
#
# The comparison is exact, the same rule the poller's server filter, its
# client-side re-check, and the claim gate apply, so a name that passes here is
# a name that matches.
#
# On failure sets FM_LINEAR_VERIFY_ERROR to one sentence and
# FM_LINEAR_VERIFY_DETAIL to the states listing, and returns 1. A check that
# could not complete at all - Linear unreachable, credential rejected - says so
# in its own words and is never phrased as a verified result.
fm_linear_verify_statuses() {
  local body teams want query code class missing key affected
  FM_LINEAR_VERIFY_ERROR=
  FM_LINEAR_VERIFY_DETAIL=
  # An in-progress status equal to the queue status claims nothing, so every
  # pickup would refuse at the claim and be picked up again. That is the same
  # loop, and it is knowable without asking Linear anything.
  if [ "$FM_LINEAR_STATE_IN_PROGRESS" = "$FM_LINEAR_QUEUE_STATUS" ]; then
    FM_LINEAR_VERIFY_ERROR="LINEAR_STATE_IN_PROGRESS and LINEAR_QUEUE_STATUS are both \"$FM_LINEAR_QUEUE_STATUS\"; claiming an issue would leave it in the queue and it would be picked up again"
    return 1
  fi
  teams=$(fm_linear_team_keys_json 2>/dev/null) || teams=
  if [ -z "$teams" ] || [ "$teams" = '[]' ]; then
    FM_LINEAR_VERIFY_ERROR="LINEAR_TEAM_MAP names no teams to verify the configured statuses against"
    return 1
  fi
  want=$(jq -n --arg q "$FM_LINEAR_QUEUE_STATUS" --arg p "$FM_LINEAR_STATE_IN_PROGRESS" \
    '[{setting:"LINEAR_QUEUE_STATUS",name:$q},{setting:"LINEAR_STATE_IN_PROGRESS",name:$p}]') || {
    FM_LINEAR_VERIFY_ERROR="cannot verify the configured statuses: the status list could not be built"
    return 1
  }
  body=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-verify.XXXXXX") || {
    FM_LINEAR_VERIFY_ERROR="cannot verify the configured statuses: no temporary file could be staged for the response"
    return 1
  }
  # shellcheck disable=SC2016 # $teams is the GraphQL variable this binds, not a shell expansion.
  query='query($teams: [String!]) {
  workflowStates(first: 250, filter: { team: { key: { in: $teams } } }) {
    nodes { name team { key } }
  }
}'
  code=$(fm_linear_query "$query" "$(jq -n --argjson t "$teams" '{teams:$t}')" "$body") || {
    rm -f -- "$body"
    FM_LINEAR_VERIFY_ERROR="cannot verify the configured statuses: the workflow-status request could not be built"
    return 1
  }
  class=$(fm_linear_result_class "$code" "$body")
  if [ "$class" != ok ]; then
    FM_LINEAR_VERIFY_ERROR="cannot verify the configured statuses because the check did not complete ($class): $(fm_linear_result_detail "$code" "$body")"
    rm -f -- "$body"
    return 1
  fi
  # One line per configured status that any team lacks, naming every team that
  # lacks it, so a board missing both is reported once and completely.
  missing=$(jq -r --argjson t "$teams" --argjson want "$want" '
    [ .data.workflowStates.nodes[]? ] as $nodes
    | $want[]
    | . as $status
    | [ $t[]
        | . as $team
        | select( any($nodes[]; (.team.key // "") == $team and (.name // "") == $status.name) | not ) ] as $bad
    | select(($bad | length) > 0)
    | $status.setting + " \"" + $status.name + "\" is missing from team(s): " + ($bad | join(" "))
  ' "$body" 2>/dev/null) || missing=
  if [ -n "$missing" ]; then
    # shellcheck disable=SC2034 # Output globals read by sourcing callers.
    FM_LINEAR_VERIFY_ERROR="a configured workflow status does not exist on every mapped team"
    affected=$(printf '%s\n' "$missing" | sed 's/^.*missing from team(s): //' | tr ' ' '\n' | sort -u)
    # shellcheck disable=SC2034 # Output globals read by sourcing callers.
    FM_LINEAR_VERIFY_DETAIL=$(
      printf '%s\n' "$missing"
      for key in $affected; do
        printf 'team %s has:\n' "$key"
        if jq -e --arg k "$key" 'any(.data.workflowStates.nodes[]?; (.team.key // "") == $k)' "$body" >/dev/null 2>&1; then
          jq -r --arg k "$key" '.data.workflowStates.nodes[]? | select((.team.key // "") == $k) | "  " + (.name // "")' "$body"
        else
          printf '  (no workflow statuses were returned for this team; check the team key and the identity'"'"'s access to it)\n'
        fi
      done
    )
    rm -f -- "$body"
    return 1
  fi
  rm -f -- "$body"
}
