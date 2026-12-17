#!/bin/bash

set -e

#####################################
# Set your environment variables here
#####################################

CREATE_GPU_MACHINESETS=true
GPU_NODE_COUNT=0  # Total GPU nodes to distribute across AZs (a, b, c)
INSTALL_SILO=false  # Optional S3 server (MinIO fork). S4 is the default S3 backend
INSTALL_ODF=false
INSTALL_MONITORING=true
INSTALL_GRAFANA=true
INSTALL_LANGFUSE=false
INSTALL_PIPELINES=true
INSTALL_COST_MANAGEMENT=false  # Uploads usage to console.redhat.com (needs internet and a Red Hat account)
INSTALL_S4=true
INSTALL_KEYCLOAK=true  # Keycloak with the MaaS realm and the second MaaS tenant that authenticates against it (Technology Preview)
INSTALL_NIM=true  # NVIDIA NIM platform: rhoai-nim-models project, queues and claim templates (the Account and NGC secrets are in github.com/alvarolop/rhoai-nim)
CREATE_RHOAI_ENV=true
AWS_GPU_INSTANCE=g6.2xlarge
AWS_DEFAULT_REGION=eu-central-1
AMI_ID=""  # Empty: the AMI of the cluster's worker MachineSets (the RHCOS image of this OCP version)

# Define the required memory
REQUIRED_MEMORY_Gi="70"

#####################################
## Do not modify anything from this line
#####################################

# Countdown that can be skipped by pressing 'q'. Usage: countdown_with_skip <seconds>
countdown_with_skip() {
  local secs=$1
  local i=$secs key
  while [[ $i -gt 0 ]]; do
    echo -ne "\t⏰ Time left: $i seconds. Press q to skip.\r"
    read -t 1 -n 1 key 2>/dev/null || true
    [[ "${key,,}" == "q" ]] && { echo -ne "\n\t⏭️  Skipped.\n"; return; }
    sleep 1
    i=$((i - 1))
  done
  echo -ne "\n"
}

# Wait up to N seconds; return 0 if user presses 'q' (skip), 1 when full wait completed. Usage: wait_with_skip <seconds>
wait_with_skip() {
  local n=$1
  local i=0 key
  while [[ $i -lt $n ]]; do
    read -t 1 -n 1 key 2>/dev/null || true
    [[ "${key,,}" == "q" ]] && return 0
    sleep 1
    i=$((i + 1))
  done
  return 1
}

# Print feature toggles and GPU config
echo -e "\n===================="
echo -e "FEATURE TOGGLES & CONFIG:"
echo -e " * CREATE_GPU_MACHINESETS: $CREATE_GPU_MACHINESETS"
echo -e " * GPU_NODE_COUNT: $GPU_NODE_COUNT"
echo -e " * AWS_GPU_INSTANCE: $AWS_GPU_INSTANCE"
echo -e " * AWS_GPU_AMI_ID: ${AMI_ID:-not set}"
echo -e " * INSTALL_SILO: $INSTALL_SILO"
echo -e " * INSTALL_ODF: $INSTALL_ODF"
echo -e " * INSTALL_MONITORING: $INSTALL_MONITORING"
echo -e " * INSTALL_GRAFANA: $INSTALL_GRAFANA"
echo -e " * INSTALL_PIPELINES: $INSTALL_PIPELINES"
echo -e " * INSTALL_COST_MANAGEMENT: $INSTALL_COST_MANAGEMENT"
echo -e " * INSTALL_LANGFUSE: $INSTALL_LANGFUSE"
echo -e " * INSTALL_S4: $INSTALL_S4"
echo -e " * INSTALL_KEYCLOAK: $INSTALL_KEYCLOAK"
echo -e " * INSTALL_NIM: $INSTALL_NIM"
echo -e " * CREATE_RHOAI_ENV: $CREATE_RHOAI_ENV"
echo -e " * REQUIRED_MEMORY_Gi: $REQUIRED_MEMORY_Gi"
echo -e "====================\n"

# Check if the user is logged in 
if ! oc whoami &> /dev/null; then
    echo -e "❌ Check. You are not logged out. Please log in and run the script again."
    exit 1
