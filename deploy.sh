#!/usr/bin/env bash
# ai-generated: 70% - the course's skeleton; Claude Code wrote the shadow phase and the gate loop from my plan, I chose the thresholds and the rules for no data
#
# deploy.sh - the Lab 6 release: the candidate into svcdesk-canary, a shadow phase (nginx mirror, Stretch 1), the
# weighted steps of deploy.config.yaml, and a gate on my Lab 3 SLO read from my own Prometheus.
#
# Built on the course's deploy-skeleton.sh. Everything above the section "The gate" is the skeleton's plumbing:
# arguments and environment (R-12, R-13), reading deploy.config.yaml (R-07, R-11), Caddy's admin API (R-06, R-14),
# a Prometheus query, the canary (R-14) and the change record (R-23, R-24), with my change type, risk, rollback
# plan and record prose filled in.
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed (a run without an outcome).
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on your stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
mapfile -t STEP_WEIGHTS < <(yq '.lab6_deploy.steps[].weight' "$CONFIG_FILE")
mapfile -t step_durations < <(yq '.lab6_deploy.steps[].min_duration' "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.steps is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# My decisions about this change, the same for every run (BLAST-RADIUS.md, "Change classification", defends them).
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                         # low | medium | high
ROLLBACK_PLAN="Caddy weights back to 100/0/0 through the admin API in one call; svcdesk-stable keeps running at full capacity throughout, so a rollback needs no restart and no redeploy"

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
}

