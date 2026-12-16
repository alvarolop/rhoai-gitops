# Metrics catalog: what exists and where it comes from

Every metric related to model serving and Models-as-a-Service on this stack, the endpoint that exposes it, the monitor that scrapes it and the store where you can query it. [monitoring-models.md](monitoring-models.md) explains what to watch and why; this page is the reference behind it.

Inventory taken from a live cluster (RHOAI 3.5, OCP 4.22, sandbox, 2026-12-15) by querying both stores and each endpoint. Section 7 has the commands to repeat it after an upgrade.

## 1. Two stores

The same metric can live in two Prometheus stacks, sometimes under a different name:

| | **A. OpenShift monitoring** | **B. RHOAI monitoring stack** |
|---|---|---|
| What | Platform Prometheus (`openshift-monitoring/k8s`) and user workload monitoring (`openshift-user-workload-monitoring/user-workload`), joined by one Thanos | `MonitoringStack` `data-science-monitoringstack` of the Cluster Observability Operator, fed by the OpenTelemetry collector `data-science-collector` |
| Query endpoint | `https://thanos-querier-openshift-monitoring.<apps>/api/v1/query` | `https://data-science-thanos-querier-route-redhat-ods-monitoring.<apps>/api/v1/query` |
| Scrapes | Every `ServiceMonitor` and `PodMonitor`. Platform namespaces (label `openshift.io/cluster-monitoring=true`, such as `kuadrant-system`) go to the platform Prometheus, and the rest go to UWM | Only monitors labelled `monitoring.opendatahub.io/scrape=true`, through the collector's target allocator |
| Who reads it | OpenShift console > Observe; the Grafana of this repo; the Perses dashboards of `rhoai-dependencies/perses` (`thanos-querier-datasource`) | RHOAI dashboard > Observe & monitor (Cluster, Models, **Usage**, LLM Traffic, Performance, Utilization), through `data-science-prometheus-datasource` |
| Retention | 24 h in this repo (`cluster-monitoring-config`) | 5 Gi PVC |

What changes when a series goes through B:

- **Counters get `_total`.** The collector translates them to OTLP and back: `authorized_hits` in A is `authorized_hits_total` in B.
- **Labels move.** `job` becomes `data-science-collector-prometheus` and the original one is in `exported_job`. The same happens to `namespace`, `pod` and `instance`, which become `exported_namespace`, `exported_pod` and `exported_instance`. B adds `k8s_*` resource labels (`k8s_namespace_name`, `k8s_pod_name`, `k8s_node_name`, ...).
- **Filter on the business labels, not on `job` or `namespace`.** `user`, `model`, `model_name` and the like keep their names in both stores, so a query that filters on them works in A and in B.

## 2. The path of a request and its metric sources

```
client ─► maas-default-gateway (Envoy) ─► Authorino ─► Limitador ─► payload-processing ─► EPP (llm-d) ─► vLLM
          istio_*, kuadrant_* (wasm)       auth_server_*  authorized_*   (not scraped)          llm_d_epp_*    vllm:*
          envoy_*                                         limited_calls                         inference_*    kserve_vllm:*
                     maas-api (API keys, not scraped)  ·  maas-controller (reconciler)  ·  GPU: DCGM_* (gpu-operator)
```

## 3. Catalog by source

