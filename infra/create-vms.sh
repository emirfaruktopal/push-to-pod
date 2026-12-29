#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
export LIBVIRT_DEFAULT_URI=qemu:///system

image=${1:?usage: create-vms.sh <ubuntu-24.04-cloudimg> [ssh-public-key]}
public_key=$(<"${2:-$HOME/.ssh/id_ed25519.pub}")
base_volume=ubuntu-24.04-base.qcow2

vms=(
  "k3s-cp-1 2 3072"
  "k3s-worker-1 2 4096"
  "k3s-worker-2 2 4096"
)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! virsh pool-info default &>/dev/null; then
  virsh pool-define-as default dir --target /var/lib/libvirt/images
  virsh pool-autostart default
fi
if ! virsh pool-info default | grep 'State:.*running' >/dev/null; then
  virsh pool-start default
fi
if ! virsh net-info default | grep 'Active:.*yes' >/dev/null; then
  virsh net-start default
fi
virsh net-autostart default

if ! virsh vol-info --pool default "$base_volume" &>/dev/null; then
  virsh vol-create-as default "$base_volume" "$(stat -c %s "$image")" --format raw
  if ! virsh vol-upload --pool default "$base_volume" "$image"; then
    virsh vol-delete --pool default "$base_volume"
    exit 1
  fi
  virsh pool-refresh default
fi
base_path=$(virsh vol-path --pool default "$base_volume")

for vm in "${vms[@]}"; do
  read -r name vcpus memory <<<"$vm"
  if virsh dominfo "$name" &>/dev/null; then
    echo "$name already exists, skipping"
    continue
  fi
  cat >"$tmp/$name.yaml" <<EOF
#cloud-config
hostname: $name
ssh_authorized_keys:
  - $public_key
EOF
  virt-install --name "$name" --vcpus "$vcpus" --memory "$memory" \
    --osinfo ubuntu24.04 --import --graphics none --noautoconsole \
    --disk "pool=default,size=20,format=qcow2,backing_store=$base_path,backing_format=qcow2" \
    --network network=default \
    --cloud-init "user-data=$tmp/$name.yaml"
done

for vm in "${vms[@]}"; do
  read -r name _ <<<"$vm"
  mac=$(virsh domiflist "$name" | awk '$3 == "default" {print $5}')
  ip=
  for _ in {1..30}; do
    ip=$(virsh domifaddr "$name" --source lease | awk '$3 == "ipv4" && !seen++ {sub("/.*", "", $4); print $4}')
    [[ -n $ip ]] && break
    sleep 2
  done
  if [[ -z $ip ]]; then
    echo "$name did not get a DHCP lease; check the host firewall" >&2
    exit 1
  fi
  if ! virsh net-dumpxml default | grep "<host mac='$mac'" >/dev/null; then
    virsh net-update default add ip-dhcp-host \
      "<host mac='$mac' name='$name' ip='$ip'/>" --live --config
  fi
  echo "$name $ip"
done
