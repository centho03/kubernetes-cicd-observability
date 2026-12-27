#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${REPO_ROOT}/scripts/versions.env"

# 0. Fail fast if JENKINS_VERSION drifted from manifests/cicd/jenkins.yaml
if ! grep -q "localhost:5000/jenkins:${JENKINS_VERSION}" "${REPO_ROOT}/manifests/cicd/jenkins.yaml"; then
  echo "Error: manifests/cicd/jenkins.yaml does not match JENKINS_VERSION=${JENKINS_VERSION} in scripts/versions.env" >&2
  exit 1
fi

echo "==> 1/9 Starting Minikube cluster..."
minikube start \
  --driver=kvm2 \
  --cpus=6 --memory=9216 --disk-size=40g \
  --container-runtime=docker \
  --cni=calico \
  --extra-config=controller-manager.bind-address=0.0.0.0 \
  --extra-config=scheduler.bind-address=0.0.0.0

CURRENT_CTX="$(kubectl config current-context)"
if [[ "$CURRENT_CTX" != "minikube" ]]; then
  echo "Error: kubectl context is '$CURRENT_CTX', expected 'minikube'." >&2
  exit 1
fi

echo "==> 2/9 Enabling Minikube addons..."
minikube addons enable ingress
minikube addons enable registry
minikube addons enable metrics-server

kubectl -n kube-system rollout status deploy/registry --timeout=180s
kubectl -n ingress-nginx rollout status deploy/ingress-nginx-controller --timeout=180s

echo "==> 3/9 Creating namespaces..."
kubectl apply -f "${REPO_ROOT}/manifests/namespaces/namespaces.yaml"

echo "==> 4/9 Checking required secrets..."
SECRETS_MISSING=false
for pair in "cicd/jenkins-admin" "cicd/git-credentials" "monitoring/grafana-admin" "monitoring/alertmanager-discord"; do
  ns="${pair%/*}"
  name="${pair#*/}"
  if ! kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
    SECRETS_MISSING=true
    break
  fi
done

if [[ "$SECRETS_MISSING" == "true" ]]; then
  "${REPO_ROOT}/scripts/create-secrets.sh"
else
  echo "    All 4 secrets already exist; skipping create-secrets.sh."
fi

echo "==> 5/9 Building and pushing images to in-cluster registry..."
minikube image build -t localhost:5000/backend:0.1.0 --build-opt=build-arg=APP_VERSION=0.1.0 "${REPO_ROOT}/app/backend"
minikube image build -t localhost:5000/frontend:0.1.0 "${REPO_ROOT}/app/frontend"
minikube image build -t "localhost:5000/jenkins:${JENKINS_VERSION}" --build-opt="build-arg=JENKINS_VERSION=${JENKINS_VERSION}" "${REPO_ROOT}/cicd/jenkins"
minikube image build -t stress-ng:local "${REPO_ROOT}/tests/stress"

minikube ssh -- docker push localhost:5000/backend:0.1.0
minikube ssh -- docker push localhost:5000/frontend:0.1.0
minikube ssh -- docker push "localhost:5000/jenkins:${JENKINS_VERSION}"

echo "==> 6/9 Installing/upgrading kube-prometheus-stack (creates monitoring CRDs first)..."
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
helm repo add fluent https://fluent.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update >/dev/null

helm upgrade --install kps prometheus-community/kube-prometheus-stack \
  -n monitoring \
  --version "${KPS_CHART_VERSION}" \
  -f "${REPO_ROOT}/manifests/monitoring/kube-prometheus-stack-values.yaml"

echo "==> 7/9 Applying Kubernetes manifests..."
# Storage (static Jenkins PV only — never apply throwaway test-pvc.yaml)
kubectl apply -f "${REPO_ROOT}/manifests/storage/jenkins-pv.yaml"

# App, CI/CD, Monitoring dashboards & alert rules
kubectl apply -f "${REPO_ROOT}/manifests/backend/"
kubectl apply -f "${REPO_ROOT}/manifests/frontend/"
# [Extra] HPA keeps the frontend between 2 and 5 pods based on CPU
kubectl apply -f "${REPO_ROOT}/manifests/autoscaling/"
kubectl apply -f "${REPO_ROOT}/manifests/cicd/"
kubectl apply -f "${REPO_ROOT}/manifests/monitoring/dashboards/"
kubectl apply -f "${REPO_ROOT}/manifests/monitoring/alerts/"

# Logging core (Elasticsearch + Kibana)
kubectl apply -f "${REPO_ROOT}/manifests/logging/elasticsearch.yaml"
kubectl apply -f "${REPO_ROOT}/manifests/logging/kibana.yaml"

echo "    Waiting for Elasticsearch StatefulSets before running es-setup Job..."
kubectl -n logging rollout status statefulset/es-master --timeout=240s
kubectl -n logging rollout status statefulset/es-data --timeout=240s

kubectl -n logging delete job es-setup --ignore-not-found
kubectl apply -f "${REPO_ROOT}/manifests/logging/es-setup-job.yaml"
kubectl -n logging wait --for=condition=complete job/es-setup --timeout=120s

# Logging Helm charts (Fluent Bit + Elasticsearch exporter)
helm upgrade --install fluent-bit fluent/fluent-bit \
  -n logging \
  --version "${FLUENT_BIT_CHART_VERSION}" \
  -f "${REPO_ROOT}/manifests/logging/fluent-bit-values.yaml"

helm upgrade --install es-exporter prometheus-community/prometheus-elasticsearch-exporter \
  -n logging \
  --version "${ES_EXPORTER_CHART_VERSION}" \
  -f "${REPO_ROOT}/manifests/logging/es-exporter-values.yaml"

# Security (LimitRanges, ResourceQuotas, NetworkPolicies)
kubectl apply -f "${REPO_ROOT}/manifests/security/"

echo "==> 8/9 Waiting for core workloads to become ready..."
kubectl -n app rollout status deploy/backend --timeout=180s
kubectl -n app rollout status deploy/frontend --timeout=180s
kubectl -n cicd rollout status deploy/jenkins --timeout=240s
kubectl -n monitoring rollout status deploy/kps-grafana --timeout=240s
kubectl -n logging rollout status deploy/kibana --timeout=300s

echo "==> 9/9 Importing Kibana dashboards..."
MINIKUBE_IP="$(minikube ip)"
curl -sf --retry 10 --retry-delay 5 \
  --resolve "kibana.k8s-observability.test:80:${MINIKUBE_IP}" \
  -X POST "http://kibana.k8s-observability.test/api/saved_objects/_import?overwrite=true" \
  -H "kbn-xsrf: true" \
  --form "file=@${REPO_ROOT}/manifests/logging/kibana/dashboards.ndjson" >/dev/null

echo ""
echo "Kubernetes CI/CD & Observability is ready!"
echo ""
echo "Ensure your /etc/hosts contains:"
echo "  ${MINIKUBE_IP} app.k8s-observability.test grafana.k8s-observability.test prometheus.k8s-observability.test alertmanager.k8s-observability.test kibana.k8s-observability.test jenkins.k8s-observability.test"
echo ""
echo "URLs:"
echo "  App:          http://app.k8s-observability.test"
echo "  Jenkins:      http://jenkins.k8s-observability.test"
echo "  Grafana:      http://grafana.k8s-observability.test"
echo "  Prometheus:   http://prometheus.k8s-observability.test"
echo "  Alertmanager: http://alertmanager.k8s-observability.test"
echo "  Kibana:       http://kibana.k8s-observability.test"