| Source | Endpoint | Monitor (namespace) | Store A | Store B | What it answers |
|---|---|---|---|---|---|
| **Limitador** | `limitador-limitador:8080/metrics` (`kuadrant-system`) | `PodMonitor kuadrant-limitador-monitor` (Kuadrant, `spec.observability.enable`) and `ServiceMonitor limitador-metrics` (MaaS, in `redhat-ods-monitoring`) | ✅ platform Prometheus, `authorized_hits` | ✅ `authorized_hits_total` | Tokens and requests per user, subscription and model; 429s |
| **MaaS gateway** (Envoy) | `<gateway pod>:15020/stats/prometheus` (`openshift-ingress`) | `PodMonitor maas-default-gateway-metrics`, `maas-keycloak-metrics`, `openshift-ai-inference-metrics` | ✅ | ✅ | Requests, status codes, latency and bytes per backend |
| **Istio, all gateway pods** | `:15020`, `:15090/stats/prometheus` | `PodMonitor istio-pod-monitor` (`openshift-ingress`) | ✅ | ❌ | The above, plus Kuadrant wasm counters, raw `envoy_*` and the istio agent |
| **Authorino** | `authorino:8080/metrics` and `/server-metrics` | `ServiceMonitor kuadrant-authorino-monitor` | ✅ | ❌ | Auth decisions and their latency |
| **Kuadrant operators** | `:8080/metrics` of kuadrant, limitador, authorino and dns operators | `ServiceMonitor *-operator-monitor` | ✅ | ❌ | Policies enforced, components ready |
| **maas-api** | `maas-api:9090/metrics` (`redhat-ai-gateway-infra`) | `PodMonitor maas-api-metrics` | ❌ | ❌ | API key validations, token mints, HTTP API (see section 5) |
| **maas-controller** | `maas-controller:8080/metrics` (`redhat-ods-applications`) | `PodMonitor maas-controller-metrics` | ❌ target `down` (timeout) | ✅ | Reconciler health only (controller-runtime) |
| **payload-processing** | `payload-processing:9005` (`openshift-ingress`, port `metrics`) | none | ❌ | ❌ | Body processing, API translation (not available) |
| **vLLM engine** | `<model pod>:8000/metrics` (HTTPS) | `PodMonitor kserve-llm-isvc-vllm-engine` and `...-default` (model namespace, created by KServe) | ✅ UWM, both names | ✅ both names | Latency, throughput, tokens, KV cache, queue |
| **llm-d EPP** (router) | `<model>-epp-service:9090/metrics` | `ServiceMonitor kserve-llm-isvc-scheduler` and `...-default` | ✅ UWM | ❌ | Routing, pool saturation, TTFT seen by the router |
| **NVIDIA GPU** | `nvidia-dcgm-exporter:9400/metrics`, `gpu-operator:8080/metrics` (`nvidia-gpu-operator`) | `ServiceMonitor` of the `ClusterPolicy` | ✅ platform Prometheus | ❌ | GPU utilization, memory, power (only with GPU nodes) |
| **Kueue** | `kueue-controller-manager:8443/metrics` | `ServiceMonitor kueue-metrics` | ✅ | ❌ | Quotas, admissions, pending workloads |
| **Kubernetes** | kube-state-metrics, kubelet/cAdvisor | platform | ✅ | ❌ | Pods, restarts, CPU, memory, GPU requests |
| **EvalHub, MLflow, Keycloak** | `evalhub:8081`, `mlflow:8443`, `keycloak:9000` | `ServiceMonitor` in their namespace | ✅ UWM | ❌ | Their own APIs |

## 4. Metrics by source

### 4.1 Limitador: consumption per consumer

The only source that knows **who** consumed. The gateway wasm-shim sends each request to Limitador with the descriptors of the `TokenRateLimitPolicy` (one per model, `maas-trlp-<model>`) and the labels of the `TelemetryPolicy` `maas-telemetry`.

| Metric (A / B) | Type | Meaning |
|---|---|---|
| `authorized_hits` / `authorized_hits_total` | counter | **tokens** consumed (prompt + completion) |
| `authorized_calls` / `authorized_calls_total` | counter | accepted requests |
| `limited_calls` / `limited_calls_total` | counter | requests rejected with 429. The series appears only after the first rejection |
| `limitador_up` | gauge | Limitador answers |
| `datastore_partitioned` | gauge | 1 when Limitador lost its storage |

- **Labels:**
  - `user`, `subscription` and `model` come from `MaasTenantConfig.spec.telemetry.metrics`.
  - `organization_id` and `cost_center` come from the subscription and are empty when it does not set them.
  - `limitador_namespace` is `<namespace>/<HTTPRoute>`. `authorized_calls` has no `model` label, so join on it to get the model.
