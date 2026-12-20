#!/usr/bin/env bash
# Test 6: NodeLowDisk (< 20% available disk space for 1m)
# Run inside Minikube:
#   minikube cp tests/alerts/fill-disk.sh /home/docker/fill-disk.sh
#   minikube ssh -- sudo bash /home/docker/fill-disk.sh /mnt/vda1
# Cleanup:
#   minikube ssh -- sudo rm -f /mnt/vda1/large_file.img
set -euo pipefail

MOUNT="${1:-/mnt/vda1}"
TARGET_FILE="${MOUNT%/}/large_file.img"

if [[ ! -d "$MOUNT" ]]; then
  echo "Error: mount point '$MOUNT' does not exist." >&2
  exit 1
fi

# Read total and available space in 1K blocks (POSIX df -Pk works on GNU & BusyBox)
read -r SIZE_KB AVAIL_KB < <(df -Pk "$MOUNT" | awk 'NR==2 {print $2, $4}')

# Leave 18% free (82% used): fires the <20% alert while staying below
# Elasticsearch's 85% low watermark and kubelet's 10-15% eviction thresholds.
TARGET_FREE_KB=$(( SIZE_KB * 18 / 100 ))
FILL_KB=$(( AVAIL_KB - TARGET_FREE_KB ))

if (( FILL_KB <= 0 )); then
  echo "Disk at $MOUNT is already at or below 18% free."
  df -h "$MOUNT"
  exit 0
fi

echo "Reserving ${FILL_KB}K at ${TARGET_FILE} using fallocate..."
fallocate -l "${FILL_KB}K" "$TARGET_FILE"

echo "Done. Current usage:"
df -h "$MOUNT"
echo "Cleanup command: sudo rm -f ${TARGET_FILE}"
