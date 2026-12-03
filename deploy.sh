#!/usr/bin/env bash
# ai-generated: 70% - the plumbing is the course's skeleton; Claude Code (Opus 5.5) wrote the gate, the record values and the record prose, from RELEASE-SPEC.md and my Lab 3 SLO
#
# deploy-skeleton.sh - the plumbing of a Lab 6 deploy.sh, and NO gate.
#
# Copy it to deploy.sh at your repository root (chmod +x deploy.sh), then write the section marked
# "The gate". Everything above that marker is helpers: arguments and environment (R-12, R-13), reading
# deploy.config.yaml (R-07, R-11), Caddy's admin API (R-06, R-14), a Prometheus query, the canary (R-14) and the
# change record (R-23, R-24). Unchanged, the script rolls back every candidate: that is a constant strategy, and
# it fails L6-CORE-3.03 on the honest candidate.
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
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                         # low | medium | high
ROLLBACK_PLAN="weights back to 100/0 in one admin-API call (never through 0/0); svcdesk-stable 2.0.0 keeps running and serving throughout, the candidate container is left at weight 0"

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

# record_body: the prose below the front matter, read by the lecturer (R-27). Write yours: it is the same reasoning
# for every run, and you may add what this run saw (the variables of the script are in scope).
record_body() {
  cat <<EOF
# Change record

Release of \`$CANDIDATE\` next to \`$STABLE_IMAGE\`, strategy $RELEASE_STRATEGY. Canary runs: a shadow
phase first (nginx mirrors every user search to the candidate and throws its answers away, at least
${SHADOW_MIN_REQUESTS:-0} mirrored searches), then weights ${STEP_WEIGHTS[*]} % for at least ${STEP_MIN_S[*]} s. Flag runs: the
candidate in place dark (flag off), then the flag ${FLAG_PERCENTS[*]} % for at least ${FLAG_MIN_S[*]} s. Thresholds
$(pct "$AVAIL_THRESHOLD") % 5xx and $(pct "$LAT_THRESHOLD") % slower than ${LATENCY_THRESHOLD_S} s (burn rates $AVAILABILITY_MAX_BURN and $LATENCY_MAX_BURN of my
Lab 3 SLO), deadline ${TIMEOUT_S} s.

## Why this change type

A **standard** change: pre-authorised, because the procedure - not the candidate - is what was assessed. Every
run follows the same script and the same deploy.config.yaml, reviewed in git; the candidate is a course-built
image with the same interface and configuration as 2.0.0 (the config-only diff of release/compose.yml), so
nothing but the image reference changes. The risk is bounded before the run starts: at most 10 % of users meet
the candidate until it has passed 150 searches against my SLO thresholds, and the rollback is one admin-API call
to a stable build that never stops. The evidence is the four practice runs under changes/: three bad candidates
rolled back and the honest one promoted, each blast radius well under the ceiling of 150.

It would become a **normal** change - assessed and authorised each time - if the candidate changed anything the
gate cannot see: its configuration, the schema, kb-index, or a behaviour my two SLIs do not measure (wrong
search results answered fast with 200). An **emergency** change would use the same script, perhaps with a
shorter first step, rather than bypass it: the regular process is fast enough (about 80 s to promote).

## Risk and what bounds it

What users can meet: the candidate's errors, its slow answers, or searches it never answers (a hang). In a
canary run the shadow meets them first, with w = 0 for users: a bad candidate is normally rolled back there
with no user failure at all. If the shadow missed it, the bound is failures ~ c + R x w x q x D with R = 40/s
and w = 0.10 at the first step (the same in a flag run at 10 %): an errors or slow
candidate is caught after c = $MIN_BAD bad searches and about D = 10-15 s of reaction (scrape, look, admin call),
at most 5 + 40 x 0.1 x 0.6 x 15 = 41 failures; a hang is seen only as the canary's searches stopping
(the no-data check over ${HANG_WINDOW_S} s), at most about 40 x 0.1 x 1 x 20 = 80. Empty data never passes a step,
and the deadline rolls back whatever has not passed. Unbounded: what the SLIs cannot see - a wrong answer
with status 200 inside the threshold.
EOF
  # ITSM-44: the flag switches of this change, each with its expiry (also posted to the incident channel).
  if (( ${#FLAG_SWITCHES[@]} > 0 )); then
    printf '\n## Flag switches (ITSM-44)\n\nEvery switch of the production flag in this run, under this change record; the flag expires on\n%s and must be removed from flagd and the code by then.\n\n' "$FLAG_EXPIRES"
    printf -- '- %s\n' "${FLAG_SWITCHES[@]}"
  fi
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
# A release is a list of phases, each judged the same way:
#   canary strategy:  [shadow: weights 0/0/100, nginx mirrors every search to the candidate, users get 2.0.0]
#                     then every step of `steps`: weights (100-w)/w/0
#   flag strategy:    the candidate in place dark (flag 0 %, weights 0/100/0: every search takes 2.0.0's path), then
#                     every step of `flag.steps`: the flag on for p % of searches
#
# What it reads. My Lab 3 SLIs (slo.md) with track="canary" (and feature_flag_variant="on" in a flag run), and a
# window that is the phase itself rather than [5m] (trap 4): at every look the script reads the canary's raw
# counters - all /kb/search searches, the 5xx ones, the ones within the latency threshold (le bucket) - and
# subtracts what they were when the phase began. Raw counters, not increase(): no extrapolation, and every number of
# one look is evaluated at the same instant, a second in the past, so a count and its 5xx or le bucket come from the
# same scrape.
#
# When a phase fails (closed-loop rollback):
#   availability: at least MIN_BAD 5xx searches AND a 5xx share above max_burn_rate x (1 - objective);
#   latency:      at least MIN_BAD searches slower than threshold_seconds AND their share above its threshold;
#   no data:      the canary's share of the observed searches, over the last HANG_WINDOW_S seconds, falls below
#                 HANG_SHARE_FACTOR of the share the phase predicts while at least HANG_MIN_SERVICE searches were
#                 observed - a canary that stopped being observed (the hang: held searches are never observed);
#   deadline:     less than RESERVE_S left of lab6_deploy.timeout.
# When a phase passes: its min_duration is over, it has seen min_requests canary searches, both shares are within
# their thresholds and the no-data check has not fired. After the last phase passes: promote.
# Empty data never passes anything: a phase passes only on min_requests counted searches, and min_requests (150) is
# more than the 120 searches a hang ever answers.
#
# MIN_BAD, HANG_*, SHADOW_MIN_S and RESERVE_S are noise guards and plumbing, not thresholds: the thresholds are the
# burn rates of deploy.config.yaml (R-11). MIN_BAD = 5: with my floor (0.29-0.38 % 5xx, ~0 % slower than 0.15 s) the
# honest canary reaches 5 bad searches AND a 10 % share at a look with negligible probability, while a 30 % candidate
# is caught at the first or second look (RELEASE-SPEC.md section 8: 76 % at 20 searches, 99.7 % at 40).
MIN_BAD=5
HANG_WINDOW_S=10
HANG_MIN_SERVICE=100
HANG_SHARE_FACTOR=0.25
SHADOW_MIN_S=15
RESERVE_S=8
LOOK_LAG_S=1

AVAIL_THRESHOLD=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
LAT_THRESHOLD=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
# The le label as Prometheus 3 stores it: 0.15 -> "0.15", 1 -> "1.0" (RELEASE-SPEC.md section 2).
LE=$(awk -v t="$LATENCY_THRESHOLD_S" 'BEGIN { s = sprintf("%.10g", t); if (s !~ /[.e]/) s = s ".0"; print s }')
pct() { calc "100 * $1"; }
log "gate: availability fails above $(pct "$AVAIL_THRESHOLD") % 5xx (burn $AVAILABILITY_MAX_BURN x $(pct "1 - $AVAILABILITY_OBJECTIVE") %)," \
    "latency above $(pct "$LAT_THRESHOLD") % slower than ${LATENCY_THRESHOLD_S}s (burn $LATENCY_MAX_BURN x $(pct "1 - $LATENCY_OBJECTIVE") %, le=\"$LE\")," \
    "each only with at least $MIN_BAD bad searches"

# Stretch 1 and 2 configuration (null or absent = off).
SHADOW_MIN_REQUESTS=$(yq '.lab6_deploy.shadow.min_requests // ""' "$CONFIG_FILE")
FLAG_NAME=$(yq '.lab6_deploy.flag.name // ""' "$CONFIG_FILE")
mapfile -t FLAG_PERCENTS < <(yq '.lab6_deploy.flag.steps[].percent' "$CONFIG_FILE" 2>/dev/null || true)
mapfile -t flag_durations < <(yq '.lab6_deploy.flag.steps[].min_duration' "$CONFIG_FILE" 2>/dev/null || true)
FLAG_MIN_S=()
for d in "${flag_durations[@]}"; do FLAG_MIN_S+=("$(dur_seconds "$d")"); done
# ITSM-44 (Lab 4 postmortem): every production flag switch carries a change record and an expiry, and is posted to
# the incident channel. The expiry is the date by which the flag must be removed from the code and from flagd
# (a release flag is inventory with a carrying cost: Hodgson); lab6_deploy.flag.expiry, 14 days when absent.
FLAG_EXPIRY=$(yq '.lab6_deploy.flag.expiry // "14d"' "$CONFIG_FILE")
FLAG_EXPIRES=$(date -u -d "@$(( STARTED_S + $(dur_seconds "$FLAG_EXPIRY") ))" +%Y-%m-%dT%H:%M:%SZ)
CHANGE_ID="CHG-${STARTED//[-:]/}"
# The incident channel: INCIDENT_CHANNEL_WEBHOOK (a Slack-compatible incoming webhook) when set; the post never
# blocks or fails a release. Always also logged with the [incident-channel] prefix, which run.log keeps.
INCIDENT_CHANNEL_WEBHOOK=${INCIDENT_CHANNEL_WEBHOOK:-}
FLAG_SWITCHES=()
# The upstreams of the Caddyfile: 2 (stable, canary) or 3 (stable, canary, shadow).
NUP=$(grep -oE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" | awk '{ print NF - 1 }')
# weights <stable> <canary> [<shadow>]: one weight per upstream, the shadow at 0 unless given.
weights() {
  if (( NUP == 3 )); then echo "$1 $2 ${3:-0}"; else echo "$1 $2"; fi
}

if [[ $RELEASE_STRATEGY == flag ]]; then
  [[ -n $FLAG_NAME && ${#FLAG_PERCENTS[@]} -gt 0 ]] || die "RELEASE_STRATEGY=flag, but $CONFIG_FILE declares no flag: {name, steps}"
  SEL="job=\"svcdesk\", track=\"canary\", http_route=\"/kb/search\", feature_flag_variant=\"on\""
else
  SEL='job="svcdesk", track="canary", http_route="/kb/search"'
fi
Q_ALL="sum(http_server_request_duration_seconds_count{$SEL}) or vector(0)"
Q_5XX="sum(http_server_request_duration_seconds_count{$SEL, http_response_status_code=~\"5..\"}) or vector(0)"
Q_FAST="sum(http_server_request_duration_seconds_bucket{$SEL, le=\"$LE\"}) or vector(0)"
Q_SERVICE='sum(http_server_request_duration_seconds_count{job="svcdesk", http_route="/kb/search"}) or vector(0)'

# q0 <PromQL> <time>: a number, 0 for no data (the queries above already say `or vector(0)` where they mean 0).
q0() {
  local v rc=0
  v=$(prom_query "$1" "$2") || rc=$?
  case $rc in
    0) printf '%s\n' "$v" ;;
    2) echo 0 ;;
    *) return 1 ;;
  esac
}

# sample: one look - the four counters at one instant. Sets S_AT S_ALL S_5XX S_FAST S_SVC; fails if Prometheus did.
sample() {
  S_AT=$(( $(now_s) - LOOK_LAG_S ))
  S_ALL=$(q0 "$Q_ALL" "$S_AT") && S_5XX=$(q0 "$Q_5XX" "$S_AT") && S_FAST=$(q0 "$Q_FAST" "$S_AT") \
    && S_SVC=$(q0 "$Q_SERVICE" "$S_AT")
}

# delta <now> <then>: a counter's increase; a reset (the value fell) counts from 0.
delta() { awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = a; printf "%.10g\n", d }'; }

# track_version <track>: the version label of svcdesk_build_info on a track ("" if none yet).
track_version() {
  curl -sS --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" \
    --data-urlencode "query=svcdesk_build_info{job=\"svcdesk\", track=\"$1\"}" 2>/dev/null \
    | jq -r '.data.result[0].metric.version // empty' 2>/dev/null || true
}

# retry <command...>: up to 5 tries (a rollback must not give up after one refusal).
retry() {
  local i
  for i in 1 2 3 4 5; do
    if "$@"; then return 0; fi
    log "$*: try $i failed"
    sleep 1
  done
  return 1
}

# --- Stretch 2: the flag ---------------------------------------------------------------------------------------------
# set_flag_percent: the course's helper (stretch/flagd/set-flag.sh). The chmod matters: flagd runs as 65532 and stops
# watching for good after one file it cannot read; and it reloads only a file newer than the last.
set_flag_percent() {
  local p=$1 f
  [[ $p =~ ^[0-9]+$ ]] && (( p <= 100 )) || die "set_flag_percent: '$p' is not a whole number from 0 to 100"
  f=$(mktemp)
  jq -n --arg name "$FLAG_NAME" --argjson p "$p" '{flags: {($name): {state: "ENABLED", variants: {on: true, off: false},
    defaultVariant: "off", targeting: {fractional: [["on", $p], ["off", (100 - $p)]]}}}}' >"$f"
  chmod 644 "$f"
  if ! docker compose cp "$f" flagd:/etc/flagd/flags.json >/dev/null 2>&1; then
    rm -f "$f"
    log "set_flag_percent $p: docker compose cp into flagd failed"
    return 1
  fi
  rm -f "$f"
  log "flag $FLAG_NAME on for $p % of searches"
}

# flag_value: what flagd answers for one evaluation now (true / false / "" when it does not answer).
flag_value() {
  stack_curl -sS --max-time 2 -X POST -H 'Content-Type: application/json' \
    -d '{"context": {"targetingKey": "deploy-sh-check"}}' \
    "http://flagd:8016/ofrep/v1/evaluate/flags/$FLAG_NAME" 2>/dev/null \
    | jq -r 'if (.value | type) == "boolean" then (.value | tostring) else empty end' 2>/dev/null || true
}

# post_incident_channel <text>: ITSM-44's automatic post of a flag change.
post_incident_channel() {
  local text=$1
  log "[incident-channel] $text"
  if [[ -n $INCIDENT_CHANNEL_WEBHOOK ]]; then
    curl -sS --max-time 3 -o /dev/null -H 'Content-Type: application/json' \
      -d "$(jq -n --arg t "$text" '{text: $t}')" "$INCIDENT_CHANNEL_WEBHOOK" 2>/dev/null \
      || log "[incident-channel] the webhook did not answer; the change record still holds the switch"
  fi
}

# flag_to <percent>: set the flag and, for 0 and 100, wait (at most 10 s) until flagd answers accordingly. Every
# switch is listed in the change record with its expiry and posted to the incident channel (ITSM-44).
flag_to() {
  local p=$1 want i
  set_flag_percent "$p" || return 1
  FLAG_SWITCHES+=("$(now_utc) $FLAG_NAME -> $p % on (change $CHANGE_ID, flag expires $FLAG_EXPIRES)")
  post_incident_channel "flag $FLAG_NAME set to $p % on for $CANDIDATE - change $CHANGE_ID, flag expires $FLAG_EXPIRES"
  case $p in 0) want=false ;; 100) want=true ;; *) sleep 2; return 0 ;; esac
  for i in $(seq 1 10); do
    [[ $(flag_value) == "$want" ]] && return 0
    sleep 1
  done
  log "flag_to $p: flagd still does not answer $want"
  return 1
}

rollback() {
  local reason=$1
  log "ROLL BACK: $reason"
  if [[ $RELEASE_STRATEGY == flag ]]; then
    retry flag_to 0 || die "could not turn the flag off"
    record_action closed-loop "flag $FLAG_NAME to 0 % (roll back, expires $FLAG_EXPIRES): $reason"
  else
    retry set_weights $(weights 100 0) || die "could not set the weights back to 100/0"
    record_action closed-loop "set weights $(weights 100 0 | tr ' ' /) (roll back): $reason"
  fi
  finish rolled-back "$reason"
}

promote() {
  local reason=$1
  if [[ $RELEASE_STRATEGY == flag ]]; then
    retry flag_to 100 || rollback "promotion failed: flagd did not take the flag at 100 %"
    record_action closed-loop "flag $FLAG_NAME to 100 % (promote; remove the flag by $FLAG_EXPIRES): $reason"
  else
    retry set_weights $(weights 0 100) || rollback "promotion failed: Caddy did not take weights 0/100"
    record_action closed-loop "set weights $(weights 0 100 | tr ' ' /) (promote): $reason"
  fi
  finish promoted "$reason"
}

# --- 0. Nobody may see the candidate before the gate does --------------------------------------------------------------
current=$(get_weights) || die "could not read Caddy's weights"
record_action read-only "read Caddy's weights before the change: $current"
if [[ $RELEASE_STRATEGY == flag ]]; then
  # The stack starts with the flag on for everyone (the Core runs are canary runs): off first, then the candidate.
  retry flag_to 0 || die "could not turn the flag off before the change"
  record_action closed-loop "flag $FLAG_NAME to 0 % before the candidate starts (dark; expires $FLAG_EXPIRES)"
fi
if [[ $current != "$(weights 100 0)" ]]; then
  retry set_weights $(weights 100 0) || die "could not put the canary at weight 0 before the change"
  record_action closed-loop "set weights $(weights 100 0 | tr ' ' /) before replacing the canary (they were $current)"
fi

# --- 1. The candidate into svcdesk-canary, at weight 0 --------------------------------------------------------------
if ! start_canary "$CANDIDATE"; then
  record_action closed-loop "start svcdesk-canary with the candidate at weight 0 (failed)"
  rollback "the candidate did not start or did not answer /health within 30 s"
fi
record_action closed-loop "start svcdesk-canary with the candidate at weight 0"

# Wait (at most 15 s) until Prometheus scrapes the new container - its build differs from the stable one - so that
# a phase's starting counters are the candidate's and not those of the container it replaced.
stable_v=$(track_version stable)
for _ in $(seq 1 15); do
  canary_v=$(track_version canary)
  if [[ -n $canary_v && $canary_v != "$stable_v" ]]; then break; fi
  sleep 1
done
log "Prometheus: stable track ${stable_v:-?}, canary track ${canary_v:-?}"
record_action read-only "read svcdesk_build_info of both tracks from Prometheus (stable ${stable_v:-unknown}, canary ${canary_v:-unknown})"

# --- 2. The phases ---------------------------------------------------------------------------------------------------
# Each phase: a label, how it is entered (apply_phase), its minimum duration and requests, and the share of all
# observed /kb/search searches the canary's counted ones should have (for the no-data check).
P_LABEL=(); P_KIND=(); P_ARG=(); P_MIN_S=(); P_MIN_REQ=(); P_FRAC=()
if [[ $RELEASE_STRATEGY == flag ]]; then
  # Dark first: every user's search reaches the candidate with the flag off, so it takes 2.0.0's path.
  retry set_weights $(weights 0 100) || rollback "Caddy did not take weights 0/100 for the dark launch"
  record_action closed-loop "set weights $(weights 0 100 | tr ' ' /) with the flag at 0 % (the candidate in place, dark)"
  for (( i = 0; i < ${#FLAG_PERCENTS[@]}; i++ )); do
    P_LABEL+=("flag step $(( i + 1 ))/${#FLAG_PERCENTS[@]} (${FLAG_PERCENTS[i]} % on)"); P_KIND+=(flag)
    P_ARG+=("${FLAG_PERCENTS[i]}"); P_MIN_S+=("${FLAG_MIN_S[i]}"); P_MIN_REQ+=("$MIN_REQUESTS")
    P_FRAC+=("$(calc "${FLAG_PERCENTS[i]} / 100")")
  done
else
  if [[ -n $SHADOW_MIN_REQUESTS ]] && (( NUP == 3 )); then
    # In the shadow the stable track counts every user search and the canary track a copy of each: half of all.
    P_LABEL+=("shadow (weights $(weights 0 0 100 | tr ' ' /), mirror only)"); P_KIND+=(weights)
    P_ARG+=("$(weights 0 0 100)"); P_MIN_S+=("$SHADOW_MIN_S"); P_MIN_REQ+=("$SHADOW_MIN_REQUESTS"); P_FRAC+=(0.5)
  fi
  for (( i = 0; i < ${#STEP_WEIGHTS[@]}; i++ )); do
    w=${STEP_WEIGHTS[i]}
    P_LABEL+=("step $(( i + 1 ))/${#STEP_WEIGHTS[@]} (weight $w %)"); P_KIND+=(weights)
    P_ARG+=("$(weights $(( 100 - w )) "$w")"); P_MIN_S+=("${STEP_MIN_S[i]}"); P_MIN_REQ+=("$MIN_REQUESTS")
    P_FRAC+=("$(calc "$w / 100")")
  done
fi

nphases=${#P_LABEL[@]}
looks=0
last_pass=""
for (( i = 0; i < nphases; i++ )); do
  phase=${P_LABEL[i]}; min_s=${P_MIN_S[i]}; min_req=${P_MIN_REQ[i]}; frac=${P_FRAC[i]}
  if check "$(time_left_s) <= $RESERVE_S + $min_s"; then
    rollback "deadline: $(time_left_s) s left of ${TIMEOUT_S} s, not enough for $phase"
  fi
  # Starting counters, read before the phase begins: its searches are everything after them.
  base_ok=0
  for _ in 1 2 3; do
    if sample; then base_ok=1; break; fi
    sleep 1
  done
  (( base_ok == 1 )) || rollback "Prometheus did not answer at the start of $phase"
  B_ALL=$S_ALL; B_5XX=$S_5XX; B_FAST=$S_FAST
  record_action read-only "read the canary's starting counters from Prometheus for $phase"

  if [[ ${P_KIND[i]} == flag ]]; then
    retry flag_to "${P_ARG[i]}" || rollback "flagd did not take the flag at ${P_ARG[i]} %"
    record_action closed-loop "flag $FLAG_NAME to ${P_ARG[i]} % ($phase; expires $FLAG_EXPIRES)"
  else
    retry set_weights ${P_ARG[i]} || rollback "Caddy did not take weights ${P_ARG[i]}"
    record_action closed-loop "set weights $(tr ' ' / <<<"${P_ARG[i]}") ($phase)"
  fi
  step_t0=$(now_s)
  H_AT=(); H_ALL=(); H_SVC=()       # this phase's looks, for the no-data check
  n=0

  while true; do
    sleep "$INTERVAL_S"
    if check "$(time_left_s) <= $RESERVE_S"; then
      rollback "deadline: $phase did not pass within ${TIMEOUT_S} s (last look: $n canary searches)"
    fi
    if ! sample; then
      log "$phase: Prometheus did not answer this look; waiting for the next"
      continue
    fi
    looks=$(( looks + 1 ))
    el=$(( $(now_s) - step_t0 ))
    n=$(delta "$S_ALL" "$B_ALL")
    bad=$(delta "$S_5XX" "$B_5XX")
    fast=$(delta "$S_FAST" "$B_FAST")
    slow=$(calc "$n - $fast"); check "$slow < 0" && slow=0
    if check "$n > 0"; then
      e_share=$(calc "$bad / $n"); l_share=$(calc "$slow / $n")
    else
      e_share=0; l_share=0
    fi
    log "$phase, ${el}s: canary $n searches, $bad 5xx ($(pct "$e_share") %), $slow slower than ${LATENCY_THRESHOLD_S}s ($(pct "$l_share") %)"

    if check "$bad >= $MIN_BAD && $e_share > $AVAIL_THRESHOLD"; then
      record_action read-only "read the canary's SLIs from Prometheus ($looks looks so far)"
      rollback "availability: $bad of $n canary searches failed ($(pct "$e_share") %) against a $(pct "$AVAIL_THRESHOLD") % threshold in $phase"
    fi
    if check "$slow >= $MIN_BAD && $l_share > $LAT_THRESHOLD"; then
      record_action read-only "read the canary's SLIs from Prometheus ($looks looks so far)"
      rollback "latency: $slow of $n canary searches slower than ${LATENCY_THRESHOLD_S}s ($(pct "$l_share") %) against a $(pct "$LAT_THRESHOLD") % threshold in $phase"
    fi

    # No data: the canary's counted searches against all observed ones over the last HANG_WINDOW_S seconds, from a
    # look taken at least one scrape after the phase began.
    ref=-1
    for (( j = ${#H_AT[@]} - 1; j >= 0; j-- )); do
      if (( H_AT[j] >= step_t0 + 6 && S_AT - H_AT[j] >= HANG_WINDOW_S )); then ref=$j; break; fi
    done
    if (( ref >= 0 )); then
      d_svc=$(delta "$S_SVC" "${H_SVC[ref]}")
      d_can=$(delta "$S_ALL" "${H_ALL[ref]}")
      expected=$(calc "$d_svc * $frac")
      if check "$d_svc >= $HANG_MIN_SERVICE && $d_can < $HANG_SHARE_FACTOR * $expected"; then
        record_action read-only "read the canary's SLIs from Prometheus ($looks looks so far)"
        rollback "no data: the canary was observed answering $d_can of $d_svc searches in the last $(( S_AT - H_AT[ref] )) s, expected about $expected in $phase - it stopped answering"
      fi
    fi
    H_AT+=("$S_AT"); H_ALL+=("$S_ALL"); H_SVC+=("$S_SVC")

    if (( el >= ${min_s%.*} )) && check "$n >= $min_req && $e_share <= $AVAIL_THRESHOLD && $l_share <= $LAT_THRESHOLD"; then
      record_action read-only "read the canary's SLIs from Prometheus ($looks looks so far)"
      log "$phase passed: $n canary searches, $(pct "$e_share") % 5xx, $(pct "$l_share") % slow, after ${el}s"
      last_pass="$n canary searches in $phase: $bad 5xx ($(pct "$e_share") %), $slow slow ($(pct "$l_share") %)"
      break
    fi
  done
done

# --- 3. Every phase passed ---------------------------------------------------------------------------------------------
promote "all $nphases phases passed; last: $last_pass, thresholds $(pct "$AVAIL_THRESHOLD") % and $(pct "$LAT_THRESHOLD") %"
