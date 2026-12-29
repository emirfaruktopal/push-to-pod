#!/usr/bin/env bash
set -euo pipefail

if (( $# < 2 )); then
  echo "usage: install-k3s.sh <server-ip> <worker-ip>..." >&2
  exit 1
fi

k3s_version=v1.37.4+k3s1
server=$1
workers=("${@:2}")
kubeconfig=$HOME/.kube/config

remote() {
  ssh -o BatchMode=yes -o ConnectTimeout=10 "ubuntu@$1" "$2"
}

remote "$server" "set -euo pipefail
  curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION='$k3s_version' sh -s - server \
    --node-taint node-role.kubernetes.io/control-plane=true:NoSchedule \
    --secrets-encryption"

token=$(remote "$server" "sudo cat /var/lib/rancher/k3s/server/node-token")

pids=()
for worker in "${workers[@]}"; do
  remote "$worker" "set -euo pipefail
    read -r K3S_TOKEN
    export K3S_TOKEN K3S_URL='https://$server:6443' INSTALL_K3S_VERSION='$k3s_version'
    curl -sfL https://get.k3s.io |
      sudo --preserve-env=K3S_TOKEN,K3S_URL,INSTALL_K3S_VERSION sh -s - agent" <<<"$token" &
  pids+=($!)
done
for pid in "${pids[@]}"; do
  wait "$pid"
done

if [[ -e $kubeconfig ]]; then
  echo "$kubeconfig already exists, leaving it unchanged"
else
  config=$(remote "$server" "sudo cat /etc/rancher/k3s/k3s.yaml")
  mkdir -p "$(dirname "$kubeconfig")"
  (umask 077 && printf '%s\n' "${config//127.0.0.1/$server}" >"$kubeconfig")
fi
