#!/usr/bin/env bash
set -euo pipefail

# Safety check: refuse to run if kubectl is not pointing at minikube
CURRENT_CTX="$(kubectl config current-context)"
if [[ "$CURRENT_CTX" != "minikube" ]]; then
  echo "Error: kubectl context is '$CURRENT_CTX', expected 'minikube'." >&2
  exit 1
fi

prompt_required() {
  local label="$1"
  local secret_mode="$2" # "silent" or "visible"
  local value=""
  while [[ -z "$value" ]]; do
    if [[ "$secret_mode" == "silent" ]]; then
      read -rs -p "$label: " value
      echo >&2
    else
      read -r -p "$label: " value
    fi
  done
  printf '%s' "$value"
}

echo "Creating/rotating cluster secrets (inputs for sensitive values are hidden)..."

# 1. Jenkins admin password (namespace: cicd)
JENKINS_PASS="$(prompt_required 'Jenkins admin password' silent)"
kubectl create secret generic jenkins-admin -n cicd \
  --from-literal=password="$JENKINS_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -

# 2. Git credentials for Jenkins pipeline (namespace: cicd)
GIT_USER="$(prompt_required 'Git username' visible)"
GIT_TOKEN="$(prompt_required 'Git read-only access token' silent)"
kubectl create secret generic git-credentials -n cicd \
  --from-literal=username="$GIT_USER" \
  --from-literal=token="$GIT_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f -

# 3. Grafana admin login (namespace: monitoring)
read -r -p "Grafana admin username [admin]: " GRAFANA_USER
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASS="$(prompt_required 'Grafana admin password' silent)"
kubectl create secret generic grafana-admin -n monitoring \
  --from-literal=admin-user="$GRAFANA_USER" \
  --from-literal=admin-password="$GRAFANA_PASS" \
  --dry-run=client -o yaml | kubectl apply -f -

# 4. Alertmanager Discord webhooks (namespace: monitoring)
DISCORD_WEBHOOK="$(prompt_required 'Discord webhook URL (default/warnings)' silent)"
read -rs -p "Discord critical webhook URL (press Enter to reuse default): " DISCORD_CRITICAL
echo
DISCORD_CRITICAL="${DISCORD_CRITICAL:-$DISCORD_WEBHOOK}"

kubectl create secret generic alertmanager-discord -n monitoring \
  --from-literal=webhook-url="$DISCORD_WEBHOOK" \
  --from-literal=critical-webhook-url="$DISCORD_CRITICAL" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "Done. All 4 secrets created/updated."
