# RHOAI 3.6 upgrade plan

What `main` must change to follow the supported 3.6 path. No new features: only API moves, removals, things 3.6 now does for us, and known issues that touch this repo. Branch `3.5` keeps the 3.5 state.

Sources: [3.6 release notes](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/whats_new-red_hat_openshift_ai_3_6_release_notes), [Enable MaaS](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/configure-assembly_enable_mass), [MaaS observability](https://docs.redhat.com/en/documentation/red_hat_openshift_ai/3.6/configure-maas_observability), read through the Red Hat docs MCP server. Cluster checks on sandbox5351, already on `rhods-operator.3.6.0` (2026-12-17).

**State today:** the cluster upgraded itself from 3.5.6 to 3.6.0 (channel `stable-3.x`, automatic approval). DSCI and DSC are `Ready`, every Argo CD Application is `Synced` and `Healthy`, and MaaS still works: the three use cases got only 200s through the gateway. Nothing is broken; the work below aligns the repo with 3.6.

## 1. Must do (deprecated or removed in 3.6)

| # | Change | Where | Why |
|---|---|---|---|
| 1.1 | Move the DSC to `datasciencecluster.opendatahub.io/v3` | `templates/02-rhoai-configuration/DataScienceCluster.yaml` | v3 is the storage version and the one Red Hat recommends for GitOps; v2 is deprecated. Path changes: `dashboard` → `dashboard.standard`, `modelregistry` → `aiHub` (`registriesNamespace` → `instancesNamespace`), `feastoperator` → `data.featureStore`. Drop `kserve.modelsAsService`, `kserve.wva`, `trainingoperator` and `llamastackoperator`: they do not exist in v3. **Done** (`f1761aa`, synced, DSC `Ready`) |
| 1.2 | Set `trustyai.mcpGuardrailsMode: false` again | same file | The v3 schema has the field. Commit `1a989e9` dropped it only because the v3→v2 read lost it and Argo CD showed OutOfSync; with a v3 manifest it round-trips. **Done** (`f1761aa`) |
| 1.3 | Remove `connectionTest` from `OdhDashboardConfig` | `templates/02-rhoai-configuration/OdhDashboardConfig.yaml` | Connection verification is GA and the flag is gone from the CRD. **Done** (`b610167`) |
| 1.4 | Update the "3.5" wording | README, `values.yaml`, DSC, `OdhDashboardConfig`, maas-keycloak, `docs/` (about 40 hits) | Keep "new in 3.5" where it is history; change "in this release" and support levels (for example Gen AI Studio is now GA). **Done**: support levels, 3.6 doc links and the maas-keycloak `appVersion`; history ("new in 3.5", what was observed on 3.5) stays |

Item 1.1 is the only change with risk. `aiHub.instancesNamespace` cannot change while `aiHub` is Managed, so it must stay `rhoai-model-registries`. Run `rhai-cli lint --target-version 3.6.0` (container `registry.redhat.io/rhoai/rhai-cli-rhel9:v3.6`) before and after, and diff the live DSC read as v3 against the rendered manifest:

```bash
oc get datasciencecluster.v3.datasciencecluster.opendatahub.io default-dsc -o yaml
helm template x rhoai-installation-chart -s templates/02-rhoai-configuration/DataScienceCluster.yaml
```

## 2. Simpler in 3.6 (adopt what replaces our own pieces)

| # | Change | Where | Why |
|---|---|---|---|
| 2.1 | Deploy `InferenceService` against the platform `ClusterServingRuntime` instead of a per-namespace `ServingRuntime` | rhoai-serving `chart/templates/ServingRuntime.yaml` (sibling repo) | 3.6 installs cluster-scoped runtimes (vLLM CUDA/ROCm/Gaudi/CPU/Spyre, MLServer, OVMS) for CLI and GitOps deployments. Check the cluster (`oc get clusterservingruntimes`) for the runtime names; they carry a version prefix, so pin one deliberately. Keep the template only for custom runtimes |
| 2.2 | Review our NetworkPolicy workarounds | `NetworkPolicy-allow-user-workload-monitoring.yaml` (untracked, root) | Every RHOAI operator now reconciles least-privilege NetworkPolicies for its operands. Re-test the UWM scrape of maas-controller before keeping any NetworkPolicy of ours |
| 2.3 | Keep `Job-restart-kuadrant` | `templates/11-maas/2-gateway/` | Known issue in 3.6 (RHCL 1.4.3 and 1.5): Kuadrant stuck in `MissingDependency` and policies not enforced, fail open. Our job already does the documented workaround, with the same `app=kuadrant,control-plane=controller-manager` selector. Comment now links the known issue. **Done** |

## 3. Check and document (behaviour changed)

| # | Topic | What to check |
|---|---|---|
| 3.1 | MaaS usage dashboard | 3.6 makes the Loki-based usage pipeline GA and removes the metrics-based (Perses) Usage dashboard on upgrade unless re-enabled. The 3.6 MaaS observability page still documents the metrics dashboard (Technology Preview) behind `observabilityDashboard`. Check what the RHOAI **Usage** page shows now and how the metrics one is re-enabled, then update `testing/08-maas-usage/README.md` and `docs/metrics-catalog.md`. Our console dashboard (`15-observability`) reads Thanos directly and is not affected |
| 3.2 | Token limits on `/v1/messages` and `/v1/responses` | Known issue: TRLP counts only `usage.total_tokens`, so Claude Code (`/v1/messages`) and Codex (`/v1/responses`) consume without quota. Noted in `testing/08-maas-usage/README.md`. **Done** |
| 3.3 | Gen AI Studio flags | GA in 3.6 and on by default (playground, prompts, AI asset endpoints, RAG, MCP servers in a ConfigMap). `genAiStudio` can stay; agent saving and deployment stay Developer Preview and need the Agent Sandbox operator (in progress, uncommitted) plus `agentConfigManagement` and `genAiAgentDeployment`. README agentic table updated |
| 3.4 | New 3.6 dashboard flags | Added `skillRegistry`, `dataRegistry`, `dataConnectHub`, `genAiMcpRegistryServers`, `genAiAgentDeployment`, `hardwareProfileDRA`, `inferencePriorityField`. **Done** (`b610167`). Gate them on values flags where a component exists (`dataRegistry` needs `data.dataRegistry` in the DSC) |
| 3.5 | Deprecations that do not touch us today | FMS Guardrails removed (we use NeMo), NeMo `MCPGatewayConfig` removed, WVA removed (KEDA instead), Intel Gaudi deprecated, five workbench images deprecated (TrustyAI CPU and the ROCm ones), Python index moved to `packages.redhat.com/api/pypi/public-rhai/rhoai/3.6/`. `grep` found none of them in this repo |
| 3.6 | `ExternalProvider` with GCP OAuth2 or AWS SigV4 | Fails to reconcile in 3.6. Not used here; relevant for the Gemini work in rhoai-agentic |

## 4. Order of work

1. Commit what is pending on `main`: the console dashboard (`15-observability`), the 3.6 dashboard flags, `testing/08-maas-usage`, `docs/metrics-catalog.md`, and the agent-sandbox dependency when its author is done.
2. DSC v3 (1.1 and 1.2) in its own commit, with `rhai-cli lint` and the live diff above, then an Argo CD sync and a check that the DSC stays `Ready` and `Synced`.
3. Wording (1.4), the Kuadrant job comment (2.3) and the known issues (3.2) in a docs commit.
4. Re-run `testing/08-maas-usage/maas-usage-test.sh` and answer 3.1.
5. rhoai-serving on `ClusterServingRuntime` (2.1), in that repo.
6. NetworkPolicy review (2.2).
