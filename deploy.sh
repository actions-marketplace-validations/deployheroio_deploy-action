#!/usr/bin/env bash
# Deploys a DeployHero project from GitHub Actions: trades the job's OIDC
# token for a 10-minute DeployHero token (no stored secret), starts a deploy
# of the commit and, unless DH_WAIT=false, follows it until it is live, has
# failed, or waits for a person in the console.
set -euo pipefail

host="${DH_HOST%/}"
project="${DH_PROJECT:-}"
commit="${DH_COMMIT:-}"
wait="${DH_WAIT:-true}"
timeout="${DH_TIMEOUT:-540}"
audience="${DH_AUDIENCE:-$host}"

out() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/null}"; }
fail() { echo "::error title=DeployHero::$1"; out status "${2:-failed}"; exit 1; }

[[ "$host" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "host must be an origin such as https://console.deployhero.cloud, got '$host'."
[[ "$project" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$ ]] || fail "project must be the project's slug or id, got '$project'."
[[ "$commit" =~ ^[0-9a-f]{7,64}$ ]] || fail "commit must be a commit SHA, got '$commit'."
[[ "$timeout" =~ ^[0-9]+$ ]] || fail "timeout-seconds must be a whole number of seconds."
[[ "$audience" =~ ^[[:graph:]]{1,255}$ ]] || fail "audience must be a single value with no spaces."
(( timeout > 540 )) && timeout=540
command -v jq >/dev/null || fail "jq is needed on the runner."

if [[ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" || -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]]; then
  fail "the job cannot ask GitHub for an OIDC token. Add 'permissions: id-token: write' to the job (and 'contents: read')."
fi

body=$(mktemp)
trap 'rm -f "$body"' EXIT

# call METHOD URL [curl args...]: sets $code and leaves the answer in $body.
call() {
  local m=$1 u=$2; shift 2
  code=$(curl -sS -o "$body" -w '%{http_code}' -X "$m" --retry 2 --retry-connrefused "$@" "$u") || code=000
}
apierr() { jq -r '[.error // empty, .error_description // empty, .message // empty] | join(": ")' "$body" 2>/dev/null || true; }

# 1. GitHub's OIDC token, for the installation's audience (the host unless set).
call GET "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=$(jq -rn --arg a "$audience" '$a|@uri')" \
  -H "Authorization: Bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}"
[[ "$code" == 200 ]] || fail "GitHub did not give an OIDC token (HTTP $code)."
id_token=$(jq -r .value "$body")
echo "::add-mask::$id_token"

# 2. Trade it for a DeployHero token that reaches only this project.
call POST "$host/oauth/token" \
  -d grant_type=urn:ietf:params:oauth:grant-type:token-exchange \
  -d subject_token_type=urn:ietf:params:oauth:token-type:id_token \
  --data-urlencode "subject_token=$id_token" \
  --data-urlencode "project=$project"
if [[ "$code" != 200 ]]; then
  fail "DeployHero refused the token exchange (HTTP $code: $(apierr)). Check the project's GitHub Actions rule on the console's Access page: repository, branch, environment and pinned workflow must match this run."
fi
token=$(jq -r .access_token "$body")
echo "::add-mask::$token"
auth=(-H "Authorization: Bearer $token" -H "Accept: application/json")

# 3. Start the deploy.
call POST "$host/api/v1/projects/$project/deployments" "${auth[@]}" \
  -H 'Content-Type: application/json' -d "$(jq -cn --arg c "$commit" '{commit: $c}')"
case "$code" in
  200|202) ;;
  *) fail "DeployHero did not start the deploy (HTTP $code: $(apierr))." ;;
esac
rollout=$(jq -r '.rollout_id // empty' "$body")
plan=$(jq -r '.plan_id // empty' "$body")
already=$(jq -r '.already // false' "$body")
notice=$(jq -r '.notice // empty' "$body")
[[ -n "$rollout" ]] && out rollout_id "$rollout"
[[ -n "$plan" ]] && out plan_id "$plan"
[[ -n "$notice" ]] && echo "::notice title=DeployHero::$notice"
if [[ "$already" == true ]]; then
  echo "A plan or a deploy already in flight covers ${commit:0:7}; following it."
fi
echo "Started:${rollout:+ rollout $rollout}${plan:+${rollout:+,} plan $plan}"

console="$host"
call GET "$host/api/v1/projects/$project" "${auth[@]}"
if [[ "$code" == 200 ]]; then
  pid=$(jq -r '.id // empty' "$body")
  [[ "$pid" =~ ^[A-Za-z0-9-]+$ ]] && console="$host/projects/$pid"
fi
if [[ "$wait" != true ]]; then
  out status started
  exit 0
fi

deadline=$(( SECONDS + timeout ))
pause() { local s=${1:-5}; (( s < 2 )) && s=2; (( s > 20 )) && s=20; sleep "$s"; }

# 4. A plan first: wait until it rolls out, or needs a person.
while [[ -z "$rollout" && -n "$plan" ]]; do
  (( SECONDS < deadline )) || fail "still planning after ${timeout}s. Follow it in the console: $console" timeout
  call GET "$host/api/v1/plans/$plan" "${auth[@]}"
  [[ "$code" == 200 ]] || fail "could not read plan $plan (HTTP $code: $(apierr))."
  st=$(jq -r .status "$body"); act=$(jq -r '.required_action // "none"' "$body")
  rollout=$(jq -r '.rollout_id // empty' "$body")
  [[ -n "$rollout" ]] && { out rollout_id "$rollout"; break; }
  case "$st" in
    refused|failed|discarded) fail "the plan $st: $(jq -r '.error // .summary // empty' "$body")" ;;
  esac
  if [[ "$act" != none ]]; then
    hold=$(jq -r '.hold // empty' "$body")
    echo "::warning title=DeployHero::The plan waits for a person ($act${hold:+: $hold}). Open the console: $console"
    out status needs_person
    exit 1
  fi
  echo "Plan $st..."
  pause "$(jq -r '.poll_after_seconds // 5' "$body")"
done

# 5. The rollout: wait until it settles.
[[ -n "$rollout" ]] || fail "DeployHero started neither a plan nor a rollout."
while :; do
  (( SECONDS < deadline )) || fail "rollout $rollout still running after ${timeout}s. Follow it in the console: $console" timeout
  call GET "$host/api/v1/rollouts/$rollout" "${auth[@]}"
  [[ "$code" == 200 ]] || fail "could not read rollout $rollout (HTTP $code: $(apierr))."
  st=$(jq -r .status "$body")
  case "$st" in
    succeeded) break ;;
    failed) fail "the rollout failed: $(jq -r '.error // empty' "$body") Logs: $console" ;;
    cancelled) fail "the rollout was cancelled." cancelled ;;
  esac
  echo "Rollout $st..."
  pause 5
done

# 6. Live: report the address.
url=""
call GET "$host/api/v1/projects/$project/status" "${auth[@]}"
if [[ "$code" == 200 ]]; then
  url=$(jq -r '(.urls // {}) | to_entries | map(.value) | first // empty' "$body")
fi
out status live
[[ -n "$url" ]] && out url "$url"
echo "Live: ${commit:0:7} on $project${url:+ at $url}"
{
  echo "### DeployHero: live"
  echo "- Project: \`$project\`, commit \`${commit:0:7}\`, rollout \`$rollout\`"
  [[ -n "$url" ]] && echo "- Address: $url"
} >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
