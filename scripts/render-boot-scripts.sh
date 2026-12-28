#!/bin/sh
# Render the two boot scripts as they go into a node's user_data, with sample
# values, into the directory given as $1 (for shellcheck).
set -eu

out=${1:?usage: render-boot-scripts.sh <output dir>}
templates=$(cd "$(dirname "$0")/../templates" && pwd)
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

render() {
  printf '%s\n' "$1" | tofu console | sed -e '1{/^<<EOT$/d;}' -e '${/^EOT$/d;}'
}

render "templatefile(\"$templates/vault-fetch-rancher-registration.sh.tftpl\", {
  vault_address = \"https://vault.example.com\", approle_backend = \"approle\",
  token_path = \"secret/data/k8s/rancher/demo\", rancher_url = \"https://rancher.example.com\",
  token_field = \"token\", token_wait_minutes = 30 })" > "$out/vault-fetch-rancher-registration.sh"

render "templatefile(\"$templates/rancher-system-agent-install.sh.tftpl\", {
  node_name = \"demo-cp-0\", roles = \"--etcd --controlplane\",
  args = \"--etcd --controlplane --label 'cattle.io/os=linux' --taint 'node-role.kubernetes.io/control-plane:NoSchedule'\" })" > "$out/rancher-system-agent-install.sh"