# record_body: the prose below the front matter, read by the lecturer (R-27): the same reasoning for every run,
# then what this run saw.
record_body() {
  cat <<'EOF'
# Change record

## Why this change type

A standard change. The procedure is the same every time and runs with nobody at the keyboard: the candidate is put
into `svcdesk-canary` at weight 0, it first gets only a mirrored copy of the live searches (the shadow, whose answers
nobody sees), then 10 % and 50 % of the users, and every step is judged against my Lab 3 SLO turned into burn-rate
thresholds (5 % failed searches, 10 % searches slower than 0.3 s) by the gate in `deploy.sh`. The pre-authorisation
is for this procedure, not for a particular candidate: it is low risk because the stable build keeps running at full
capacity during the whole change and a rollback is one admin call, and it is well understood because the four
practice runs under `changes/` (and the sixteen practice seeds) rolled back every bad candidate while the honest one
was promoted. It stops being standard - and becomes a normal change, assessed and authorised each time - as soon as
anything outside this procedure changes: a new dependency or a schema change that a rollback of the weights does not
undo, a plan with a first step above 20 %, thresholds above the ones in `deploy.config.yaml`, or a gate change that
has not yet been through the practice runs. An emergency change (a fix that must go out now) would skip the shadow
and the dwell times; I would then give up the evidence the gate collects, and a person would watch the release.

## Risk and what bounds it

What can reach users: the candidate's own failures while it holds user traffic. The shadow phase shows the candidate
only mirrored copies, so a candidate that fails at 30 % or more, answers 1.2 s late, or stops answering is normally
caught before any user reaches it, at a blast radius of 0. If the shadow missed it, the first user step is 10 %:
with `failures ~ c + R x w x q x D`, R = 40/s, w = 0.10, q at most 1 (a hang), c = 10 and D about 15 s, that is about
10 + 40 x 0.1 x 1 x 15 = 70 failed searches at most, under the ceiling of 150. What stops it: a step fails at 10 bad
searches with a share above the threshold; no data, or a canary that receives less than half of the searches its
weight predicts, is a failure, never a pass; the script's own deadline (`timeout`) rolls back. What the gate cannot
see: a defect that does not show in a search's status or latency (a wrong answer with 200), and anything that only
appears after more traffic than one release sends.
EOF
  printf '\n## This run\n\n'
  printf -- '- candidate `%s`; outcome **%s**\n' "$CANDIDATE" "${RUN_OUTCOME:-?}"
  printf -- '- thresholds: 5xx share > %s or share slower than %s s > %s, with at least %s bad searches\n' \
    "$AVAIL_T" "$LATENCY_THRESHOLD_S" "$LAT_T" "$MIN_BAD"
  local line
  for line in "${GATE_NOTES[@]}"; do
    printf -- '- %s\n' "$line"
  done
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

on_exit() {
  local rc=$?
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
  fi
}
trap on_exit EXIT

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"

# =====================================================================================================================
# The gate
# =====================================================================================================================
# The plan: (1) the candidate into svcdesk-canary at weight 0; (2) the shadow - every user search goes through nginx
# to the stable build and a copy goes to the candidate (weights 0 0 100), until the candidate has answered
# shadow.min_requests copies within the thresholds and kept receiving them; (3) the weighted steps of
# deploy.config.yaml; (4) promote (0 100 0) or roll back (100 0 0), each in one admin call, never through 0 0 0.
#
# One look, every gate.interval: four numbers read from MY Prometheus at one instant `at`, two seconds in the past,
# so that a count and its 5xx or its le bucket come from the same scrape (trap 4):
#   - over the phase so far (never longer than the phase; looks earlier than 6 s into it are skipped, a shorter
#     range holds one scrape at most): the canary's searches, its 5xx
#     and its searches within the latency threshold -> the two bad shares;
#   - over the last 10 s: the canary's searches and the stable track's searches -> is the canary still receiving
#     what its weight predicts? A hung candidate is never observed again after its onset, so to this gate it looks
#     like a canary whose searches stop arriving - and that is a failure, as is a look with no data at all.
# A phase fails on MIN_BAD bad searches AND a share above the threshold (the honest candidate inherits kb-index's
# 0.2 % failures, so the first 5xx is not a verdict: RELEASE-SPEC.md section 8, trap 5).

AVAIL_T=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")   # 5 x 0.01 = 0.05
LAT_T=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")               # 10 x 0.01 = 0.10
MIN_BAD=10            # bad searches a share needs before it may fail a phase (not a threshold: the count behind one)
FLOW_MIN=0.5          # a canary that receives less than half the searches its weight predicts has stopped answering
FLOW_WINDOW=10        # seconds; two scrapes at least (a [5s] range holds one sample and returns nothing)
FLOW_AFTER=15         # seconds into a phase before the flow is judged (the window then lies inside the phase)
LOOK_LAG=2            # seconds: every look is evaluated this far in the past, so its scrape is complete
ROLLBACK_RESERVE=15   # seconds before the deadline at which the gate stops waiting and rolls back
SHADOW_MIN=$(yq '.lab6_deploy.shadow.min_requests // 0' "$CONFIG_FILE")
[[ $SHADOW_MIN =~ ^[0-9]+$ ]] || die "$CONFIG_FILE: shadow.min_requests is not a whole number"

# The latency bucket as Prometheus stores it: 0.3 -> "0.3", 1 -> "1.0" (RELEASE-SPEC.md section 2).
LE=$(awk -v t="$LATENCY_THRESHOLD_S" 'BEGIN { s = sprintf("%.10g", t); if (s !~ /\./) s = s ".0"; print s }')
SEL='job="svcdesk", http_route="/kb/search"'
GATE_NOTES=()
RUN_OUTCOME=

# one_number <query> <at>: prom_query, with "no data" read as 0 (only for counts where 0 is the truth: every query
# below is a sum of increases). Prints the number; returns 1 when Prometheus did not answer.
one_number() {
  local v rc=0
  v=$(prom_query "$1" "$2") || rc=$?
  case $rc in
    0) printf '%s\n' "$v" ;;
    2) printf '0\n' ;;
    *) return 1 ;;
  esac
}

