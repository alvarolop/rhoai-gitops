#!/bin/bash
# Adds MaaS consumption to one or more use cases (testing/08-maas-usage/use-cases), each one with its own API key,
# so it shows up per subscription and user in the RHOAI Usage dashboard.
#
#   testing/08-maas-usage/use-case-load.sh use-case-1                        # 3 min on every model of its subscription
#   testing/08-maas-usage/use-case-load.sh -d 600 -c 2 use-case-1 use-case-3 # 10 min, 2 parallel clients each, both at once
#   testing/08-maas-usage/use-case-load.sh -m tinyllama-1b use-case-2        # a model outside its subscription: expect 403
#   testing/08-maas-usage/use-case-load.sh --new-key use-case-1              # rotate the key before the load
#
# Options: -d/--duration SECONDS (180), -c/--concurrency N (1), -t/--max-tokens N (50), -m/--model NAME (default: every
# model of the subscription, in turns), --new-key. Variables: SERVING_REPO (rhoai-serving, default next to this repo).
#
# Each use case is the ServiceAccount maas-use-cases/<use case>, owner of the MaaSSubscription <use case>. The API key is
# created once (maas/2-api-key.sh of rhoai-serving, with a token of the ServiceAccount) and kept in the Secret
# maas-use-cases/<use case>-api-key. Needs: oc (cluster admin), curl, jq.

set -euo pipefail

DURATION=180; CONCURRENCY=1; MAX_TOKENS=50; MODEL=""; NEW_KEY=false; USE_CASES=()
while [[ $# -gt 0 ]]; do
    case $1 in
        -d|--duration) DURATION="$2"; shift 2 ;;
        -c|--concurrency) CONCURRENCY="$2"; shift 2 ;;
        -t|--max-tokens) MAX_TOKENS="$2"; shift 2 ;;
        -m|--model) MODEL="$2"; shift 2 ;;
        --new-key) NEW_KEY=true; shift ;;
        -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "❌ Unknown option $1 (see --help)" >&2; exit 1 ;;
        *) USE_CASES+=("$1"); shift ;;
    esac
