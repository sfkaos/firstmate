#!/usr/bin/env bash
# The blocking Linear queue poller: wait until one issue assigned to the
# configured agent identity is sitting in the configured queue column, then
# print one result document identifying it and exit.
#
# Usage:
#   fm-linear-poll.sh            block until there is something to report
#   fm-linear-poll.sh --once     run exactly one query and report the outcome
#
# NEVER run this in a conversational turn: it is meant to block for hours. It is
# the child bin/fm-procevent-linear.sh registers with the generic process-event
# runner, which supervises it outside the turn and turns its completion into a
# durable wake.
#
# WHY POLLING AND NOT A WEBHOOK. Firstmate runs on a laptop with no public HTTPS
# endpoint. A webhook fired while the machine is asleep is lost for good; a poll
# picks the same work up on wake. This is deliberate.
#
# WHY THERE IS NO LOCAL SEEN-ISSUES FILE. Linear's board is the only queue
# state. The match requires the queue status, and firstmate claims a pickup by
# moving the issue to In Progress, so the issue leaves the queue by the same act
# that claims it. A second local record of what has been seen could only drift
# away from the board. bin/fm-linear.sh refuses to claim into a state that is
# still the queue status, so that invariant cannot be broken by configuration.
#
# MATCHING. An issue matches when the configured queue field (assignee by
# default, delegate for a native Linear agent) is the configured identity AND
# its workflow status NAME is exactly LINEAR_QUEUE_STATUS, "Todo" by default.
# The trigger is a status name, not a status type, because a workspace can have
# several statuses of type "unstarted" - a Shaping column is one - and only the
# queue column may start a build. The tradeoff is real and deliberate: renaming
# that column requires a configuration edit, and until it is made the trigger
# stops firing rather than firing on the wrong column.
# The server filter and a second client-side check both apply, so a filter that
# a future API accepts more loosely still cannot widen what is picked up.
# The oldest matching issue in the page Linear returns wins. The page is bounded
# at 250, Linear's maximum, so the queue is first-in-first-out for any queue
# smaller than that; beyond it, some matching issue is always still picked up.
#
# RESULT DOCUMENT (stdout, the only thing this script prints there):
#   linear: <source-id>
#   status: issue|empty|config-error|auth-error|api-error|invalid
#   identifier: <CEE-123>        (issue only)
#   issue_id: <uuid>             (issue only)
#   team_key: <CEE>              (issue only)
#   project: <name>|unmapped     (issue only)
#   url: <https://linear.app/...>  (issue only)
#   detail:
#   <one sanitized line>
# Every field above is validated against a closed shape before it is printed, so
# no issue title, description, or comment can forge one. Issue CONTENT is
# deliberately absent: the handling skill reads it from Linear itself, where it
# stays clearly marked as untrusted input.
#
# `empty` is reachable only under --once, the manual "is anything queued right
# now" check; the blocking form keeps waiting instead of reporting nothing.
#
# EXIT STATUS. 0 when a matching issue was found. Non-zero for a configuration,
# authentication, or persistent API failure, whose diagnostic also goes to
# stderr for anyone running this by hand. Every one of those paths still prints
# the result document first, so the supervised run captures the reason durably
# instead of dying silently and being restarted against the same broken
# credential forever.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-linear-lib.sh
. "$SCRIPT_DIR/fm-linear-lib.sh"

SOURCE_ID=${FM_LINEAR_SOURCE_ID:-linear-intake}
ERROR_BUDGET=${FM_LINEAR_ERROR_BUDGET:-5}
ONCE=0

usage() { sed -n '2,63p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

case "${1-}" in
  '') ;;
  --once) ONCE=1 ;;
  -h|--help|help) usage ;;
  *) printf 'error: unknown argument: %s\n' "$1" >&2; exit 2 ;;
esac

case "$ERROR_BUDGET" in
  ''|*[!0-9]*|0) printf 'error: FM_LINEAR_ERROR_BUDGET must be a positive integer\n' >&2; exit 2 ;;
esac

# The single stdout writer. Field values are already validated by their callers;
# detail is sanitized here and written last, after the marker every reader stops
# at, so remote text can never be read as a field.
emit() {  # <status> <detail> [identifier issue_id team_key project url]
  local status=$1 detail=$2 identifier=${3-} issue_id=${4-} team_key=${5-} project=${6-} url=${7-}
  printf 'linear: %s\n' "$SOURCE_ID"
  printf 'status: %s\n' "$status"
  [ -z "$identifier" ] || printf 'identifier: %s\n' "$identifier"
  [ -z "$issue_id" ] || printf 'issue_id: %s\n' "$issue_id"
  [ -z "$team_key" ] || printf 'team_key: %s\n' "$team_key"
  [ -z "$project" ] || printf 'project: %s\n' "$project"
  [ -z "$url" ] || printf 'url: %s\n' "$url"
  printf 'detail:\n'
  printf '%s\n' "$(fm_linear_sanitize_line "$detail")"
}

