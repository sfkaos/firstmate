#!/usr/bin/env bash
# Does the trigger follow a renamed queue column? The intent asks the match to be
# on Linear's `unstarted` status TYPE so a rename cannot silently break it. This
# drives the real poller against a board whose queue column was renamed after arming.
set -u
EV=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${FM_REPO:?}
S=$EV/sandbox-rename; rm -rf "$S"; mkdir -p "$S/home/state" "$S/home/config" "$S/tmp"
export FM_BOARD=$S/board.json FM_REQUEST_LOG=$S/requests.log TMPDIR=$S/tmp
export FM_LINEAR_GRAPHQL_CMD=$EV/fake-linear-server.sh
: > "$FM_REQUEST_LOG"
cat > "$S/home/config/linear.env" <<CFG
LINEAR_API_KEY=lin_api_TESTSECRET_do_not_leak
LINEAR_AGENT_IDENTITY=firstmate@example.com
LINEAR_TEAM_MAP=CEE=ceel-application
LINEAR_POLL_INTERVAL=1
CFG
# A board where the team renamed its queue column "Todo" -> "Up next".
# The column is still the same unstarted-type queue column, first in the workflow.
jq '.states = [{id:"cee-upnext",team:"CEE",name:"Up next",type:"unstarted"},
               {id:"cee-shaping",team:"CEE",name:"Shaping",type:"unstarted"},
               {id:"cee-inprogress",team:"CEE",name:"In Progress",type:"started"}]
  | .issues = [{id:"dddddddd-4444-4444-8444-dddddddddddd",identifier:"CEE-42",team:"CEE",number:42,
       url:"https://linear.app/acme/issue/CEE-42",createdAt:"2026-08-15T08:00:00Z",
       state:"Up next",assigneeId:"11111111-2222-3333-4444-555555555555",
       title:"Queued work, in the renamed queue column",description:"",comments:[]}]' \
  "$EV/board-seed.json" > "$FM_BOARD"
echo "--- the board: CEE-42 is assigned to firstmate and sits in the team's queue column ---"
jq -r '.issues[] | "  \(.identifier)  status=\"\(.state)\"  (type=unstarted, the first column)  assignee=firstmate"' "$FM_BOARD"
echo
echo '$ bin/fm-linear-poll.sh --once     # config still says LINEAR_QUEUE_STATUS=Todo'
( cd "$ROOT" && FM_HOME="$S/home" bin/fm-linear-poll.sh --once 2>&1 ); echo "[exit $?]"
echo
echo '$ bin/fm-procevent-linear.sh arm   # the arm-time check is what catches the rename'
( cd "$ROOT" && FM_HOME="$S/home" bin/fm-procevent-linear.sh arm 2>&1 ); echo "[exit $?]"
rm -rf "$S"