done
[[ ${#USE_CASES[@]} -gt 0 ]] || { echo "❌ Give at least one use case (see --help)" >&2; exit 1; }

NS=models-as-a-service; SA_NS=maas-use-cases
SERVING_REPO="${SERVING_REPO:-$(cd "$(dirname "$0")/../../.." && pwd)/rhoai-serving}"
[[ -x "$SERVING_REPO/maas/2-api-key.sh" ]] || { echo "❌ rhoai-serving not found in $SERVING_REPO (set SERVING_REPO)" >&2; exit 1; }
oc whoami &> /dev/null || { echo "❌ Not logged in" >&2; exit 1; }
URL="https://$(oc get route -n openshift-ingress -l gateway.networking.k8s.io/gateway-name=maas-default-gateway -o jsonpath='{.items[0].spec.host}')/v1"
OUT=$(mktemp -d); trap 'rm -rf "$OUT"' EXIT

# API key of a use case: from its Secret, or a new one created as its ServiceAccount
api_key() {
    local uc=$1 key=""
    $NEW_KEY || key=$(oc get secret "$uc-api-key" -n $SA_NS -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d || true)
    if [[ -z "$key" ]]; then
        key=$(TOKEN=$(oc create token "$uc" -n $SA_NS --duration=10m) "$SERVING_REPO/maas/2-api-key.sh" -t $NS -s "$uc" -e 90d 2>/dev/null \
            | sed -n 's/^export OPENAI_API_KEY=//p')
        [[ -n "$key" ]] || { echo "❌ $uc: could not create its API key (is testing/08-maas-usage/use-cases applied?)" >&2; return 1; }
        oc create secret generic "$uc-api-key" -n $SA_NS --from-literal=api-key="$key" --dry-run=client -o yaml | oc apply -f - > /dev/null
        echo "🔑 $uc: new API key stored in the Secret $SA_NS/$uc-api-key" >&2
    fi
    echo "$key"
}

# Limitador counter of one user, subscription and model: empty if the series does not exist yet
counter() {
    local pod; pod=$(oc get pods -n kuadrant-system -l app=limitador -o jsonpath='{.items[0].metadata.name}')
    oc get --raw "/api/v1/namespaces/kuadrant-system/pods/$pod:8080/proxy/metrics" \
        | awk -v u="user=\"$1\"" -v s="subscription=\"$2\"" -v m="model=\"$3\"" '/^authorized_hits\{/ && index($0,u) && index($0,s) && index($0,m) {print $NF}'
}

# One request; appends "<http code> <model> <total tokens>" to the log of the use case
send() {
    local uc=$1 key=$2 model=$3 alias reply code
    alias=$(cat "$OUT/alias-$model")
    reply="$OUT/reply-$uc-$BASHPID.json"
    code=$(curl -s -o "$reply" -w '%{http_code}' --max-time 120 "$URL/chat/completions" -H "Authorization: Bearer $key" \
        -H 'Content-Type: application/json' -d "$(jq -nc --arg m "$alias" --argjson t "$MAX_TOKENS" \
        '{model:$m, messages:[{role:"user",content:"Tell me a short story about a fox"}], max_tokens:$t}')") || code=000
    echo "$code $model $(jq -r '.usage.total_tokens // 0' "$reply" 2>/dev/null || echo 0)" >> "$OUT/load-$uc.log"
}

declare -A KEYS PLAN
NEW_SERIES=false
for uc in "${USE_CASES[@]}"; do
    oc get maassubscription "$uc" -n $NS &> /dev/null || { echo "❌ No MaaSSubscription $uc in $NS" >&2; exit 1; }
    KEYS[$uc]=$(api_key "$uc")
    PLAN[$uc]=${MODEL:-$(oc get maassubscription "$uc" -n $NS -o jsonpath='{.spec.modelRefs[*].name}')}
    for m in ${PLAN[$uc]}; do
        oc get maasmodelref "$m" -n $NS -o jsonpath='{.status.resolvedModelAlias}' > "$OUT/alias-$m"
        [[ -s "$OUT/alias-$m" ]] || { echo "❌ $uc: model $m has no MaaSModelRef in $NS" >&2; exit 1; }
        # increase() in the dashboard ignores what a new series counts before its first scrape: create it first
        if [[ -z $(counter "system:serviceaccount:$SA_NS:$uc" "$uc" "$m") ]]; then
            send "$uc" "${KEYS[$uc]}" "$m"
            [[ $(tail -1 "$OUT/load-$uc.log" | cut -d' ' -f1) == 200 ]] && NEW_SERIES=true  # a 403 or 429 creates no series
        fi
    done
    echo "▶️  $uc → ${PLAN[$uc]// /, } ($CONCURRENCY client(s), $DURATION s)"
done
if $NEW_SERIES; then echo "⏳ New series in Limitador: waiting 90 s for their first scrape"; sleep 90; fi
rm -f "$OUT"/load-*.log

START=$(date +%s)
for uc in "${USE_CASES[@]}"; do
    for ((c = 0; c < CONCURRENCY; c++)); do
        (
            read -ra models <<< "${PLAN[$uc]}"; i=$c
            while (( $(date +%s) < START + DURATION )); do
                send "$uc" "${KEYS[$uc]}" "${models[i % ${#models[@]}]}"; i=$((i + 1))
                # 429 and 403 answer at once: do not hammer the gateway
                [[ $(tail -1 "$OUT/load-$uc.log" | cut -d' ' -f1) == 200 ]] || sleep 2
            done
        ) &
    done
done
wait

echo
printf '%-12s %-30s %6s %6s %6s %6s %8s\n' "USE CASE" "MODEL" "200" "403" "429" "OTHER" "TOKENS"
for uc in "${USE_CASES[@]}"; do
    awk -v uc="$uc" '{k=$2; n[k]++; if ($1==200) {ok[k]++; t[k]+=$3} else if ($1==403) f[k]++; else if ($1==429) r[k]++; else o[k]++}
        END {for (k in n) printf "%-12s %-30s %6d %6d %6d %6d %8d\n", uc, k, ok[k], f[k], r[k], o[k], t[k]}' "$OUT/load-$uc.log"
done
echo
echo "📊 RHOAI dashboard > Observe & monitor > Usage: filter by subscription (use-case-N) or by user"
echo "   (system:serviceaccount:$SA_NS:use-case-N). The panels need a minute or two to catch up."
