#!/usr/bin/env bash
# A stateful fake Linear GraphQL workspace, used as the FM_LINEAR_GRAPHQL_CMD
# transport for the end-to-end evidence run. It reads a GraphQL request JSON on
# stdin and writes the HTTP status code on the first line followed by the JSON
# body - exactly the pair the real curl path produces.
#
# The board lives in $FM_BOARD (JSON). Mutations really mutate it, so the board
# file before/after a run is persisted product state a reviewer can diff.
set -u

req=$(cat)

# FM_FAKE_AUTH simulates a rejected personal API key, including a workspace that
# echoes the key back inside its own error message.
if [ -n "${FM_FAKE_AUTH:-}" ]; then
  printf '401\n'
  jq -n --arg k "${FM_FAKE_KEY:-}" \
    '{errors:[{message:("Authentication failed for key " + $k),extensions:{code:"AUTHENTICATION_ERROR"}}]}'
  exit 0
fi

query=$(printf '%s' "$req" | jq -r '.query')
vars=$(printf '%s' "$req" | jq -c '.variables // {}')

printf '%s\n' "--- request ---" >> "$FM_REQUEST_LOG"
printf '%s\n' "$query" >> "$FM_REQUEST_LOG"
printf 'variables: %s\n' "$vars" >> "$FM_REQUEST_LOG"

board=$FM_BOARD
ok() { printf '200\n'; printf '%s\n' "$1"; exit 0; }

case "$query" in
  *"users("*)
    v=$(printf '%s' "$vars" | jq -r '.v')
    printf '200\n'
    jq -n --arg v "$v" --slurpfile b "$board" \
      '{data:{users:{nodes:[$b[0].users[]|select(.email==$v or .displayName==$v or .name==$v)|{id:.id}]}}}'
    exit 0
    ;;
  *"workflowStates"*)
    if printf '%s' "$query" | grep -q 'in: \$teams'; then
      teams=$(printf '%s' "$vars" | jq -c '.teams')
      printf '200\n'
      jq -n --argjson t "$teams" --slurpfile b "$board" \
        '{data:{workflowStates:{nodes:[$b[0].states[]|select(.team as $k|$t|index($k))|{name:.name,team:{key:.team}}]}}}'
      exit 0
    fi
    team=$(printf '%s' "$vars" | jq -r '.team')
    printf '200\n'
    jq -n --arg t "$team" --slurpfile b "$board" \
      '{data:{workflowStates:{nodes:[$b[0].states[]|select(.team==$t)|{id:.id,name:.name,type:.type}]}}}'
    exit 0
    ;;
  *"issues(first: 250"*)
    # The queue poll: configured queue field == identity AND status name == queue status.
    u=$(printf '%s' "$vars" | jq -r '.u')
    s=$(printf '%s' "$vars" | jq -r '.s')
    printf '200\n'
    jq -n --arg u "$u" --arg s "$s" --slurpfile b "$board" '
      {data:{issues:{nodes:[
        $b[0].issues[]
        | select(.assigneeId == $u and .state == $s)
        | {id:.id, identifier:.identifier, url:.url, createdAt:.createdAt,
           team:{key:.team}, state:{name:.state}, actor:{id:.assigneeId}}
      ]}}}'
    exit 0
    ;;
  *"issues(first: 1"*)
    team=$(printf '%s' "$vars" | jq -r '.team')
    number=$(printf '%s' "$vars" | jq -r '.number')
    printf '200\n'
    jq -n --arg t "$team" --argjson n "$number" --slurpfile b "$board" '
      $b[0] as $B
      | {data:{issues:{nodes:[
          $B.issues[]
          | select(.team == $t and .number == $n)
          | . as $i
          | ([$B.states[] | select(.team == $i.team and .name == $i.state)][0]) as $s
          | {id:$i.id, identifier:$i.identifier, url:$i.url,
             state:{id:($s.id // ""), name:$i.state, type:($s.type // "unstarted")},
             team:{id:("team-"+$i.team), key:$i.team}}
        ]}}}'
    exit 0
    ;;
  *"issue(id: \$id)"*)
    id=$(printf '%s' "$vars" | jq -r '.id')
    printf '200\n'
    jq -n --arg id "$id" --slurpfile b "$board" '
      $b[0] as $B
      | ($B.issues[]|select(.id==$id)) as $i
      | ([$B.states[] | select(.team == $i.team and .name == $i.state)][0]) as $s
      | {data:{issue:{
          title:$i.title, description:$i.description,
          state:{name:$i.state, type:($s.type // "unstarted")},
          comments:{nodes:[$i.comments[]?]}}}}'
    exit 0
    ;;
  *"commentCreate"*)
    id=$(printf '%s' "$vars" | jq -r '.issueId')
    body=$(printf '%s' "$vars" | jq -r '.body')
    tmp=$(mktemp)
    jq --arg id "$id" --arg body "$body" '
      .issues |= map(if .id==$id then .comments += [{body:$body, createdAt:"2026-08-15T12:00:00Z", user:{displayName:"firstmate"}}] else . end)
    ' "$board" > "$tmp" && mv "$tmp" "$board"
    ok '{"data":{"commentCreate":{"success":true}}}'
    ;;
  *"issueUpdate"*"stateId"*)
    id=$(printf '%s' "$vars" | jq -r '.id')
    stateId=$(printf '%s' "$vars" | jq -r '.stateId')
    name=$(jq -r --arg s "$stateId" '[.states[]|select(.id==$s)][0].name' "$board")
    tmp=$(mktemp)
    jq --arg id "$id" --arg name "$name" '.issues |= map(if .id==$id then .state=$name else . end)' \
      "$board" > "$tmp" && mv "$tmp" "$board"
    ok '{"data":{"issueUpdate":{"success":true}}}'
    ;;
  *"issueUpdate"*)
    id=$(printf '%s' "$vars" | jq -r '.id')
    tmp=$(mktemp)
    jq --arg id "$id" '.issues |= map(if .id==$id then .assigneeId=null else . end)' \
      "$board" > "$tmp" && mv "$tmp" "$board"
    ok '{"data":{"issueUpdate":{"success":true}}}'
    ;;
esac

printf '200\n'
printf '{"errors":[{"message":"fake workspace: unrecognized document"}]}\n'