- **There is no API key label:** two keys of the same user and subscription add up in one series.
- **The counters live in memory:** a Limitador restart resets them.
- **Queries:**
  - Tokens per user: `sum by (user) (increase(authorized_hits_total[24h]))`.
  - Rate-limit ratio: `sum(rate(limited_calls_total[5m])) / (sum(rate(authorized_calls_total[5m])) + sum(rate(limited_calls_total[5m])))`.

### 4.2 Gateway (Envoy / Istio): traffic per backend

| Metric | Type | Meaning |
|---|---|---|
| `istio_requests_total` | counter | requests by `response_code`, `destination_service_name`, `source_workload` and similar labels |
| `istio_request_duration_milliseconds_*` | histogram | latency through the gateway, end to end |
| `istio_request_bytes_*`, `istio_response_bytes_*` | histogram | payload sizes |

These are the only metrics that see **401, 403 and 5xx** (Limitador only sees what passes authentication). `istio-pod-monitor` adds, **in A only**:

| Metric | Meaning |
|---|---|
| `kuadrant_hits`, `kuadrant_misses` | requests that matched, or did not match, a Kuadrant policy in the wasm-shim |
| `kuadrant_allowed`, `kuadrant_denied` | wasm-shim decisions |
| `kuadrant_errors` | wasm-shim failures. With the default failure mode the request passes **without** rate limiting and Limitador counts nothing |
| `kuadrant_configs` | policy configurations loaded |
| `envoy_wasm_kuadrant_wasm_shim_vm_reload_*` | wasm reloads and failures |
| `envoy_*` (about 230 names) | raw Envoy: clusters, upstream requests, connections |
| `istio_agent_*` | the sidecar agent: certificates (`istio_agent_cert_expiry_seconds`), xDS |

### 4.3 Authorino: authentication

| Metric | Meaning |
|---|---|
| `auth_server_authconfig_total` | evaluations per `AuthConfig` (one per `AuthPolicy`) |
| `auth_server_authconfig_response_status` | result per `AuthConfig` (`OK`, `PERMISSION_DENIED`, `UNAUTHENTICATED`) |
| `auth_server_authconfig_duration_seconds_*` | evaluation latency, including the maas-api callbacks (API key validation, subscription selection) |
| `auth_server_evaluator_total`, `auth_server_evaluator_duration_seconds_*`, `auth_server_evaluator_ignored` | per evaluator: identity, metadata, authorization |
| `auth_server_response_status` | totals per status |
### 4.4 Kuadrant operators: is the policy plumbing ready?

Exposed by `kuadrant-operator`:

| Metric | Meaning |
|---|---|
| `kuadrant_ready`, `kuadrant_exists`, `kuadrant_component_ready` | the `Kuadrant` CR and its components |
| `kuadrant_dependency_detected` | Istio, Gateway API, cert-manager and the other dependencies were found. False on a new cluster until the Kuadrant operator restarts (see `Job-restart-kuadrant.yaml`) |
| `kuadrant_policies_total`, `kuadrant_policies_enforced` | policies per kind and how many are enforced |
| `kuadrant_controller_registered` | controllers running |

All four operators also expose the standard controller-runtime set: `controller_runtime_reconcile_*`, `workqueue_*`, `rest_client_requests_total`, `leader_election_master_status`.

### 4.5 maas-api: API keys

Exposed on `:9090/metrics`. These metrics are **not scraped** (see section 5):

| Metric | Meaning |
|---|---|
| `maas_api_key_validation_total` | API key validations requested by Authorino (one per model request) |
| `maas_api_token_mint_total` | tokens minted |
| `maas_api_http_requests_total`, `maas_api_http_request_duration_seconds_*`, `maas_api_http_requests_in_flight` | the maas-api HTTP API: key creation, listing, revocation, `/v1/models` |
| `sar_cache_hits_total`, `sar_cache_misses_total` | SubjectAccessReview cache for admin checks |

They do not break usage down per key either. The per-key history (creation, last use, revocation) lives in the PostgreSQL of `rhoai-maas-db` and in the maas-api logs.

### 4.6 maas-controller

Only exposes controller-runtime metrics (`controller_runtime_reconcile_*`, `workqueue_*`): reconciliations and errors of `MaaSSubscription`, `MaaSModelRef`, `MaaSAuthPolicy`, `AITenant` and `MaasTenantConfig`. Business status (subscription `Active`, model `Ready`) is in the CR status, not in metrics.

