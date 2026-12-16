#!/bin/bash
# End-to-end test of the MaaS usage dashboard (RHOAI dashboard > Observe & monitor > Usage):
#   1. maas/1-subscriptions.sh of rhoai-serving gives the model its subscription (all-models)
#   2. two API keys of the same user (maas/2-api-key.sh)
#   3. load on the same model, both keys at the same time
#   4. checks every hop of the metrics: client usage -> Limitador -> RHOAI Thanos -> the dashboard query
#
#   testing/08-maas-usage/maas-usage-test.sh                  # tinyllama-1b, default tenant, 3 min
#   DURATION=600 testing/08-maas-usage/maas-usage-test.sh granite-3-3-2b-instruct
#
# Variables: TENANT (models-as-a-service), SUBSCRIPTION (all-models), DURATION (seconds of load, 180), MAX_TOKENS (50),
# SERVING_REPO (path of rhoai-serving, default: next to this repo). Needs: oc (logged in as a cluster admin), curl, jq.
# The default subscription allows 100000 tokens per hour: a few runs in the same hour end in 429, which the dashboard shows
# as "rate limited".

set -euo pipefail

MODEL="${1:-tinyllama-1b}"
TENANT="${TENANT:-models-as-a-service}"
SUBSCRIPTION="${SUBSCRIPTION:-all-models}"
DURATION="${DURATION:-180}"
MAX_TOKENS="${MAX_TOKENS:-50}"
SERVING_REPO="${SERVING_REPO:-$(cd "$(dirname "$0")/../../.." && pwd)/rhoai-serving}"
OUT=$(mktemp -d)

ok()   { echo "  ✅ $*"; }
fail() { echo "  ❌ $*" >&2; exit 1; }
wait_for() { # wait_for <seconds> <description> <command...>
    local t=$1 d=$2; shift 2
    for ((i = 0; i < t; i += 10)); do "$@" && return 0; sleep 10; done
    fail "timeout ($t s) waiting for $d"
}

oc whoami &> /dev/null || fail "not logged in"
[[ -x "$SERVING_REPO/maas/1-subscriptions.sh" ]] || fail "rhoai-serving not found in $SERVING_REPO (set SERVING_REPO)"
NS=$(oc get aitenant -A -o json | jq -r --arg t "$TENANT" '[.items[] | select(.metadata.name == $t or .status.tenantNamespace == $t) | .status.tenantNamespace][0] // empty')
[[ -n "$NS" ]] || fail "no AITenant $TENANT"
USER_NAME=$(oc whoami)
TOKEN=$(oc whoami -t)
THANOS="https://$(oc -n redhat-ods-monitoring get route data-science-thanos-querier-route -o jsonpath='{.spec.host}')/api/v1/query"
SEL="user=\"$USER_NAME\",subscription=\"$SUBSCRIPTION\",model=\"$MODEL\""

# Value of a PromQL query in the Thanos of the RHOAI monitoring stack (the datasource of the dashboard), empty if no series
thanos() { curl -sk -H "Authorization: Bearer $TOKEN" "$THANOS" --data-urlencode "query=$1" | jq -r '.data.result[0].value[1] // empty'; }
# authorized_hits of the user, subscription and model, read from Limitador itself (no scrape involved)
limitador() {
    local pod; pod=$(oc get pods -n kuadrant-system -l app=limitador -o jsonpath='{.items[0].metadata.name}')
    oc get --raw "/api/v1/namespaces/kuadrant-system/pods/$pod:8080/proxy/metrics" \
        | awk -v u="user=\"$USER_NAME\"" -v s="subscription=\"$SUBSCRIPTION\"" -v m="model=\"$MODEL\"" \
            '/^authorized_hits\{/ && index($0,u) && index($0,s) && index($0,m) {n += $NF} END {print n+0}'
}

echo "1️⃣  Subscription ($SERVING_REPO/maas/1-subscriptions.sh $NS)"
"$SERVING_REPO/maas/1-subscriptions.sh" "$NS"
policy_active() { [[ $(oc get maasauthpolicy "$SUBSCRIPTION-policy" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null) == Active ]]; }
model_ready()   { [[ $(oc get maasmodelref "$MODEL" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null) == Ready ]]; }
# Kuadrant must accept the new gateway AuthPolicy first: until then every request is a 403
wait_for 300 "MaaSAuthPolicy $SUBSCRIPTION-policy Active" policy_active; ok "$SUBSCRIPTION-policy Active"
wait_for 300 "MaaSModelRef $MODEL Ready" model_ready; ok "$MODEL Ready"
ALIAS=$(oc get maasmodelref "$MODEL" -n "$NS" -o jsonpath='{.status.resolvedModelAlias}')