# look <phase start, unix s> <expected canary share of the searches, 0..1>: one look of the gate. Sets LOOK_N,
# LOOK_5XX, LOOK_SLOW, LOOK_FLOW (canary / expected over the last FLOW_WINDOW s, -1 before it is judged), LOOK_AGE.
# Returns 1 when Prometheus did not answer.
look() {
  local start=$1 expect=$2 at age w fast c_recent s_recent expected
  at=$(( $(now_s) - LOOK_LAG ))
  age=$(( at - start ))
  w=$age                     # over the phase so far, never reaching back into the phase before
  LOOK_AGE=$age
  LOOK_N=$(one_number "sum(increase(http_server_request_duration_seconds_count{$SEL, track=\"canary\"}[${w}s]))" "$at") || return 1
  LOOK_5XX=$(one_number "sum(increase(http_server_request_duration_seconds_count{$SEL, track=\"canary\", http_response_status_code=~\"5..\"}[${w}s])) or vector(0)" "$at") || return 1
  fast=$(one_number "sum(increase(http_server_request_duration_seconds_bucket{$SEL, track=\"canary\", le=\"$LE\"}[${w}s])) or vector(0)" "$at") || return 1
  LOOK_SLOW=$(calc "$LOOK_N - $fast"); check "$LOOK_SLOW < 0" && LOOK_SLOW=0
  LOOK_FLOW=-1
  if (( age >= FLOW_AFTER )); then
    c_recent=$(one_number "sum(increase(http_server_request_duration_seconds_count{$SEL, track=\"canary\"}[${FLOW_WINDOW}s]))" "$at") || return 1
    s_recent=$(one_number "sum(increase(http_server_request_duration_seconds_count{$SEL, track=\"stable\"}[${FLOW_WINDOW}s]))" "$at") || return 1
    # Expected canary searches: in the shadow the canary gets a copy of every stable search (expect = 1, against
    # the stable track alone); at weight w it gets w of all the searches both tracks counted.
    if check "$expect >= 1"; then expected=$s_recent; else expected=$(calc "($s_recent + $c_recent) * $expect"); fi
    if check "$expected < 1"; then
      LOOK_FLOW=0          # no searches at all on either track: no data, which is never a pass
    else
      LOOK_FLOW=$(calc "$c_recent / $expected")
    fi
  fi
}

num() { awk -v x="$1" 'BEGIN { printf "%.0f", x }'; }      # counts from increase() are extrapolated: 37.3 -> 37
share() { if check "$2 > 0"; then calc "$1 / $2"; else echo 0; fi; }
pct() { awk -v x="$1" 'BEGIN { printf "%.1f %%", 100 * x }'; }

# judge_phase <name> <expected share> <min duration s> <min requests>: look every interval until the phase fails
# (prints the reason, returns 1) or passes (returns 0).
PHASE_REASON=
judge_phase() {
  local name=$1 expect=$2 min_s=$3 min_n=$4 start errors=0 looks=0 a5 asl
  start=$(now_s)
  while :; do
    sleep "$INTERVAL_S"
    if check "$(time_left_s) < $ROLLBACK_RESERVE"; then
      PHASE_REASON="$name: the deadline of ${TIMEOUT_S}s came before the phase passed"; return 1
    fi
    if ! look "$start" "$expect"; then
      errors=$(( errors + 1 ))
      log "$name: Prometheus did not answer ($errors in a row)"
      (( errors < 3 )) && continue
      PHASE_REASON="$name: Prometheus did not answer three looks in a row - no data is not a pass"; return 1
    fi
    (( LOOK_AGE < 6 )) && continue
    errors=0; looks=$(( looks + 1 ))
    (( looks == 1 )) && record_action read-only "read the canary's searches, 5xx and le=$LE bucket from Prometheus every ${INTERVAL_S}s ($name)"
    a5=$(share "$LOOK_5XX" "$LOOK_N"); asl=$(share "$LOOK_SLOW" "$LOOK_N")
    log "$name t=${LOOK_AGE}s: canary $(num "$LOOK_N") searches, 5xx $(num "$LOOK_5XX") ($(pct "$a5")), slower than ${LE}s $(num "$LOOK_SLOW") ($(pct "$asl")), flow $LOOK_FLOW"
    if check "$LOOK_5XX >= $MIN_BAD && $a5 > $AVAIL_T"; then
      PHASE_REASON="availability: $(num "$LOOK_5XX") of $(num "$LOOK_N") canary searches failed ($(pct "$a5")) against a $(pct "$AVAIL_T") threshold ($name)"; return 1
    fi
    if check "$LOOK_SLOW >= $MIN_BAD && $asl > $LAT_T"; then
      PHASE_REASON="latency: $(num "$LOOK_SLOW") of $(num "$LOOK_N") canary searches slower than ${LE}s ($(pct "$asl")) against a $(pct "$LAT_T") threshold ($name)"; return 1
    fi
    if check "$LOOK_FLOW >= 0 && $LOOK_FLOW < $FLOW_MIN"; then
      PHASE_REASON="flow: the canary received $(pct "$LOOK_FLOW") of the searches its share predicts over the last ${FLOW_WINDOW}s - it stopped answering ($name)"; return 1
    fi
    if (( LOOK_AGE >= min_s )) && check "$LOOK_N >= $min_n && $LOOK_FLOW >= $FLOW_MIN"; then
      PHASE_REASON="$name passed: $(num "$LOOK_N") canary searches, 5xx $(pct "$a5"), slow $(pct "$asl"), flow $(pct "$LOOK_FLOW")"
      return 0
    fi
  done
}

