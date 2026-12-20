#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--delete" ]]; then
  echo "WARNING: This will permanently delete the Minikube VM and all cluster data."
  read -r -p "Type 'yes' to continue: " CONFIRM
  if [[ "$CONFIRM" != "yes" ]]; then
    echo "Aborted."
    exit 0
  fi
  minikube delete
else
  echo "Stopping Minikube (preserving VM disk and cluster data)..."
  echo "Tip: run './scripts/down.sh --delete' to wipe everything."
  minikube stop
fi