echo "2️⃣  Two API keys of $USER_NAME"
for k in A B; do
    "$SERVING_REPO/maas/2-api-key.sh" -t "$NS" -s "$SUBSCRIPTION" -m "$MODEL" -e 2h > "$OUT/key-$k.env"
done
URL=$(sed -n 's/^export OPENAI_API_URL=//p' "$OUT/key-A.env")
KEY_A=$(sed -n 's/^export OPENAI_API_KEY=//p' "$OUT/key-A.env")
KEY_B=$(sed -n 's/^export OPENAI_API_KEY=//p' "$OUT/key-B.env")
[[ "$KEY_A" != "$KEY_B" ]] || fail "both keys are the same"
ok "key A ${KEY_A:0:14}…, key B ${KEY_B:0:14}… (subscription $SUBSCRIPTION)"

# One request; appends "<http code> <total tokens>" to the log of the key
send() {
    local code
    code=$(curl -s -o "$OUT/reply-$1.json" -w '%{http_code}' --max-time 120 "$URL/chat/completions" \
        -H "Authorization: Bearer $2" -H 'Content-Type: application/json' \
        -d "$(jq -nc --arg m "$ALIAS" --argjson t "$MAX_TOKENS" '{model:$m, messages:[{role:"user",content:"Tell me a short story about a fox"}], max_tokens:$t}')") || code=000
    echo "$code $(jq -r '.usage.total_tokens // 0' "$OUT/reply-$1.json" 2>/dev/null || echo 0)" >> "$OUT/load-$1.log"
}

echo "3️⃣  Load on $MODEL ($ALIAS) with both keys for $DURATION s"
# increase() in the dashboard needs two samples of a series: what a new series counts before its first scrape is never shown.
# A warm-up request creates the series and the load starts once the dashboard datasource has it.
send warmup "$KEY_A"
[[ $(cut -d' ' -f1 "$OUT/load-warmup.log") == 200 ]] || fail "warm-up request failed: $(cat "$OUT/load-warmup.log") $(head -c 300 "$OUT/reply-warmup.json")"
LIM_BEFORE=$(limitador)
thanos_is() { [[ $(thanos "sum(authorized_hits_total{$SEL})") == "$1" ]]; }
wait_for 180 "the RHOAI Thanos to show the Limitador counter ($LIM_BEFORE)" thanos_is "$LIM_BEFORE"
ok "warm-up done: Limitador and the RHOAI Thanos at $LIM_BEFORE tokens"
START=$(date +%s)
for k in A B; do
    key_var="KEY_$k"
    ( while (( $(date +%s) < START + DURATION )); do send "$k" "${!key_var}"; done ) &
done
wait
for k in A B; do
    read -r n200 nerr tokens < <(awk '{if ($1 == 200) {ok++; t += $2} else err++} END {print ok+0, err+0, t+0}' "$OUT/load-$k.log")
    eval "TOK_$k=$tokens"
    ok "key $k: $n200 requests OK, $nerr failed, $tokens tokens ($(awk '$1 != 200 {print $1}' "$OUT/load-$k.log" | sort | uniq -c | xargs))"
done
CLIENT=$((TOK_A + TOK_B))
(( CLIENT > 0 )) || fail "no successful request: the load did not reach the model"

echo "4️⃣  Metrics"
LIM_DELTA=$(( $(limitador) - LIM_BEFORE ))
(( LIM_DELTA == CLIENT )) && ok "Limitador counted $LIM_DELTA tokens = client usage" \
    || fail "Limitador counted $LIM_DELTA tokens, client usage says $CLIENT (a Limitador restart resets it)"
wait_for 180 "the RHOAI Thanos to reach the Limitador counter" thanos_is $((LIM_BEFORE + CLIENT)); ok "RHOAI Thanos counter +$CLIENT tokens"
RANGE="$(( ($(date +%s) - START) / 60 + 3 ))m"
DASH=$(thanos "sum(increase(authorized_hits_total{user!=\"\",$SEL}[$RANGE]))")
awk -v d="${DASH:-0}" 'BEGIN {exit !(d > 0)}' && ok "dashboard query (Total tokens, last $RANGE): ${DASH%.*} (extrapolated by increase(), ~$CLIENT expected)" \
    || fail "the dashboard query returns ${DASH:-nothing}"

echo
echo "🎉 Open https://$(oc -n redhat-ods-applications get route rhods-dashboard -o jsonpath='{.spec.host}') > Observe & monitor > Usage, range 'Last 1 hour'"
echo "   One row: user $USER_NAME, subscription $SUBSCRIPTION, model $MODEL. Keys A ($TOK_A) and B ($TOK_B) add up there:"
echo "   Limitador counts per user and subscription, not per API key (bind each key to its own subscription to tell them apart)."
rm -rf "$OUT"