### 4.7 vLLM: the engine

Two PodMonitors scrape the same endpoint, `:8000/metrics` over HTTPS:

- `kserve-llm-isvc-vllm-engine` renames every series to `kserve_<name>`, for example `kserve_vllm:num_requests_running`. The RHOAI dashboards use these.
- `kserve-llm-isvc-vllm-engine-default` keeps the upstream names, for example `vllm:num_requests_running`. The llm-d Grafana and Perses dashboards use these.

So every vLLM series exists **twice in each store**.

- **Labels:** `model_name`, `llm_isvc_name`, `llm_isvc_role` (`both`, `prefill` or `decode`), `llm_isvc_component`, `engine`, `namespace` and `pod`, plus any label of the `LLMInferenceService` (`environment` and `region` here).

| Group | Metrics (prefix `vllm:`) |
|---|---|
| Saturation | `num_requests_running`, `num_requests_waiting`, `num_requests_waiting_by_reason`, `kv_cache_usage_perc`, `num_preemptions_total`, `admission_rejections_total`, `engine_sleep_state` |
| Latency (histograms) | `time_to_first_token_seconds`, `inter_token_latency_seconds`, `request_time_per_output_token_seconds`, `e2e_request_latency_seconds`, `request_queue_time_seconds`, `request_prefill_time_seconds`, `request_decode_time_seconds`, `request_inference_time_seconds` |
| Tokens (counters) | `prompt_tokens_total`, `generation_tokens_total`, `prompt_tokens_by_source_total`, `prompt_tokens_cached_total`, `prompt_tokens_cached_by_source_total` |
| Request shape (histograms) | `request_prompt_tokens`, `request_generation_tokens`, `request_params_max_tokens`, `request_params_n`, `request_max_num_generation_tokens`, `request_prefill_kv_computed_tokens`, `request_num_preemptions`, `iteration_tokens_total` |
| Outcome | `request_success_total` by `finished_reason` (`stop`, `length`, `abort`) |
| Caches | `prefix_cache_hits_total`, `prefix_cache_queries_total`, `external_prefix_cache_*`, `mm_cache_*` |
| Cost estimates | `estimated_flops_per_gpu_total`, `estimated_read_bytes_per_gpu_total`, `estimated_write_bytes_per_gpu_total` |
| Configuration | `cache_config_info` |

The model pod also exposes `kserve_http_*` (the HTTP server of the container) and `kserve_process_*` / `kserve_python_*` (the process).

**Tokens per model** (`vllm:prompt_tokens_total + vllm:generation_tokens_total`) count every request that reached the engine, MaaS or not. They do not know the user. Limitador counts only the MaaS traffic and knows the user. Comparing the two shows how much traffic bypasses MaaS.

### 4.8 llm-d EPP: the router

The `ServiceMonitor` pair of the scheduler follows the same pattern, with a `kserve_` copy and an upstream copy, but it ends up **in A only**. The EPP also exposes each metric under its deprecated name, so there are up to four names per signal:

| Current name (`llm_d_epp_*`) | Deprecated (`inference_objective_*` / `inference_pool_*` / `inference_extension_*`) | Meaning |
|---|---|---|
| `request_total`, `request_running` | `inference_objective_request_total`, `inference_objective_running_requests` | requests routed |
| `request_ttft_seconds`, `request_ntpot_seconds`, `request_duration_seconds` | `inference_objective_normalized_time_per_output_token_seconds`, `inference_objective_request_duration_seconds` | latency seen by the router |
| `request_input_tokens`, `request_output_tokens` | `inference_objective_input_tokens`, `inference_objective_output_tokens` | tokens per request (histograms) |
| `request_size_bytes`, `response_size_bytes` | `inference_objective_request_sizes`, `inference_objective_response_sizes` | payload sizes |
| `average_kv_cache_utilization`, `average_queue_size`, `average_running_requests`, `std_dev_*`, `per_endpoint_queue_size`, `ready_endpoints` | `inference_pool_*` | pool saturation and balance |
| `scheduler_attempts_total`, `scheduler_e2e_duration_seconds`, `plugin_duration_seconds`, `prefix_indexer_*` | `inference_extension_*` | scheduling cost, prefix-aware routing |
| `info` | `inference_extension_info` | version |

