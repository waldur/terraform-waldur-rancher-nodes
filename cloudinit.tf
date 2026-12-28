# The user_data of every node. Port of BuildRancherAgentUserData in
# waldur/cluster-api-provider-waldur (internal/controller/cloudinit.go):
#
#  1. write_files: the node's AppRole credentials (/etc/vault/role-id, secret-id)
#     and the two scripts below.
#  2. runcmd, first: the Vault fetch. It logs in with the single-use SecretID,
#     reads the Rancher registration token, writes /etc/rancher-agent/config.yaml
#     and deletes the Vault credentials. It runs before anything else so the
#     SecretID cannot expire during a slow OS preparation.
#  3. runcmd: the base template's own steps (var.base_cloud_init).
#  4. runcmd, last: the Rancher registration. It downloads system-agent-install.sh
#     from Rancher and registers the node with the roles of its role; that script
#     installs and starts rancher-system-agent, which receives the node's plan
#     (RKE2 version, join token, server URL) from Rancher over an outbound HTTPS
#     connection. The token file is deleted afterwards.
#
# Every other key of the base template (users, packages, disk_setup, ...) is kept.

locals {
  fetch_script_path   = "/var/opt/scripts/vault-fetch-rancher-registration.sh"
  install_script_path = "/var/opt/scripts/rancher-system-agent-install.sh"

  # A base that is empty or only comments ("#cloud-config") is no base at all:
  # yamldecode refuses a document without content.
  base_body       = trimspace(join("\n", [for line in split("\n", var.base_cloud_init) : line if !startswith(trimspace(line), "#")]))
  base_cloud_init = yamldecode(local.base_body == "" ? "{}" : var.base_cloud_init)
  # "write_files:" or "runcmd:" without entries decode to null.
  base_write_files = try([for f in local.base_cloud_init.write_files : f], [])
  base_runcmd      = try([for c in local.base_cloud_init.runcmd : c], [])

  # Paths this module writes; a base template must not write them too.
  owned_paths = ["/etc/vault/role-id", "/etc/vault/secret-id", local.fetch_script_path, local.install_script_path]
  base_paths  = [for f in local.base_write_files : try(f.path, "")]

  role_flags = {
    controlplane = ["--etcd", "--controlplane"]
    worker       = ["--worker"]
  }
  default_taints = {
    controlplane = ["node-role.kubernetes.io/control-plane:NoSchedule"]
    worker       = []
  }

  fetch_script = templatefile("${path.module}/templates/vault-fetch-rancher-registration.sh.tftpl", {
    vault_address   = trimsuffix(var.vault.address, "/")
    approle_backend = var.vault.approle_backend
    token_path      = var.vault.token_path
    token_field     = var.vault.token_field
    # How long a node keeps trying to read the token after its Vault login.
    token_wait_minutes = 30
    rancher_url        = trimsuffix(var.rancher_url, "/")
  })

  user_data = {
    for key, node in var.nodes : key => "#cloud-config\n${yamlencode(merge(local.base_cloud_init, {
      write_files = concat(
        [
          {
            path        = "/etc/vault/role-id"
            permissions = "0600"
            content     = "${data.vault_approle_auth_backend_role_id.cluster.role_id}\n"
          },
          {
            path        = "/etc/vault/secret-id"
            permissions = "0600"
            content     = "${vault_generic_endpoint.secret_id[key].write_data["secret_id"]}\n"
          },
          {
            path        = local.fetch_script_path
            permissions = "0700"
            content     = local.fetch_script
          },
          {
            path        = local.install_script_path
            permissions = "0700"
            content = templatefile("${path.module}/templates/rancher-system-agent-install.sh.tftpl", {
              node_name = "${var.cluster_name}-${key}"
              # Shell-quoted installer arguments: the role flags, then the labels.
              # Keys and values are single-quoted, so they reach the installer as given.
              args = join(" ", concat(
                local.role_flags[node.role],
                flatten([
                  for k, v in merge(node.labels, {
                    "cattle.io/os"           = "linux"
                    "waldur.com/cluster"     = var.cluster_name
                    "waldur.com/node"        = key
                    "waldur.com/datacenter"  = node.datacenter
                    "waldur.com/tenant-uuid" = lower(replace(var.datacenters[node.datacenter].tenant_uuid, "-", ""))
                  }) : ["--label", "'${replace("${k}=${v}", "'", "'\\''")}'"]
                ]),
                flatten([
                  for t in node.taints == null ? local.default_taints[node.role] : node.taints : ["--taint", "'${t}'"]
                ]),
              ))
              roles = join(" ", local.role_flags[node.role])
            })
          },
        ],
        local.base_write_files,
      )
      runcmd = concat(
        [[local.fetch_script_path]],
        local.base_runcmd,
        [[local.install_script_path]],
      )
    }))}"
  }
}
