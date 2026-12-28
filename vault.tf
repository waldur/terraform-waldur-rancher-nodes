# Each node gets its own single-use AppRole SecretID, written into its user_data. The
# node spends it once at first boot to read the Rancher registration token from
# Vault, so the token itself never appears in user_data, which Waldur stores and
# shows to anyone who can read the VM.
#
# The SecretID is minted with vault_generic_endpoint rather than
# vault_approle_auth_backend_role_secret_id: a single-use SecretID disappears from
# Vault once the node has logged in, and a resource that refreshes would then plan a
# new one on every apply. With disable_read the SecretID is written once and kept
# in state; with disable_delete removing a node does not try to revoke a SecretID
# that is already spent or expired.
#
# The identity running this module needs a Vault policy with:
#   path "auth/<approle_backend>/role/<role_name>/role-id"   { capabilities = ["read"] }
#   path "auth/<approle_backend>/role/<role_name>/secret-id" { capabilities = ["update"] }
# and either skip_child_token (TERRAFORM_VAULT_SKIP_CHILD_TOKEN=true) or, because the
# Vault provider otherwise creates a child token first:
#   path "auth/token/create" { capabilities = ["update"] }

data "vault_approle_auth_backend_role_id" "cluster" {
  backend   = var.vault.approle_backend
  role_name = var.vault.role_name
}

resource "vault_generic_endpoint" "secret_id" {
  for_each = var.nodes

  path           = "auth/${var.vault.approle_backend}/role/${var.vault.role_name}/secret-id"
  disable_read   = true
  disable_delete = true
  data_json = jsonencode({
    num_uses = 1
    ttl      = var.vault.secret_id_ttl
    metadata = jsonencode({ cluster = var.cluster_name, node = each.key })
  })
  write_fields = ["secret_id", "secret_id_accessor"]

  lifecycle {
    # Written once per node generation. Nothing else may replace it: a changed TTL,
    # role or mount (path is force-new in the Vault provider) applies to new nodes
    # only, and must not mint new SecretIDs, and with them new VMs, for nodes that
    # have already registered.
    ignore_changes = all

    # A new generation of the node gets a new SecretID, and the VM is replaced by the
    # same generation (replace_triggered_by in main.tf): a VM never gets a SecretID
    # that an earlier VM of the same node may already have spent. OpenTofu's own
    # replacement of a tainted VM does not go through here and reuses the SecretID:
    # after a failed create, bump the node's generation (README, "Re-created VMs
    # reuse the SecretID", and "SecretIDs that renew themselves" for a
    # design that would avoid it).
    replace_triggered_by = [terraform_data.generation[each.key]]
  }
}