# A refusal that is reported both ways: durably through the captured document,
# and on stderr for an operator running this by hand.
refuse() {  # <status> <detail> <exit-code>
  emit "$1" "$2"
  printf 'fm-linear-poll: %s\n' "$(fm_linear_sanitize_line "$2")" >&2
  exit "$3"
}

# Both temporary files this process can hold - the response staging file and the
# credential header - are released here, from traps that are armed before either
# exists. The header outlives a single request on purpose (see
# bin/fm-linear-lib.sh), so a signal delivered while curl is running must not be
# able to leave the key behind in TMPDIR.
BODY=
cleanup() {
  [ -z "$BODY" ] || rm -f -- "$BODY"
  fm_linear_close_auth_header
}
trap 'cleanup' EXIT
trap 'cleanup; exit 143' HUP INT TERM

if ! fm_linear_load_config; then
  refuse config-error "$FM_LINEAR_CONFIG_ERROR" 3
fi

fm_linear_open_auth_header || refuse api-error "cannot stage the Linear credential" 5

if ! fm_linear_resolve_user_id; then
  case "$FM_LINEAR_IDENTITY_CLASS" in
    auth)    refuse auth-error "$FM_LINEAR_IDENTITY_ERROR" 4 ;;
    missing) refuse config-error "$FM_LINEAR_IDENTITY_ERROR" 3 ;;
    *)       refuse api-error "$FM_LINEAR_IDENTITY_ERROR" 5 ;;
  esac
fi

# The queue filter field is a validated member of a closed set, so interpolating
# it into the document and its alias is safe; every other value is a variable,
# the queue status name included.
QUERY="query(\$u: ID!, \$s: String!) {
  issues(first: 250, filter: { $FM_LINEAR_FIELD: { id: { eq: \$u } }, state: { name: { eq: \$s } } }) {
    nodes { id identifier url createdAt team { key } state { name } actor: $FM_LINEAR_FIELD { id } }
  }
}"

BODY=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-linear-poll.XXXXXX") || {
  refuse api-error "cannot stage the Linear response" 5
}

consecutive_errors=0

while :; do
  code=$(fm_linear_query "$QUERY" \
    "$(jq -n --arg u "$FM_LINEAR_USER_ID" --arg s "$FM_LINEAR_QUEUE_STATUS" '{u:$u,s:$s}')" "$BODY") || {
    refuse api-error "cannot build the Linear issue query" 5
  }
  class=$(fm_linear_result_class "$code" "$BODY")
  case "$class" in
    auth)
      refuse auth-error "$(fm_linear_result_detail "$code" "$BODY")" 4
      ;;
    api)
      refuse api-error "$(fm_linear_result_detail "$code" "$BODY")" 5
      ;;
    transient)
      consecutive_errors=$((consecutive_errors + 1))
      if [ "$consecutive_errors" -ge "$ERROR_BUDGET" ]; then
        refuse api-error \
          "the Linear API failed on $consecutive_errors consecutive polls: $(fm_linear_result_detail "$code" "$BODY")" 5
      fi
      [ "$ONCE" -eq 1 ] && refuse api-error "$(fm_linear_result_detail "$code" "$BODY")" 5
      sleep "$FM_LINEAR_INTERVAL"
      continue
      ;;
  esac
  consecutive_errors=0

  # Re-apply both halves of the match locally. The server already filtered, but
  # a pickup is authority to spend real work, so it is proved twice.
  match=$(jq -r --arg u "$FM_LINEAR_USER_ID" --arg s "$FM_LINEAR_QUEUE_STATUS" '
    [ .data.issues.nodes[]?
      | select((.state.name // "") == $s)
      | select(.actor.id == $u)
      | select((.identifier // "") != "" and (.id // "") != "")
    ]
    | sort_by(.createdAt // "")
    | .[0]
    | if . == null then "" else
        [(.identifier // ""), (.id // ""), (.team.key // ""), (.url // "")] | @tsv
      end
  ' "$BODY" 2>/dev/null) || match=

  if [ -n "$match" ]; then
    IFS=$'\t' read -r identifier issue_id team_key url <<< "$match"
    if ! fm_linear_identifier_valid "$identifier" \
      || ! fm_linear_issue_id_valid "$issue_id" \
      || ! fm_linear_team_key_valid "$team_key" \
      || ! fm_linear_url_valid "$url"; then
      refuse invalid \
        "a matching Linear issue was returned with an unusable identifier, id, team key, or URL" 6
    fi
    project=$(fm_linear_project_for_team "$team_key")
    [ -n "$project" ] || project=unmapped
    emit issue "assigned in the $FM_LINEAR_QUEUE_STATUS column and ready to pick up" \
      "$identifier" "$issue_id" "$team_key" "$project" "$url"
    exit 0
  fi

  if [ "$ONCE" -eq 1 ]; then
    emit empty "no issue is assigned to the configured identity in the $FM_LINEAR_QUEUE_STATUS column"
    exit 0
  fi
  sleep "$FM_LINEAR_INTERVAL"
done