New dashboards should use `llm_d_epp_*`.

### 4.9 GPUs

The `ClusterPolicy` of the GPU Operator creates the DCGM exporter on each GPU node (`:9400/metrics`). Its metrics go to the platform Prometheus because `nvidia-gpu-operator` carries `openshift.io/cluster-monitoring=true`:

- `DCGM_FI_DEV_GPU_UTIL`, `DCGM_FI_DEV_FB_USED` / `_FREE`, `DCGM_FI_DEV_POWER_USAGE`, `DCGM_FI_DEV_TOTAL_ENERGY_CONSUMPTION`, `DCGM_FI_DEV_GPU_TEMP`, `DCGM_FI_DEV_XID_ERRORS`.
- With profiling: `DCGM_FI_PROF_GR_ENGINE_ACTIVE`, `DCGM_FI_PROF_PIPE_TENSOR_ACTIVE`, `DCGM_FI_PROF_DRAM_ACTIVE`.

`gpu-operator` adds the operator's own state: `gpu_operator_*`, about 200 names. With no GPU nodes there is no `DCGM_*` series. That was the case in the inventory, so these names come from the dashboard of `rhoai-dependencies/operator-nvidia-gpu/dashboard`, not from the cluster. GPU allocation per pod comes from kube-state-metrics: `kube_pod_container_resource_requests{resource="nvidia_com_gpu"}`.

### 4.10 Kueue

`kueue_cluster_queue_resource_usage`, `kueue_cluster_queue_nominal_quota`, `kueue_cluster_queue_borrowing_limit`, `kueue_pending_workloads`, `kueue_admitted_workloads_total`, `kueue_admission_wait_time_seconds_*`, plus their `kueue_local_queue_*` equivalents. All in A. Eviction and preemption counters, which matter for the reserved-spot pattern, only appear after the first eviction. None existed in the inventory; upstream names them `kueue_evicted_workloads_total` and `kueue_preempted_workloads_total`.

## 5. Gaps found in the inventory

| Gap | Effect | Fix |
|---|---|---|
| `PodMonitor maas-api-metrics` selects port `metrics`, and the maas-api pod declares only `https:8443` (metrics are on `9090`, `METRICS_PORT`) | No store has `maas_api_*`: API key validations and maas-api latency cannot be seen | Upstream: declare the port in the Deployment. It is reconciled by maas-controller, so a local patch would be reverted |
| `maas-controller-metrics` is `down` in UWM (timeout) but scraped by B | Controller metrics are only in the RHOAI stack | Probably a `NetworkPolicy` in `redhat-ods-applications` that allows the RHOAI collector but not UWM. The same happens to `trustyai-service-operator`, `kubeflow-trainer` and `data-science-pipelines-operator` |
| `payload-processing` exposes port `metrics:9005` with no monitor | Its metrics (body parsing, API translation, external models) are not collected | Not in this repo's scope: a `PodMonitor` would work, but the component is managed by MaaS |
| The EPP, Authorino, the Kuadrant wasm counters and DCGM are not in B | The RHOAI dashboards cannot show router, auth or GPU details | Use A (OpenShift console, Grafana, the Perses dashboards of this repo) |
| No metric per API key | Two applications of the same user are not separable | One subscription per application (each key is bound to one subscription), or one user per application |
| `increase()` needs two samples per series | A new user/subscription/model combination loses what it consumed before its first scrape; short bursts show 0 in the *Usage* dashboard | Expected Prometheus behaviour. [testing/08-maas-usage](../testing/08-maas-usage/README.md) warms the series up |

## 6. Which dashboard reads what

