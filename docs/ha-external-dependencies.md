# External dependencies for a highly available setup

What each component that this repo deploys needs from outside the cluster (or from a platform service) to run in high availability. The **Today** column is what the repo does for a demo cluster: most stateful pieces run as a single in-cluster pod with a block PVC, which is a single point of failure. **For HA** is what to provide instead.

Checked against RHOAI 3.6 on 2026-12-17: the chart values, the rendered manifests and the live CRDs. Rows marked *(verify)* come from the component's general documentation, not from a check on this cluster.

## Shared platform services

| Service | Used by | Notes |
|---|---|---|
| **PostgreSQL 14+** (managed or an HA operator such as Crunchy) | MaaS, Model Registry, EvalHub, MLflow, Keycloak, Feature Store registry | One instance with a database per component is fine. Plan backups and TLS (`sslmode=require`) |
| **S3-compatible object storage** (ODF/NooBaa, S4/Ceph RGW, AWS S3...) | MaaS usage logs (Loki), MLflow artifacts, Pipelines artifacts, model weights, Tempo traces | Today: S4 in the cluster (`addons/s3-bucket`). The RHOAI usage-logs LokiStack accepts **only `type: s3`** (no Azure Blob or GCS) |
| **MySQL/MariaDB** | AI Pipelines (DSPA) | Pipelines do not take PostgreSQL |
| **Redis** | Limitador (shared rate-limit counters) | Only needed when Limitador runs more than one replica |
| **Block storage class** (`gp3-csi` here) | Prometheus, Loki ingesters, Tempo (pv), workbenches, the in-cluster databases | Zone-aware; a RWO volume does not move across zones |
| **RWX storage class** (ODF CephFS, EFS...) | Shared model cache (`LocalModelNamespaceCache.pvcRef`), shared workbench data | Not used today |
| **Container registry** | OCI model images (`oci://` model URIs), custom workbench and runtime images | Quay or the internal registry |
| **Extra load balancer IP** (MetalLB on bare metal or on-premises, the cloud load balancer elsewhere) | MaaS gateways (`maas-default-gateway`, one more per tenant) | Exposes each Gateway directly as a `LoadBalancer` Service, without going through the OpenShift router. Today: ClusterIP plus a passthrough Route (`cm-maas-service-override.yaml`). The chart has the MetalLB pool (`metalLB.enabled`, `templates/03-metalLB`, limited to `openshift-ingress`), but `rhoai-dependencies` does not install the MetalLB operator |
| **OIDC identity provider** (Red Hat build of Keycloak, supported, or the customer's corporate IdP) | MaaS external OIDC authentication and per-tenant identity (`AITenant`), so that API keys belong to users who are not OpenShift users | Today: the Red Hat build of Keycloak operator (`rhbk-operator`, `stable-v26.6`) from the `keycloak` Argo CD app (keycloak-playground repo), used by the `maas-keycloak` tenant. For HA: `instances: 2+` and an external PostgreSQL |

## Per component

| Component | Today | For HA | Where it is set |
|---|---|---|---|
| **Models-as-a-Service: API keys** | PostgreSQL 15 Deployment, 1 replica, 20Gi PVC (`rhoai-maas-db`) | External **PostgreSQL 14+** (RHOAI documents it as required and does not provide it). Set `modelsAsService.postgresql.enabled: false` and create the `maas-db-config` Secret in `redhat-ai-gateway-infra` | `templates/11-maas/1-db`, `values.yaml` `modelsAsService.postgresql` |
| **MaaS: rate and token limits** (Limitador) | In-memory counters, 1 replica | **Redis** in `Limitador.spec.storage` so that several replicas share the counters. With memory storage, a restart resets the counters and each replica counts on its own | `rhoai-dependencies/operator-rhcl` (Limitador is created by Kuadrant) |
| **MaaS: auth** (Authorino) | Stateless, 1 replica | Nothing external. More replicas | `rhoai-dependencies/operator-rhcl` |
| **MaaS: usage logs** (LokiStack) | `1x.demo` on S4 bucket `maas-usage-logs`, 1 ingester (replication factor 1) | **S3 bucket** + block PVCs. Size `1x.small` or larger for replication (the demo size loses logs when its ingester restarts) | `templates/11-maas/3-observability`, `values.yaml` `modelsAsService.usageLogs` |
| **MaaS: Keycloak tenant** (Technology Preview) | Keycloak, 1 instance, in-cluster PostgreSQL (`postgresql-db`) | External **PostgreSQL** and `instances: 2+` | `keycloak` Argo CD app (outside this chart) |
| **Model Registry** (`local`) | Operator-generated PostgreSQL (`postgres.generateDeployment: true`), 5Gi PVC | External **PostgreSQL or MySQL** referenced from the `ModelRegistry` CR *(verify the fields for 3.6)* | `templates/07-model-registry/ModelRegistry-local.yaml` |
| **AI hub catalog** (models, MCP, agents) | Operator-managed, PostgreSQL on `emptyDir` | Nothing: the database is rebuilt from the catalog image at each start | Created by the DSC (`aiHub`) |
| **MLflow** | SQLite on a 10Gi RWO PVC (`backendStoreUri: sqlite:////mlflow/mlflow.db`); artifacts on S3 (S4 bucket `mlflow`) | External **PostgreSQL** as `backendStoreUri` (SQLite allows one writer, one pod) + **S3** for artifacts | `templates/09-mlflow/MLflow.yaml`, `values.yaml` `mlflow` |
| **EvalHub** | PostgreSQL 15 Deployment, 1 replica, 10Gi PVC (`rhoai-evalhub-db`) | External **PostgreSQL** (`spec.database.secret` with a `db-url`) | `templates/12-evalhub`, `values.yaml` `evalHub.postgresql` |
| **Feature Store** (Feast `sample`) | `local` template: file and SQLite stores in the pod, no PVC | Registry in **PostgreSQL** (SQL registry); online store in **Redis or PostgreSQL**; offline store on **S3** or a warehouse *(verify the supported stores for 3.6)* | `templates/08-feature-store`, `values.yaml` `featureStore` |
| **AI Pipelines** (DSPA `rhoai-playground`) | Operator-deployed MariaDB (10Gi PVC) + external S3 | External **MySQL/MariaDB** (`spec.database.externalDB`) + **S3** (`spec.objectStorage.externalStorage`) | `rhoai-playground-env` Argo CD app (outside this chart) |
| **Model serving** (KServe, llm-d, NIM) | Models from S3, OCI or Hugging Face (rhoai-serving repo) | **S3 or a container registry** reachable from every node; optional **RWX** PVC for the shared model cache. Replicas per model | rhoai-serving |
| **Observability: metrics** (Prometheus of the DSCI) | 1 replica, 5Gi PVC, 90 days | `replicas: 2` and a bigger PVC (block); or export to an external store (`metrics.exporters`) | `templates/11-maas/3-observability/DSCInitialization.yaml` |
| **Observability: traces** (Tempo) | `backend: pv` | `backend: s3` (or `gcs`) with a bucket | same DSCI |
| **Kueue, hardware profiles, DRA, Kubeflow Trainer** | Configuration only | Nothing external | `templates/04-kueue`, `05-hardware-profiles`, `06-dra`, `13-training` |
| **Workbenches** | One RWO PVC per workbench | Block storage (or RWX for shared data); back up the PVCs | Created per project |

## Notes

- The two `PostgreSQL` Deployments of this chart (`rhoai-maas-db`, `rhoai-evalhub-db`) are for demos: a single pod, a default password in `values.yaml` and no backups. Both components already have a switch to use an external database instead.
- Credentials in `values.yaml` (S4 keys, database passwords) are demo values. For a real install move them to a secret manager (External Secrets, Vault).
- Stateless controllers and operators (Authorino, the MaaS controller and API, the RHOAI operators) need no external store; HA for them is replicas and pod disruption budgets.