else
    echo -e "✅ Check. You are correctly logged in. Continue..."
    if ! oc project &> /dev/null; then
        echo -e "📂 Current project does not exist, moving to project Default."
        oc project default 
    fi
fi

# Base domain of the cluster. The ConsoleLinks are composed from it instead of reading the Routes, which may not exist yet
CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}')


# Get non-tainted nodes
# oc get nodes -o go-template='{{range .items}}{{if not .spec.taints }}{{.metadata.name}}{{"\n"}}{{end}}{{end}}'

AVAILABLE_MEMORY=$(oc get nodes -o go-template='{{range .items}}{{if not .spec.taints }}{{.status.allocatable.memory}}{{"\n"}}{{end}}{{end}}' | sed 's/Ki$//' | paste -sd+ | bc)

# Convert the available memory to Gi
AVAILABLE_MEMORY_Gi=$(echo "scale=2; $AVAILABLE_MEMORY / (1024 * 1024)" | bc)

# Check if there is enough memory
if (( $(echo "$AVAILABLE_MEMORY_Gi < $REQUIRED_MEMORY_Gi" | bc -l) )); then
    echo "⚠️  Not enough memory available in untainted worker nodes. Required: $REQUIRED_MEMORY, Available: $(echo "$AVAILABLE_MEMORY_Gi Gi")"
    read -p "🤔 Proceed? (y/n): " -n 1 -r; echo
    [[ $REPLY =~ ^[Yy]$ ]] || { echo "🚪 Exiting due to insufficient memory."; exit 1; }
    echo "🚀 Proceeding despite insufficient memory..."
else
    echo "💪 Enough memory available. Proceeding with the script..."
    # Rest of your script here
fi

echo -e "\n🖥️ =================="
echo -e "🖥️ =    GPU INFRA   ="
echo -e "🖥️ ==================\n"

