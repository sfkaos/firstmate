#!/usr/bin/env bash
# Linear adapter for the generic process-to-event runner: keep one blocking
# Linear queue poller armed so an issue assigned to firstmate's agent identity
# in the configured queue column becomes a durable wake instead of something a
# session has to remember to go looking for.
#
# Usage:
#   fm-procevent-linear.sh arm
#   fm-procevent-linear.sh finish <result-file> --claimed
#   fm-procevent-linear.sh finish <result-file> --failed <reason>
#   fm-procevent-linear.sh classify <result-file>
#   fm-procevent-linear.sh terminal <result-file>
#   fm-procevent-linear.sh field <result-file> <name>
#   fm-procevent-linear.sh source-id
#   fm-procevent-linear.sh retire
#
# arm        Register bin/fm-linear-poll.sh as process-event source
#            "linear-intake". Refuses when the Linear configuration is absent or
#            incomplete, when the source is already armed, and when a captured
#            pickup has not been acknowledged yet, so re-arming can never drop a
#            pickup on the floor. It also makes ONE call to Linear to confirm
#            that both statuses the intake loop turns on - the queue status and
#            the in-progress status that claims a pickup - exist on every mapped
#            team, because either one missing leaves a loop nobody is watching:
#            a trigger that is silently dead and looks exactly like an empty
#            queue, or a pickup that fails its claim and is picked up again every
#            poll interval. That check belongs here, where an operator is
#            present, and never on the poll path. The runner starts the poller on
#            the watcher's next cycle; arm never blocks on the queue itself.
# finish     End one captured pickup. ALWAYS acknowledges it, and re-arms only
#            on --claimed. --failed <reason> is for a pickup whose Linear
#            write-back did not take, and it deliberately leaves intake
#            disarmed. This is the only completion path the handling skill uses;
#            see WHY FINISH EXISTS below.
# classify   Print the outcome class a handler should act on: issue, empty,
#            config-error, auth-error, api-error, invalid, or unknown.
# terminal   Exit 0. Every captured Linear result ends this poll generation -
#            the poller reports exactly one outcome and exits - so the runner
#            retires the registration rather than restarting a poll that would
#            either re-report the same unclaimed issue or spin against a broken
#            credential. Re-arming is therefore always a deliberate act.
# field      Print one validated field of a captured result. The read stops at
#            the detail: marker, so nothing Linear authored can forge a field.
# source-id  Print the canonical source id.
# retire     Drop the registration and stop this home's poller. Idempotent, and
#            still the supported explicit path after a captured result already
#            retired the source itself.
#
# WHY FINISH EXISTS. Re-arming is only safe once the issue has actually left the
# queue - moved out of the queue status by a claim, or unassigned and parked by
# the unroutable path. When a write-back does not take, the issue is still
# assigned and still queued, so re-arming hands the poller the same issue again
# within one poll interval: a wake, a failure, and another wake, unattended, for
# as long as nobody is watching. Acknowledging is still required on that path,
# because an unacknowledged pickup re-announces on every watcher cycle instead.
#
# So the two halves are one command rather than two the caller sequences. finish
# always acknowledges and arms only on --claimed, which makes "re-armed after a
# write-back that failed" unrepresentable rather than merely discouraged - a
# procedure that gets it wrong cannot express the wrong thing, and a path added
# later inherits the rule for free. .agents/skills/linear-intake/SKILL.md owns
# which outcome each of its paths reports; this file owns what each one does.
#
# THIS ADAPTER APPLIES NOTHING BY ITSELF. It has no autohandle command, because
# turning a Linear issue into dispatched firstmate work is judgment - which
# project, ship or scout, which delivery mode - and judgment belongs in a model
# turn, not in a supervised background child. It also never merges anything: a
# Linear assignment authorizes doing the work and opening a PR, and AGENTS.md
# section 7 remains the only owner of merge authority.
#
# Ownership, durable capture, publication, restart recovery, and the handled
# acknowledgement all belong to bin/fm-procevent.sh; this adapter owns only what
# is specific to Linear.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# shellcheck source=bin/fm-linear-lib.sh
. "$SCRIPT_DIR/fm-linear-lib.sh"

SOURCE_ID=${FM_LINEAR_SOURCE_ID:-linear-intake}

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,73p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

# arm reaches Linear, so this process can hold the credential header; releasing
# it belongs to these traps, exactly as in the poller and the client.
trap 'fm_linear_close_auth_header' EXIT
trap 'fm_linear_close_auth_header; exit 143' HUP INT TERM

cmd_source_id() {
  fm_procevent_source_id_valid "$SOURCE_ID" || die "source id must be path-safe: $SOURCE_ID"
  printf '%s\n' "$SOURCE_ID"
}