roll_back() {
  local why=$1
  log "ROLL BACK: $why"
  set_weights 100 0 0 || set_weights 100 0 0 || die "could not roll back the weights"
  record_action closed-loop "set weights 100/0/0 (roll back): $why"
  GATE_NOTES+=("rolled back: $why")
  RUN_OUTCOME=rolled-back
  finish rolled-back "$why"
}

if [[ $RELEASE_STRATEGY != canary ]]; then
  # Stretch 2 is not attempted: a flag run is refused with a rollback, the stable build serving everything.
  set_weights 100 0 0 || die "could not set the weights"
  record_action closed-loop "set weights 100/0/0: strategy $RELEASE_STRATEGY is not implemented"
  GATE_NOTES+=("strategy $RELEASE_STRATEGY is not implemented")
  RUN_OUTCOME=rolled-back
  finish rolled-back "strategy $RELEASE_STRATEGY is not implemented by this deploy.sh"
fi

# (1) The candidate, at weight 0.
if [[ $(get_weights) != "100 0 0" ]]; then
  set_weights 100 0 0 || die "could not set the starting weights"
  record_action closed-loop "set weights 100/0/0 before the release"
fi
start_canary "$CANDIDATE" || roll_back "the candidate did not start or did not answer /health within 30 s"
record_action closed-loop "start svcdesk-canary with the candidate at weight 0"

# (2) The shadow (Stretch 1, R-29).
if (( SHADOW_MIN > 0 )); then
  set_weights 0 0 100 || roll_back "could not switch the shadow on"
  record_action closed-loop "set weights 0/0/100: users served by svcdesk-stable through nginx, a copy of every search mirrored to the candidate"
  if judge_phase "shadow" 1 "$FLOW_AFTER" "$SHADOW_MIN"; then
    log "$PHASE_REASON"; GATE_NOTES+=("$PHASE_REASON")
    record_action closed-loop "pass the shadow: $PHASE_REASON"
  else
    roll_back "$PHASE_REASON"
  fi
fi

# (3) The weighted steps.
for i in "${!STEP_WEIGHTS[@]}"; do
  w=${STEP_WEIGHTS[$i]}
  set_weights $(( 100 - w )) "$w" 0 || roll_back "could not set weights $(( 100 - w ))/$w/0"
  record_action closed-loop "set weights $(( 100 - w ))/$w/0 (step $(( i + 1 )) of ${#STEP_WEIGHTS[@]})"
  if judge_phase "step $(( i + 1 )) at ${w} %" "$(calc "$w / 100")" "${STEP_MIN_S[$i]}" "$MIN_REQUESTS"; then
    log "$PHASE_REASON"; GATE_NOTES+=("$PHASE_REASON")
    record_action closed-loop "pass step $(( i + 1 )): $PHASE_REASON"
  else
    roll_back "$PHASE_REASON"
  fi
done

# (4) Every step passed: promote.
set_weights 0 100 0 || roll_back "could not promote: Caddy refused weights 0/100/0"
record_action closed-loop "set weights 0/100/0 (promote): the candidate serves every request"
RUN_OUTCOME=promoted
finish promoted "every phase passed - $(IFS=';'; echo "${GATE_NOTES[*]}")"
