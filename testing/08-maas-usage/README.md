# MaaS usage dashboard test

`maas-usage-test.sh` generates MaaS traffic on one model and checks that it reaches the **Usage** dashboard of the RHOAI dashboard (*Observe & monitor > Usage*, Perses dashboard `dashboard-3-maas-usage-admin` in `redhat-ods-monitoring`).

```bash
testing/08-maas-usage/maas-usage-test.sh                                # tinyllama-1b, 3 min of load
DURATION=600 testing/08-maas-usage/maas-usage-test.sh granite-3-3-2b-instruct
```

It uses the MaaS scripts of [rhoai-serving](https://github.com/alvarolop/rhoai-serving) (`SERVING_REPO`, default: next to this repo):

1. `maas/1-subscriptions.sh` creates the `all-models` subscription and auth policy. Without them the `MaaSModelRef` stays `Pending`. The script waits until Kuadrant enforces the policy: until then every request gets a 403.
2. `maas/2-api-key.sh` runs twice and creates two API keys of the same user, bound to `all-models`.
3. Both keys send chat requests to the same model at the same time for `DURATION` seconds.
4. It checks every hop:

| Hop | Check |
|---|---|
| Client | sum of `usage.total_tokens` of the replies |
| Limitador (`kuadrant-system`, `/metrics`) | `authorized_hits{user,subscription,model}` grew exactly by the client tokens |
| Thanos of the RHOAI monitoring stack (`data-science-thanos-querier`) | `authorized_hits_total` grew by the same amount |
| Dashboard query | `sum(increase(authorized_hits_total[...]))` is above zero |

## Use cases: one application, one identity, one subscription

`use-cases/` defines three applications that consume MaaS, each one with its own quota and models:

| Use case | Models | Token limit |
|---|---|---|
| `use-case-1` | `tinyllama-1b` | 20000 per hour |
| `use-case-2` | `facebook-opt-125m-simulated` | 50000 per hour |
| `use-case-3` | both | 3000 per 10 minutes and model (meant to show 429s) |

Each use case has three objects:

- **The ServiceAccount `maas-use-cases/<use case>`.** It is the identity of the application. In the dashboard it appears as the user `system:serviceaccount:maas-use-cases:<use case>`.
- **The `MaaSSubscription` `<use case>`.** It holds the models and the limits. Its owner is only that ServiceAccount, so nobody else can create keys for it.
- **The `MaaSAuthPolicy` `<use case>`.** It gives that ServiceAccount access to the same models.

```bash
oc apply -k testing/08-maas-usage/use-cases
testing/08-maas-usage/use-case-load.sh use-case-1                         # 3 min on its models
testing/08-maas-usage/use-case-load.sh -d 600 -c 2 use-case-1 use-case-3  # 10 min, 2 clients each, both at once
testing/08-maas-usage/use-case-load.sh -m tinyllama-1b use-case-2         # a model outside its subscription: 403
```

The generator creates each API key once, with a token of the ServiceAccount, through `maas/2-api-key.sh` of rhoai-serving. It keeps the key in the Secret `maas-use-cases/<use case>-api-key` (`--new-key` rotates it). It warms up the new series before the load and prints the 200, 403 and 429 responses and the tokens per use case and model.

Why this layout:

- **One subscription per use case is required.** Limits and models belong to the subscription, and each API key is bound to exactly one subscription.
- **Limits are counted per subscription, model and user.** The counters of the `TokenRateLimitPolicy` are `selected_subscription_key` and `userid`. Three keys of one person on three subscriptions would also work, and the dashboard would separate them by subscription.
- **A ServiceAccount per use case is still the better choice:**
  - Each application is a distinct user in the dashboard.
  - Its keys do not depend on a person who may leave.
  - Only it can create keys for its subscription.
- **Model labels.** Limitador labels the model with the name the engine serves. The simulator appears as `facebook/opt-125m`, not as its `MaaSModelRef` name.

## How the metrics reach the dashboard

```
request -> maas-default-gateway (wasm) -> Limitador: authorized_hits{user, subscription, model}   (tokens)
        -> ServiceMonitor limitador-metrics (redhat-ods-monitoring, created by MaaS)
        -> OTel collector data-science-collector -> Prometheus data-science-monitoringstack: authorized_hits_total
        -> PersesDatasource data-science-prometheus-datasource -> Usage dashboard
```

The cluster Thanos (`openshift-monitoring`) also has the counters, as `authorized_hits` without `_total`, because `kuadrant-system` carries `openshift.io/cluster-monitoring=true`. The dashboard does not read it.

## Why the dashboard can show nothing

- **No subscription or no enforced policy.** The model answers 403 and Limitador counts nothing. Step 1 covers it.
- **Short bursts on a new series.** Every panel uses `increase(...[$__range])`, which needs two samples of a series. When a user, subscription and model combination appears for the first time, the tokens counted before its first scrape (every 30 s) never show. A few requests in a row can show 0 even though the counter has them. The test sends a warm-up request and waits for the series before it starts the load.
- **Limitador restarts.** The counters live in the memory of Limitador. A restart resets them, so the usage of the current window shows partly.
- **The Kuadrant operator does not reconcile.** On a cluster with an overloaded API server, the operators of `kuadrant-system` lose their leader election and restart. A new `MaaSAuthPolicy` then stays `Pending` until the operator is back.

## What the dashboard cannot show

Limitador counts per **user, subscription and model**, not per API key: the two keys of the test add up in one row. To tell applications apart, give each one its own subscription (one key per subscription) or its own user.

Token limits apply only to `/v1/chat/completions`. RHOAI 3.6 known issue: requests to `/v1/messages` (Claude Code) and `/v1/responses` (Codex) report usage without `total_tokens`, so Limitador neither counts nor limits them. Use `/v1/chat/completions` when the usage must show.

The default subscription allows 100000 tokens per hour. A few runs in the same hour end in 429, which the dashboard shows as *Total rate limited*.