| Dashboard | Store | Main metrics |
|---|---|---|
| RHOAI > Observe & monitor > **Usage** (`dashboard-3-maas-usage-admin`) | B | `authorized_hits_total`, `authorized_calls_total`, `limited_calls_total` |
| RHOAI > **Models**, **LLM Traffic**, **Performance**, **Utilization** (`dashboard-1-*`, `dashboard-2-*`, `dashboard-3-llm-d-*`, `dashboard-4-*`) | B | `kserve_vllm:*`, `istio_*` |
| OpenShift console > Observe > Dashboards > **Alvaro - MaaS consumption** (`15-observability/cm-maas-consumption-dashboard.yaml`) | A | `authorized_hits`, `authorized_calls`, `limited_calls`, `vllm:*` (prompt, generated and cached tokens) |
| OpenShift console > Observe > Dashboards > *AI / Model Serving / LLMs / ...* (shipped by RHOAI) | A | `vllm:*`, `llm_d_epp_*`, `istio_*` per model |
| Perses `perses-dashboards/maas-*` of this repo | A | `authorized_hits`, `authorized_calls`, `limited_calls`, `limitador_up`, `auth_server_authconfig_*`, `istio_*`, `vllm:*` |
| Perses `perses-dashboards/llm-d-*` of this repo | A | `vllm:*` and the EPP metrics |
| Perses `perses-dashboards/rhcl-*` (Connectivity Link) | A | `istio_requests_total`, `istio_request_duration_milliseconds_*`, `kuadrant_dnshealthcheckprobe_healthy_status` |
| Grafana of this repo (`11-maas/4-grafana`, `10-llm-d/grafana`) | A | same as the Perses ones |
| OpenShift console > Observe > Dashboards > NVIDIA DCGM | A | `DCGM_*` |

## 7. Repeating the inventory

```bash
T=$(oc whoami -t)
A=https://$(oc -n openshift-monitoring get route thanos-querier -o jsonpath='{.spec.host}')
B=https://$(oc -n redhat-ods-monitoring get route data-science-thanos-querier-route -o jsonpath='{.spec.host}')
q() { curl -sk -H "Authorization: Bearer $T" "$1/api/v1/query" --data-urlencode "query=$2"; }

# Sources in B and how many metric names each one brings
q $B 'count by (exported_job) (count by (exported_job, __name__) ({job="data-science-collector-prometheus"}))' | jq -r '.data.result[] | "\(.value[1])\t\(.metric.exported_job)"'
# Metric names of one source in A
q $A 'count by (__name__) ({job="kuadrant-system/kuadrant-limitador-monitor"})' | jq -r '.data.result[].metric.__name__'
# Scrape targets of A, with their endpoint and health (UWM: run the same in prometheus-user-workload-0 against localhost:9090)
curl -sk -H "Authorization: Bearer $T" "$A/api/v1/targets?state=active" | jq -r '.data.activeTargets[] | "\(.labels.job)\t\(.scrapeUrl)\t\(.health)"'
# An endpoint read directly, with no scrape involved
oc get --raw "/api/v1/namespaces/kuadrant-system/pods/$(oc get pod -n kuadrant-system -l app=limitador -o jsonpath='{.items[0].metadata.name}'):8080/proxy/metrics"
```

## References

- [opendatahub-io/models-as-a-service](https://github.com/opendatahub-io/models-as-a-service): `deployment/base/observability` (ServiceMonitors, TelemetryPolicies, PrometheusRules) and the maas-api metrics.
- [opendatahub-io/architecture-context](https://github.com/opendatahub-io/architecture-context), `architecture/rhoai-3.5/models-as-a-service.md` and `ai-gateway-operator.md`: ports and metric endpoints of maas-api, maas-controller and payload-processing.
- [Kuadrant observability](https://docs.kuadrant.io/latest/kuadrant-operator/doc/observability/metrics/) and [Limitador](https://github.com/Kuadrant/limitador) metrics.
- [vLLM production metrics](https://docs.vllm.ai/en/stable/usage/metrics/) and [llm-d router metrics](https://github.com/llm-d/llm-d-router/blob/main/docs/metrics.md).
- [NVIDIA DCGM exporter](https://github.com/NVIDIA/dcgm-exporter) and [Kueue metrics](https://kueue.sigs.k8s.io/docs/reference/metrics/).
