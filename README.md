# terraform-waldur-rancher-nodes

An OpenTofu/Terraform module that orders the VMs of a Rancher custom cluster in Waldur, into
OpenStack tenants that already exist. Each VM registers itself with Rancher at first boot through
`rancher-system-agent`; from then on Rancher manages it as a node.

It is meant to run as a Crossplane `Workspace` of
[provider-opentofu](https://github.com/upbound/provider-opentofu), and works the same from the
command line. Status: proof of concept.

## How it works

1. **Tenants exist beforehand.** Each datacenter is an OpenStack tenant given by UUID. The module
   looks up the tenant's VM offering, project, subnet, security groups, flavors, images and volume
   types in Waldur, and orders one VM per node. It never orders a tenant.
2. **Each node gets a single-use Vault SecretID** for the cluster's AppRole, written into its
   `user_data` with the AppRole's role ID. The Rancher registration token itself never appears in
   `user_data`, which Waldur stores and shows to anyone who can read the VM.
3. **At first boot** the node logs in to Vault with the SecretID, reads the registration token,
   downloads `system-agent-install.sh` from Rancher and registers with the roles of its role:
   `controlplane` registers as etcd and control plane, `worker` as worker. Only outbound HTTPS from
   the VM to Vault and Rancher is needed.
4. **Rancher takes over.** It hands the node its RKE2 plan and reports the node's health. The
   module's state only tracks the VMs.

See [docs/architecture.md](docs/architecture.md) for diagrams of the components and the workflow.

The cloud-init is a port of `BuildRancherAgentUserData` from waldur/cluster-api-provider-waldur.

## Usage

```hcl
module "nodes" {
  source = "git::https://github.com/waldur/terraform-waldur-rancher-nodes.git?ref=v0.1.0"

  cluster_name = "demo"
  datacenters = {
    dc1 = { tenant_uuid = "<OpenStack tenant UUID>", security_groups = ["default", "k8s"] }
  }
  nodes = {
    cp-0 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "k8s-node-image", system_disk_gb = 50 }
    w-0  = { datacenter = "dc1", role = "worker", flavor = "m1.xlarge", image = "k8s-node-image", system_disk_gb = 50, data_disk_gb = 200 }
  }
  rancher_url = "https://rancher.example.com"
  vault = {
    address    = "https://vault.example.com"
    role_name  = "demo-role"
    token_path = "secret/data/k8s/rancher/demo"
  }
}
```

See [examples/basic](examples/basic) and, for Crossplane, [examples/crossplane](examples/crossplane):
tested with Crossplane 2.5 and provider-opentofu 1.2.0 (namespaced `opentofu.m.upbound.io`). There
the module's outputs appear as objects in the Workspace's `status.atProvider.outputs`.

Credentials come from the environment: `WALDUR_API_URL` and `WALDUR_ACCESS_TOKEN` for Waldur,
`VAULT_ADDR` and `VAULT_TOKEN` for Vault. See [docs/credentials.md](docs/credentials.md) for the
permissions each token needs.

### Inputs

| Name | Description |
|---|---|
| `cluster_name` | Prefix of VM and Rancher node names (`<cluster_name>-<node key>`). |
| `datacenters` | Map of datacenter key → `tenant_uuid`, optional `subnet_uuid` or `subnet_name` (needed when the tenant has several subnets; a subnet given by UUID must be the tenant's), `security_groups` (names, default `["default"]`). |
| `nodes` | Map of stable node key → `datacenter`, `role` (`controlplane` or `worker`), `flavor` and `image` (name or UUID), `system_disk_gb`, optional `data_disk_gb`, `volume_type`, `labels` (extra Rancher node labels), `taints` (`key[=value]:Effect`; control-plane nodes default to `node-role.kubernetes.io/control-plane:NoSchedule`, workers to none), `generation` (default 0; see below). |
| `rancher_url` | Rancher server the nodes register with. |
| `vault` | `address` (https, reachable from the VMs; `allow_http` for a local development Vault only), `approle_backend` (default `approle`), `role_name`, `token_path` (KV v2 API path of the secret holding the token), `token_field` (its key, default `token`), `secret_id_ttl` (default `2h`). |
| `base_cloud_init` | Optional base cloud-config. Its `write_files` and `runcmd` run between the Vault fetch and the Rancher registration; other keys are kept. File permissions must be quoted (`"0644"`): the base is decoded and encoded again, and an unquoted `0644` would become the decimal 644. |
| `ssh_public_key` | Optional URL of a Waldur SSH key for every VM. |
| `create_timeout`, `delete_timeout` | How long to wait for VM orders (default `60m`, `30m`). |

### Outputs

- `nodes`: per node key, the VM's `name`, `uuid`, `marketplace_resource_uuid`, `datacenter`,
  `role`, `state`, `runtime_state` and `internal_ips`, as of the last apply.
- `datacenters`: per datacenter key, the tenant's UUID, name and project.

### What it needs

- **Vault:** the cluster's AppRole, whose policy can only read `token_path`, and the registration
  token stored there under `token_field` (default `{"token": "..."}`). The token running this module needs:

  ```hcl
  path "auth/<approle_backend>/role/<role_name>/role-id"   { capabilities = ["read"] }
  path "auth/<approle_backend>/role/<role_name>/secret-id" { capabilities = ["update"] }
  ```

  The Vault provider first creates a child token from it, which also needs
  `path "auth/token/create" { capabilities = ["update"] }`, unless child tokens are skipped with
  `TERRAFORM_VAULT_SKIP_CHILD_TOKEN=true` (as in the Crossplane example). Under Crossplane, a
  static `VAULT_TOKEN` in a Secret expires: use a periodic token, or Vault's Kubernetes auth.

- **Rancher:** a custom cluster whose registration token is in Vault **before** the VMs boot. A node
  spends its SecretID on its Vault login, then keeps trying to read the token for up to 30 minutes;
  a token that arrives later leaves the node unable to join (bump its `generation`). In the
  cluster-as-a-service composition the token reaches Vault at its stage S2, so the module runs after it.
- **Image:** `curl`, `grep` and `sed`, and CA certificates trusting Vault and Rancher.
- **Waldur:** the tenants in state OK, with the flavors, images and security groups named in the
  inputs.

## Operating it

- **Scale up:** add node keys and apply. Exactly the new VMs are ordered.
- **Scale down:** remove the node from Rancher first (drain and delete the node), then remove its
  key and apply. Exactly that VM is terminated.
- **Change a node** (flavor, image, disks): add a node under a new key, wait for it to join, then
  remove the old one as above. Once ordered, a node is never changed or replaced by a plan:
  changes to its flavor, image, disks, SSH key, ports and `user_data` are ignored. This also keeps
  an image uploaded again under the same name from replacing every node at once.
- **Recycle a node, or retry one whose VM order failed:** remove it from Rancher, then bump its
  `generation`. That mints a new SecretID and replaces the VM with one that uses it. A VM never
  gets a SecretID an earlier VM of the same node may already have spent.
- **After a failed create, bump `generation` before applying again.** A VM whose create failed is
  marked *tainted*, and the next apply replaces it on its own, but with the node's **existing**
  SecretID (see "Re-created VMs reuse the SecretID" below). If that VM booted before the
  failure, it has spent the SecretID and its replacement cannot log in to Vault. Bumping
  `generation` replaces the SecretID and the VM together. Under Crossplane the Workspace retries on
  its own, so a node that does not appear in Rancher after a failed create needs this bump.
- **Delete the cluster:** remove the nodes from Rancher (or delete the Rancher cluster), then
  destroy. All VMs are terminated; the tenants are left alone. Destroy before the AppRole, the
  tenants, or the flavors and images the nodes name are removed: every plan, destroy included,
  looks them up, so once one is gone every plan fails. If that has happened, `tofu state rm` the
  nodes after terminating their VMs in Waldur.

## Caveats

- **State.** The state is the only record of which VMs belong to the cluster. Keep it in a remote
  backend with locking (the Kubernetes backend under Crossplane), under a stable key. If it is
  lost, the next apply orders every VM again and the old ones are orphaned in Waldur.
- **Slow orders are adopted, not ordered again.** When a VM order outlasts `create_timeout`
  (60 minutes by default), the apply succeeds with a warning naming the order, and a later refresh
  adopts the VM once Waldur finishes it; until then the node's outputs are empty. An order that
  ends `erred` is reported with its error when the entry is dropped.
- **A killed apply orders again (tested).** When provider-opentofu's pod dies while an apply
  waits for a VM order, the order was never recorded in the state, so the next reconcile orders the
  VM again: a duplicate with the same name and SecretID, while the Workspace stays `Ready`. Check
  Waldur for orphans after provider restarts during applies. Restarting it between applies is
  harmless: the state is read back from its Secret and nothing is ordered again.
- **provider-opentofu kills long applies.** Its `--timeout` (20 minutes by default) ends the whole
  `tofu` process, which is worse than a timed-out wait: the state may not be saved and the lock is
  left behind. Set it above `create_timeout`, e.g. `--timeout=90m` with the default 60-minute
  `create_timeout`. VMs are ordered in parallel (10 at a time by default), so an apply lasts about as
  long as its slowest VM order.
- **Terminations are awaited.** Destroy and scale-down wait for the termination order up to
  `delete_timeout` (30 minutes by default) and fail if it fails; a retried destroy resumes the same
  order.
- **Tenant quotas are checked, not changed.** The plan fails when a datacenter's nodes need more
  `vcpu`, `ram`, `storage`, `instances` or `volumes` than its tenant's limits (`-1` is unlimited),
  before any VM is ordered, unless the cluster does not grow beyond what the tenant already uses (so a
  cluster can always be scaled down, also after its limits were lowered). The tenant belongs to its owner, so the module never raises limits: ask
  the owner to raise them in Waldur. Only the cluster's own nodes are counted; quota taken by other
  workloads in the tenant is caught when Waldur refuses the VM order.
- **Lookups match exactly one object.** A tenant with several subnets needs `subnet_name`; flavor,
  image, security group and volume type names must be unique in the tenant. Give the image by
  UUID while an old and a new image share its name.
- **Tenants not OK** are reported as a warning (check `tenants_ok`), not refused, so one tenant that
  is briefly updating does not block the rest of the cluster. Orders into it fail in Waldur.
- **Re-created VMs reuse the SecretID.** A SecretID is replaced only with its node's
  `generation`. Every other way a VM is ordered again keeps the node's SecretID: OpenTofu replacing
  a tainted VM, a VM deleted in Waldur behind the module's back, and a VM whose timed-out order later
  ended `erred` (both are dropped from the state on refresh and created anew). That is harmless when
  the predecessor never booted, and breaks the node when it did, or when the SecretID has expired.
  Procedure: bump `generation`, as above. Under Crossplane these re-creations happen on their own,
  so a node missing from Rancher after one needs this bump.
- **Changing Vault settings replaces nothing.** A new `role_name`, `approle_backend` or
  `secret_id_ttl` applies to nodes created afterwards; existing nodes keep their VM and SecretID.
- **SecretID lifetime.** SecretIDs are minted early in an apply and are valid for `secret_id_ttl`
  (2 hours by default). It must cover the wait until each VM boots: with more nodes than the apply's
  parallelism (10 by default), later orders wait for earlier ones. Until a VM logs in, its SecretID
  is live: in the state, and in the VM's `user_data` (`stored_user_data`) for anyone who can read
  the VM in Waldur, and with the AppRole's role ID it reads the registration token. Once used or
  expired it is worthless. `user_data` is sensitive, so SecretIDs stay out of plan output, and the
  boot script never puts credentials on a command line.

## Possible improvement: SecretIDs that renew themselves

Not adopted yet; worth evaluating later. Tried against a dev Vault (1.18) with the Vault provider
5.14, outside the module.

**Idea:** keep an *unspent* SecretID in the state for every node at all times, instead of one
SecretID per VM. Then any create, including the automatic replacement of a tainted VM, picks up a
SecretID nobody has used.

**How:**

- Mint with `vault_approle_auth_backend_role_secret_id`, which refreshes, instead of the write-once
  `vault_generic_endpoint`. Set `num_uses = 1` and `ttl` explicitly: left unset, the values Vault
  reads back differ from the configuration and force a replacement on every plan.
- Drop `replace_triggered_by` on the SecretID from the VM, and let `generation` replace the VM
  directly. Running VMs are not affected: `user_data` is in `ignore_changes`.
- Replacing the SecretID whenever the VM is replaced is not possible directly: the VM's
  `user_data` depends on the SecretID, so the reverse dependency is a cycle.

**Observed:** with `num_uses` and `ttl` set, a plan while the SecretID is unspent shows no changes;
after one AppRole login (a second login is refused, so single use holds), the next plan reports the
SecretID as deleted and mints a new one.

**Costs to weigh:**

1. **Re-minting.** After each node boots, the next plan mints a new SecretID, and again every `ttl`
   because unused ones expire: one Vault write per node per `ttl` under Crossplane, and CLI plans
   rarely show "no changes".
2. **A live credential in the state at all times.** Today a node's SecretID is live only from the
   apply until the VM's first boot (or for its TTL if the VM never logs in); with this design every
   node always has one, so whoever can read the state can read the registration token at any time.
3. **A wider policy** for the identity running the module: `update` on
   `auth/<approle_backend>/role/<role_name>/secret-id-accessor/lookup` (the refresh fails with 403
   without it) and on `.../secret-id-accessor/destroy`.

## Development

```sh
tofu fmt -check -recursive
tofu init -backend=false && tofu validate
tofu test                       # mocked providers; no Waldur or Vault needed
tflint --init && tflint
```

## License

MIT, see [LICENSE](LICENSE).