cmd_arm() {
  local registration pending
  [ "$#" -eq 0 ] || usage
  fm_procevent_source_id_valid "$SOURCE_ID" || die "source id must be path-safe: $SOURCE_ID"
  # Refuse on absent or incomplete configuration here, not only inside the
  # supervised child, so an operator setting this up gets the actionable answer
  # in the same breath instead of a wake reporting it minutes later.
  fm_linear_load_config || die "$FM_LINEAR_CONFIG_ERROR"
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable"
  registration="$(fm_procevent_registry_dir "$STATE")/$SOURCE_ID.source"
  if [ -e "$registration" ] || [ -L "$registration" ]; then
    die "Linear intake is already armed (retire it first): $SOURCE_ID"
  fi
  pending=$(fm_procevent_pending "$STATE" | grep -c "/$SOURCE_ID\." || true)
  [ "$pending" -eq 0 ] \
    || die "a captured Linear pickup is still unacknowledged; handle it before re-arming: $SOURCE_ID"
  # Last, after every cheap local check, because it is the one step that costs a
  # network call. Both statuses the intake loop turns on are proved against every
  # mapped team here: a queue status no board has is a trigger that can never
  # fire, and an in-progress status a team lacks makes every pickup on that team
  # fail its claim and be picked up again. Arm is retryable, so refusing costs
  # one retry rather than leaving either loop running unattended.
  fm_linear_open_auth_header || die "cannot stage the Linear credential"
  if ! fm_linear_verify_statuses; then
    printf 'error: %s\n' "$FM_LINEAR_VERIFY_ERROR" >&2
    if [ -n "$FM_LINEAR_VERIFY_DETAIL" ]; then
      printf '%s\n' "$FM_LINEAR_VERIFY_DETAIL" >&2
    fi
    printf 'correct that setting in %s to match what these boards really call the status\n' \
      "$(fm_linear_config_path)" >&2
    exit 1
  fi
  "$SCRIPT_DIR/fm-procevent.sh" register linear "$SOURCE_ID" -- "$SCRIPT_DIR/fm-linear-poll.sh" || exit 1
  printf 'armed: %s\n' "$SOURCE_ID"
  printf 'watching Linear for %s work in the %s column; %s and %s both exist on every mapped team\n' \
    "$FM_LINEAR_FIELD" "$FM_LINEAR_QUEUE_STATUS" "$FM_LINEAR_QUEUE_STATUS" "$FM_LINEAR_STATE_IN_PROGRESS"
  printf 'starts on the watcher'"'"'s next cycle; or run: bin/fm-procevent.sh reconcile\n'
}

# End one captured pickup: acknowledge it, then re-arm only when the caller can
# say the Linear write-back took. The acknowledgement is unconditional because
# both outcomes are genuinely handled; the arming is not, because only one of
# them left the issue off the queue. Nothing here reaches Linear beyond what arm
# already does.
cmd_finish() {  # <result-file> --claimed | --failed <reason>
  local file=${1-} outcome=${2-} reason=${3-} sequence
  [ -n "$file" ] && [ -n "$outcome" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  case "$outcome" in
    --claimed)
      [ "$#" -eq 2 ] || die "--claimed takes no further argument" ;;
    --failed)
      [ "$#" -eq 3 ] && [ -n "$reason" ] \
        || die "--failed needs the concrete reason the Linear write-back did not take" ;;
    *)
      die "unknown pickup outcome: $outcome (expected --claimed or --failed <reason>)" ;;
  esac
  sequence=${file##*/}
  sequence=${sequence%.result}
  sequence=${sequence##*.}
  case "$sequence" in
    ''|*[!0-9]*) die "cannot read a sequence from the result file name: $file" ;;
  esac
  "$SCRIPT_DIR/fm-procevent.sh" handled "$SOURCE_ID" "$sequence" || exit 1
  if [ "$outcome" = --failed ]; then
    printf '%s: not re-armed\n' "$SOURCE_ID"
    printf 'Linear intake is now disarmed because a write-back did not take: %s\n' \
      "$(fm_linear_sanitize_line "$reason")"
    printf 'the issue is likely still assigned and still queued; fix that, then run: bin/fm-procevent-linear.sh arm\n'
    return 0
  fi
  cmd_arm
}

cmd_retire() {
  [ "$#" -eq 0 ] || usage
  "$SCRIPT_DIR/fm-procevent.sh" retire "$SOURCE_ID"
}

# Read one field of the result document's leading block. The read stops at the
# detail: marker, so the one free-text line the document carries can never forge
# a field, exactly as the Lavish and when adapters bound their own reads.
result_field() {  # <result-file> <field>
  awk -v field="$2" '
    $0 == "detail:" { exit }
    $0 ~ "^" field ": " { sub("^" field ": ", ""); print; exit }
  ' "$1"
}

cmd_classify() {
  local file=${1-} status
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(result_field "$file" status)
  case "$status" in
    issue|empty|config-error|auth-error|api-error|invalid) printf '%s\n' "$status" ;;
    *) printf 'unknown\n' ;;
  esac
}

# Print one field only after re-validating it against the same closed shape the
# poller held it to, so a handler reading a captured document gets the same
# guarantee whether or not that document was written by the current poller.
cmd_field() {
  local file=${1-} name=${2-} value
  [ -n "$file" ] && [ -n "$name" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  value=$(result_field "$file" "$name")
  [ -n "$value" ] || return 1
  case "$name" in
    identifier) fm_linear_identifier_valid "$value" || die "captured identifier is malformed" ;;
    issue_id)   fm_linear_issue_id_valid "$value" || die "captured issue id is malformed" ;;
    team_key)   fm_linear_team_key_valid "$value" || die "captured team key is malformed" ;;
    url)        fm_linear_url_valid "$value" || die "captured URL is malformed" ;;
    project)    [ "$value" = unmapped ] || fm_linear_project_name_valid "$value" \
                  || die "captured project name is malformed" ;;
    status|linear) ;;
    *) die "unknown result field: $name" ;;
  esac
  printf '%s\n' "$value"
}

# Every captured Linear result is terminal: see the header. Keeping a source
# armed across a captured pickup would re-report the same unclaimed issue, and
# keeping it armed across a credential failure is the silent forever-loop this
# integration must not have.
cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  return 0
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  finish)    shift; cmd_finish "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  source-id) shift; [ "$#" -eq 0 ] || usage; cmd_source_id ;;
  classify)  shift; cmd_classify "$@" ;;
  field)     shift; cmd_field "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