if [[ "$CREATE_GPU_MACHINESETS" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
    # Distribute GPU_NODE_COUNT across AZs: a gets extra first, then b, then c
    REPLICAS_A=$(( (GPU_NODE_COUNT + 2) / 3 ))
    REPLICAS_B=$(( (GPU_NODE_COUNT + 1) / 3 ))
    REPLICAS_C=$(( GPU_NODE_COUNT / 3 ))

    AMI_ID=${AMI_ID:-$(oc get machineset -n openshift-machine-api -o jsonpath='{.items[0].spec.template.spec.providerSpec.value.ami.id}')}
    echo "🎯 Adding $GPU_NODE_COUNT GPU node(s) to the cluster (AZ a: $REPLICAS_A, b: $REPLICAS_B, c: $REPLICAS_C)"

    oc process -f addons/ocp-nodes/MachineSet-gpu-worker.yaml \
        -p INFRASTRUCTURE_ID=$(oc get -o jsonpath='{.status.infrastructureName}{"\n"}' infrastructure cluster) \
        -p REGION="$AWS_DEFAULT_REGION" \
        -p AMI_ID="$AMI_ID" \
        -p INSTANCE_TYPE="$AWS_GPU_INSTANCE" -p AZ="a" -p REPLICAS=$REPLICAS_A | \
        oc apply -n openshift-machine-api -f -

    oc process -f addons/ocp-nodes/MachineSet-gpu-worker.yaml \
        -p INFRASTRUCTURE_ID=$(oc get -o jsonpath='{.status.infrastructureName}{"\n"}' infrastructure cluster) \
        -p REGION="$AWS_DEFAULT_REGION" \
        -p AMI_ID="$AMI_ID" \
        -p INSTANCE_TYPE="$AWS_GPU_INSTANCE" -p AZ="b" -p REPLICAS=$REPLICAS_B | \
        oc apply -n openshift-machine-api -f -

    oc process -f addons/ocp-nodes/MachineSet-gpu-worker.yaml \
        -p INFRASTRUCTURE_ID=$(oc get -o jsonpath='{.status.infrastructureName}{"\n"}' infrastructure cluster) \
        -p REGION="$AWS_DEFAULT_REGION" \
        -p AMI_ID="$AMI_ID" \
        -p INSTANCE_TYPE="$AWS_GPU_INSTANCE" -p AZ="c" -p REPLICAS=$REPLICAS_C | \
        oc apply -n openshift-machine-api -f -

    echo -e "\n⚠️  Remember, those nodes are tainted with 'nvidia.com/gpu:NoSchedule' by default. Modify the template or update the node definition if you want to run normal workloads"
else
    echo "⏭️  Skip creation of NVIDIA gpu nodes..."
fi

if [[ "$INSTALL_ODF" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    # Precheck to ensure there are at least 3 worker nodes without taints for GPU
    echo -e "\n🔍 Precheck: Ensuring there are at least 3 non-GPU worker nodes available..."
    non_gpu_worker_count=$(oc get nodes -l node-role.kubernetes.io/worker --template '{{range .items}}{{if not .spec.taints}}{{.metadata.name}}{{"\n"}}{{else}}{{range .spec.taints}}{{if ne .key "nvidia.com/gpu"}}{{.}}{{end}}{{end}}{{end}}{{end}}' | wc -l)
    if [ "$non_gpu_worker_count" -lt 3 ]; then
        echo "❌ Error: At least 3 non-GPU worker nodes are required. Only $non_gpu_worker_count available."
        echo "📈 Scale up your cluster!"
        exit 1
    else 
        echo "✅ Pass: There are $non_gpu_worker_count non-GPU worker nodes are required available."
    fi
fi

echo -e "\n🛠️ ====================="
echo -e "🛠️ = Install Operators ="
echo -e "🛠️ =====================\n"

echo -e "1️⃣ Trigger the ArgoCD application to install the operators"
oc apply -f application-rhoai-dependencies.yaml


echo -e "\n2️⃣ Wait 20 seconds for Subscriptions to be applied"
countdown_with_skip 20

# # Wait for all operators to be in 'Succeeded' state
# echo -e "\n3️⃣ Waiting for all operators to be in 'Succeeded' state..."
# until [[ -z $(oc get csv --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' 2>/dev/null | grep -v "Succeeded" 2>/dev/null || true) ]]; do
#     echo "⏳ Some operators are not in 'Succeeded' state, retrying in 10 seconds... (press q to skip)"
#     oc get csv --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' 2>/dev/null | grep -v "Succeeded" 2>/dev/null || true
#     wait_with_skip 10 && break
# done
echo -e "\t✅ All operators are in 'Succeeded' state."

# Disabled: https://github.com/rh-ecosystem-edge/console-plugin-nvidia-gpu/issues/71
echo -e "\t🎮 Enable the NVIDIA GPU Console Plugin to view metrics in the Cluster Overview."
oc apply -f application-console-plugin-nvidia-gpu.yaml
echo -e "\t🎮 NVIDIA GPU Console Plugin is deployed."
# Only patch if the plugin is not already enabled
if ! oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins}' | grep -q "console-plugin-nvidia-gpu"; then
    oc patch consoles.operator.openshift.io cluster --patch '[{"op": "add", "path": "/spec/plugins/-", "value": "console-plugin-nvidia-gpu" }]' --type=json
else
    echo -e "\tℹ️  NVIDIA GPU Console Plugin already enabled, skipping patch."
fi


echo -e "\n📊 ====================="
echo -e "📊 =   Observability   ="
echo -e "📊 =====================\n"

if [[ "$INSTALL_MONITORING" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    echo -e "\n🏷️  Label all non-gpu worker nodes for simplicity. Not for production use"
    for node in $(oc get nodes -l node-role.kubernetes.io/worker -o name); do
        # Check if the node does not have a GPU-related label or resource
        if ! oc describe $node | grep -q "nvidia.com/gpu"; then
            # Label the node as a non-GPU worker
            oc label $node node-role.kubernetes.io/infra=
        fi
    done

    echo -e "\t📈 Enable User Workload monitoring for TrustAI."
    oc apply -f https://raw.githubusercontent.com/alvarolop/quarkus-observability-app/refs/heads/main/apps/application-ocp-monitoring.yaml

else
    echo -e "\n⏭️  Skip Monitoring configuration..."
fi

if [[ "$INSTALL_GRAFANA" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
    echo -e "1️⃣ Trigger the ArgoCD application to deploy Grafana"
    oc apply -f https://raw.githubusercontent.com/alvarolop/quarkus-observability-app/refs/heads/main/apps/application-grafana.yaml
    echo -e "\t✅ Grafana ArgoCD application applied."

    echo -e "\n2️⃣ Creating ConsoleLink for Grafana (Application Menu → Observability)"
    GRAFANA_HREF="https://grafana-route-grafana.apps.${CLUSTER_DOMAIN}"
    cat addons/grafana/ConsoleLink.yaml | GRAFANA_HREF=$GRAFANA_HREF envsubst | oc apply -f -
    echo -e "\t✅ ConsoleLink 'grafana' created (href: $GRAFANA_HREF)."
else
    echo "⏭️  Skip Grafana installation..."
fi

echo -e "\n🔧 ====================="
echo -e "🔧 =   OCP Pipelines   ="
echo -e "🔧 =====================\n"

if [[ "$INSTALL_PIPELINES" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    echo -e "\n🚰 Install the OCP Pipelines operator to load Kubeflow pipelines to RHOAI"
    oc apply -f application-ocp-pipelines.yaml
else
    echo -e "\n⏭️  Skip OCP Pipelines installation..."
fi 

echo -e "\n💰 ====================="
echo -e "💰 =  Cost Management  ="
echo -e "💰 =====================\n"

if [[ "$INSTALL_COST_MANAGEMENT" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    echo -e "\n💰 Install the Cost Management Metrics Operator (costs are viewed in console.redhat.com)"
    oc apply -f application-ocp-cost-management.yaml
else
    echo -e "\n⏭️  Skip Cost Management installation..."
fi

echo -e "\n🗂️ ======================"
echo -e "🗂️ = S3 Storage Backends ="
echo -e "🗂️ ======================\n"

if [[ "$INSTALL_SILO" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    SILO_NAMESPACE="silo"
    SILO_SERVICE_NAME="silo"
    SILO_ADMIN_USERNAME="silo"
    SILO_ADMIN_PASSWORD="silo12345"

    echo -e "--- Silo ---"
    echo -e "1️⃣ Trigger the ArgoCD application to install Silo instance"
    cat application-silo.yaml | \
    CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}') \
    SILO_NAMESPACE=$SILO_NAMESPACE \
    SILO_ADMIN_USERNAME=$SILO_ADMIN_USERNAME SILO_ADMIN_PASSWORD=$SILO_ADMIN_PASSWORD \
    envsubst | oc apply -f -

    echo -e "\n2️⃣ Wait 10 seconds for resources to be created"
    countdown_with_skip 10

    echo -e "\n3️⃣ Let's wait until all the pods are up and running"
    while oc get pods -n $SILO_NAMESPACE | grep -v "Running\|Completed\|NAME"; do echo "⏳ Waiting... (press q to skip)"; wait_with_skip 10 && break; done

    # Buckets live in S4 when it is installed; Silo only gets one as a fallback.
    if [[ "$CREATE_RHOAI_ENV" =~ ^([Tt]rue|[Yy]es|[1])$ ]] && [[ ! "$INSTALL_S4" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
        ./addons/s3-bucket/create-silo-s3-bucket.sh "$SILO_NAMESPACE" "$SILO_SERVICE_NAME"
    else
        echo "⏭️  Skip creation of RHOAI Playground environment Silo Bucket (S4 is the bucket backend)..."
    fi

else
    echo "⏭️  Skip installation of Silo..."
fi

# --- S4 (Super Simple Storage Service) ---
S4_NAMESPACE="s4"
S4_S3_ACCESS_KEY="s4admin"
S4_S3_SECRET_KEY="s4secret"
S4_S3_REGION="us-east-1"
S4_S3_ENDPOINT="http://localhost:7480"
# UI auth (required when auth.enabled=true; defaults aligned with S3 credentials)
S4_AUTH_USERNAME="${S4_AUTH_USERNAME:-s4admin}"
S4_AUTH_PASSWORD="${S4_AUTH_PASSWORD:-s4secret}"
S4_STORAGE_SIZE="10Gi"

if [[ "$INSTALL_S4" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    echo -e "\n--- S4 ---"
    echo -e "1️⃣ Trigger the ArgoCD application to install S4 instance"
    cat application-s4.yaml | \
    S4_NAMESPACE=$S4_NAMESPACE S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
    S4_S3_REGION=$S4_S3_REGION S4_AUTH_USERNAME=$S4_AUTH_USERNAME S4_AUTH_PASSWORD=$S4_AUTH_PASSWORD \
    S4_STORAGE_SIZE=$S4_STORAGE_SIZE \
    envsubst | oc apply -f -

    echo -e "\n2️⃣ Wait 10 seconds for resources to be created"
    countdown_with_skip 10

    echo -e "\n3️⃣ Waiting for S4 pod to be ready..."
    until oc get pods -n "$S4_NAMESPACE" --no-headers 2>/dev/null | grep -q Running; do echo "⏳ Waiting... (press q to skip)"; wait_with_skip 10 && break; done
    echo -e "\t✅ S4 is deployed in namespace $S4_NAMESPACE."

    echo -e "\n4️⃣ Creating ConsoleLink for S4 (Application Menu → OpenShift Self Managed Services)"
    S4_HREF="https://s4-${S4_NAMESPACE}.apps.${CLUSTER_DOMAIN}"
    cat addons/s4/ConsoleLink-s4.yaml | S4_HREF=$S4_HREF envsubst | oc apply -f -
    echo -e "\t✅ ConsoleLink 's4' created (href: $S4_HREF)."

    echo -e "\n5️⃣ Create the RHOAI Playground pipelines bucket and data connection in S4"
    if [[ "$CREATE_RHOAI_ENV" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
        S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
        ./addons/s3-bucket/create-s4-s3-bucket.sh "$S4_NAMESPACE" "s4" "$S4_S3_REGION"
    else
        echo "⏭️  Skip creation of RHOAI Playground environment S4 Bucket..."
    fi

    echo -e "\n6️⃣ Create the MLflow artifacts bucket in S4"
    S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
    ./addons/s3-bucket/create-s4-bucket.sh "$S4_NAMESPACE" "s4" "mlflow" "$S4_S3_REGION"

    echo -e "\n7️⃣ Create the MaaS usage-logs bucket in S4 (LokiStack of the usage dashboards)"
    S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
    ./addons/s3-bucket/create-s4-bucket.sh "$S4_NAMESPACE" "s4" "maas-usage-logs" "$S4_S3_REGION"

else
    echo "⏭️  Skip installation of S4..."
fi

echo -e "\n💾 ======================"
echo -e "💾 =  ODF Installation  ="
echo -e "💾 ======================\n"

if [[ "$INSTALL_ODF" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then

    echo -e "\n1️⃣ Label all non-GPU worker nodes to storage nodes for simplicity. Not for production use"
    for node in $(oc get nodes -l node-role.kubernetes.io/worker -o name | grep -v "gpu-worker"); do
        oc label $node cluster.ocs.openshift.io/openshift-storage=""
        oc label $node node-role.kubernetes.io/infra=""
    done

    echo -e "\n2️⃣ Trigger the ArgoCD application to install ODF and create the Multicloud Object Gateway"
    oc apply -f application-ocp-odf.yaml

    echo -e "\n3️⃣ Enable the console plugin..."
    if oc get console.operator.openshift.io cluster -o template='{{.spec.plugins}}' | grep odf-console &> /dev/null; then
        echo -e "\t✅ Checked. The logging plugin was already enabled."
    else
        echo -e "\t🔧 Checked. The logging plugin was not enabled. Enabling..."
        oc patch console.operator.openshift.io cluster --type json \
        --patch '[{"op": "add", "path": "/spec/plugins/-", "value": "odf-console"}]'
    fi

    echo -e "\n4️⃣ Waiting for StorageCluster and components to be ready..."
    until [[ "$(oc get storagecluster ocs-storagecluster -n openshift-storage -o jsonpath='{.status.phase}')" == "Ready" && \
            #  "$(oc get cephcluster -n openshift-storage -o jsonpath='{.items[0].status.ceph.health}')" == "HEALTH_OK" && \
            "$(oc get noobaa noobaa -n openshift-storage -o jsonpath='{.status.phase}')" == "Ready" ]]; do
        echo "⏳ Waiting for StorageCluster and components to be fully ready... (press q to skip)"
        wait_with_skip 30 && break
    done
    echo "✅ StorageCluster is ready and all components are healthy."
else
    echo "⏭️  Skip installation of ODF..."
fi

echo -e "\n🚀 ==================="
echo -e "🚀 = GPU NODES READY ="
echo -e "🚀 ===================\n"

if [[ "$CREATE_GPU_MACHINESETS" =~ ^([Tt]rue|[Yy]es|[1])$ ]] && [[ "$GPU_NODE_COUNT" -gt 0 ]]; then
    echo "🔍 This script waits until there is at least one node discovered as NVIDIA GPU node by the Node Feature Discovery Operator."
    echo "🔎 It checks every 15 seconds to see if nodes with the feature.node.kubernetes.io/pci-10de.present=true label are available."
    echo "💡 0x10de is the PCI vendor ID that is assigned to NVIDIA."
    # https://docs.nvidia.com/datacenter/cloud-native/openshift/24.6.2/install-nfd.html#verify-that-the-node-feature-discovery-operator-is-functioning-correctly

    while [[ $(oc get nodes -l feature.node.kubernetes.io/pci-10de.present=true -o go-template='{{ len .items }}') -eq 0 ]]; do
    echo "⏳ No nodes found, waiting... (press q to skip)"
    wait_with_skip 15 && break
    done
    echo "🎉 Nodes found!"
else
    echo "⏭️  Skip waiting for NVIDIA gpu nodes..."
fi

echo -e "\n🔐 ======================"
echo -e "🔐 =  Keycloak (MaaS)   ="
echo -e "🔐 ======================\n"

# The MaaS realm is also what turns on the second MaaS tenant: the namespace for its models in the RHOAI installation below
# (modelsAsService.keycloak) and the tenant itself in its own Application (application-maas-keycloak.yaml), after the RHOAI installation
if [[ "$INSTALL_KEYCLOAK" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
    MAAS_KEYCLOAK_ENABLED=true

    echo -e "1️⃣ Trigger the ArgoCD application to install Keycloak with the MaaS realm (github.com/alvarolop/keycloak-playground)"
    cat application-keycloak.yaml | \
    CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}') \
    envsubst | oc apply -f -

    echo -e "\n2️⃣ Waiting for the Keycloak route created by the operator..."
    until oc get route -n keycloak -l 'app=keycloak' -o name 2>/dev/null | grep -q route; do echo "⏳ Waiting... (press q to skip)"; wait_with_skip 10 && break; done
    KEYCLOAK_HOST=$(oc get route -n keycloak -l 'app=keycloak' -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)
    echo -e "\t✅ Keycloak: https://${KEYCLOAK_HOST:-<pending>} (realm maas, users support-lead, support-agent, eng-lead, eng-dev, outsider: password = username)"
else
    MAAS_KEYCLOAK_ENABLED=false
    echo "⏭️  Skip installation of Keycloak..."
fi

echo -e "\n🤖 ======================"
echo -e "🤖 = RHOAI Installation ="
echo -e "🤖 ======================\n"

echo -e "\n🚀 Trigger the ArgoCD application to install RHOAI instance"
# MLflow stores its artifacts in the S4 bucket created above, or on its PVC when S4 is not installed
if [[ "$INSTALL_S4" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then MLFLOW_S3_ENABLED=true; else MLFLOW_S3_ENABLED=false; fi
if [[ "$INSTALL_NIM" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then NIM_ENABLED=true; else NIM_ENABLED=false; fi
cat application-rhoai-installation.yaml | \
CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}') \
MLFLOW_S3_ENABLED=$MLFLOW_S3_ENABLED S4_NAMESPACE=$S4_NAMESPACE S4_S3_REGION=$S4_S3_REGION \
S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
MAAS_KEYCLOAK_ENABLED=$MAAS_KEYCLOAK_ENABLED NIM_ENABLED=$NIM_ENABLED \
envsubst | oc apply -f -

echo -e "\n⏰ Wait 15 seconds for resources to be created"
countdown_with_skip 15

echo -e "⏳ Waiting until all the pods are up and running"
while oc get pods -n redhat-ods-applications | grep -v "Running\|Completed\|NAME"; do echo "⏳ Waiting... (press q to skip)"; wait_with_skip 10 && break; done

echo -e "\n🎉 You should be able now to access the RHOAI dashboard"

echo "💡 If you access the RHOAI dashboard > Settings > Cluster Settings and any of the model servings are not available, try restarting the dashboard pods:"
echo -e "\t🔄 oc delete pods -l app=rhods-dashboard -n redhat-ods-applications"


echo -e "\n🛠️ =========================="
echo -e "🛠️ = Post Install utilities ="
echo -e "🛠️ ==========================\n"

if [[ "$CREATE_RHOAI_ENV" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
    echo -e "🎮 Trigger the ArgoCD application to deploy the RHOAI Playground environment"
    cat application-rhoai-playground-env.yaml | \
    S4_NAMESPACE=$S4_NAMESPACE S4_S3_REGION=$S4_S3_REGION \
    envsubst | oc apply -f -
else
    echo "⏭️  Skip creation of RHOAI Playground environment..."
fi

if [[ "$MAAS_KEYCLOAK_ENABLED" == "true" ]]; then
    echo -e "🔐 Trigger the ArgoCD application of the second MaaS tenant (AITenant maas-keycloak, own Gateway, Keycloak sign-in)"
    cat application-maas-keycloak.yaml | \
    CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}') \
    envsubst | oc apply -f -
else
    echo "⏭️  Skip the second MaaS tenant (requires INSTALL_KEYCLOAK)..."
fi

if [[ "$INSTALL_LANGFUSE" =~ ^([Tt]rue|[Yy]es|[1])$ ]] && [[ "$INSTALL_S4" =~ ^([Tt]rue|[Yy]es|[1])$ ]]; then
    echo "🚀 Installing Langfuse via ArgoCD application (S3 backend: S4)"
    S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
    ./addons/s3-bucket/create-s4-bucket.sh "$S4_NAMESPACE" "s4" "langfuse" "$S4_S3_REGION"
    cat application-langfuse.yaml | \
    CLUSTER_DOMAIN=$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}') \
    S4_NAMESPACE=$S4_NAMESPACE S4_S3_REGION=$S4_S3_REGION \
    S4_S3_ACCESS_KEY=$S4_S3_ACCESS_KEY S4_S3_SECRET_KEY=$S4_S3_SECRET_KEY \
    envsubst | oc apply -f -
else
    echo "⏭️  Skip installation of Langfuse (requires INSTALL_LANGFUSE and INSTALL_S4 enabled)..."
fi

echo -e "\n💡 To use GPU nodes, increase the AWS EC2 quota for Running On-Demand G and VT instances, then wait until AWS approves the request (Status: PENDING → approved):"
echo -e "\taws service-quotas request-service-quota-increase \\"
echo -e "\t    --service-code ec2 \\"
echo -e "\t    --quota-code L-DB2E81BA \\"
echo -e "\t    --desired-value 32 \\"
echo -e "\t    --region $AWS_DEFAULT_REGION"
echo "🔍 Check the current quota value with:"
echo -e "\taws service-quotas get-service-quota \\"
echo -e "\t    --service-code ec2 \\"
echo -e "\t    --quota-code L-DB2E81BA \\"
echo -e "\t    --region $AWS_DEFAULT_REGION \\"
echo -e "\t    --query \"Quota.Value\""

echo "🎊 That's all!! RHOAI should be up and running!! :)"
