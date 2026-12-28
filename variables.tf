variable "cluster_name" {
  description = "Name of the cluster. Prefixes every VM name and Rancher node name, and is recorded in each node's SecretID metadata and Rancher labels."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,38}[a-z0-9])?$", var.cluster_name))
    error_message = "cluster_name must be 1-40 lowercase letters, digits or hyphens, starting and ending with a letter or digit."
  }
}

variable "datacenters" {
  description = <<-EOT
    The cluster's datacenters, keyed by a short name used in var.nodes. Each one is an
    OpenStack tenant that already exists in Waldur: this module orders VMs only, never tenants.

    - tenant_uuid: the OpenStack tenant's own UUID (not its marketplace resource's).
    - subnet_uuid or subnet_name: the subnet every VM gets a port on, by UUID or by
      name (not both). Needed only when the tenant has more than one subnet.
    - security_groups: names of the tenant's security groups applied to every VM
      (duplicates are ignored).
  EOT
  type = map(object({
    tenant_uuid     = string
    subnet_uuid     = optional(string)
    subnet_name     = optional(string)
    security_groups = optional(list(string), ["default"])
  }))

  validation {
    condition     = length(var.datacenters) > 0
    error_message = "At least one datacenter is required."
  }

  validation {
    condition = alltrue([
      for dc in values(var.datacenters) : can(regex("^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$", dc.tenant_uuid))
    ])
    error_message = "Every datacenter's tenant_uuid must be a UUID."
  }

  validation {
    condition     = alltrue([for dc in values(var.datacenters) : dc.subnet_uuid == null || dc.subnet_name == null])
    error_message = "A datacenter names its subnet by subnet_uuid or by subnet_name, not both."
  }

  validation {
    condition = alltrue([
      for dc in values(var.datacenters) : dc.subnet_uuid == null || can(regex("^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$", dc.subnet_uuid))
    ])
    error_message = "A datacenter's subnet_uuid must be a UUID."
  }

  validation {
    condition     = length(distinct([for dc in values(var.datacenters) : lower(replace(dc.tenant_uuid, "-", ""))])) == length(var.datacenters)
    error_message = "A tenant can serve one datacenter only."
  }
}

variable "nodes" {
  description = <<-EOT
    The cluster's nodes, keyed by a stable name. The key becomes the VM name and the
    Rancher node name ("<cluster_name>-<key>"). Adding a key orders a VM; removing one
    terminates exactly that VM, so remove its node from Rancher first. To change a
    node's flavor, image or disks, add a node under a new key and remove the old one.

    - datacenter: a key of var.datacenters.
    - role: "controlplane" (registers with the etcd and control-plane roles) or "worker".
    - flavor, image: names in the datacenter's tenant, or UUIDs. Give the image by UUID
      while two images share its name: a name must match exactly one object.
    - system_disk_gb, data_disk_gb: disk sizes in GB; no data disk when data_disk_gb is null.
    - volume_type: volume type name for both disks; the tenant's default when null.
    - labels: extra Rancher node labels.
    - taints: Kubernetes taints the node registers with ("key[=value]:Effect").
      Control-plane nodes default to node-role.kubernetes.io/control-plane:NoSchedule,
      workers to none; [] registers a control-plane node without taints.
    - generation: bump it to replace the node's VM with a new one that gets a fresh
      SecretID (to recycle a node, or to retry a node whose VM order failed). Remove
      the node from Rancher first.

    Changes to an existing node's flavor, image or disks are ignored: Rancher owns the
    node once it is ordered. Add a node under a new key instead, or bump generation.
  EOT
  type = map(object({
    datacenter     = string
    role           = string
    flavor         = string
    image          = string
    system_disk_gb = number
    data_disk_gb   = optional(number)
    volume_type    = optional(string)
    labels         = optional(map(string), {})
    taints         = optional(list(string))
    generation     = optional(number, 0)
  }))

  validation {
    condition     = alltrue([for k in keys(var.nodes) : can(regex("^[a-z0-9]([-a-z0-9]{0,20}[a-z0-9])?$", k))])
    error_message = "Node keys must be 1-22 lowercase letters, digits or hyphens, starting and ending with a letter or digit."
  }

  validation {
    condition     = alltrue([for n in values(var.nodes) : contains(keys(var.datacenters), n.datacenter)])
    error_message = "Every node's datacenter must be a key of var.datacenters."
  }

  validation {
    condition = alltrue(flatten([
      for n in values(var.nodes) : [
        for t in coalesce(n.taints, []) : can(regex("^[A-Za-z0-9./_-]+(=[A-Za-z0-9._-]*)?:(NoSchedule|PreferNoSchedule|NoExecute)$", t))
      ]
    ]))
    error_message = "A taint must look like key[=value]:NoSchedule, PreferNoSchedule or NoExecute."
  }

  validation {
    condition     = alltrue([for n in values(var.nodes) : contains(["controlplane", "worker"], n.role)])
    error_message = "A node's role must be \"controlplane\" or \"worker\"."
  }

  validation {
    condition = alltrue([
      for n in values(var.nodes) : n.system_disk_gb >= 1 && (n.data_disk_gb == null || try(n.data_disk_gb >= 1, false))
    ])
    error_message = "Disk sizes must be at least 1 GB."
  }
}

variable "rancher_url" {
  description = "URL of the Rancher server the nodes register with, e.g. https://rancher.example.com. Nodes connect to it outbound on HTTPS."
  type        = string

  validation {
    # The URL is written into a script run as root at first boot: only characters
    # that are safe there are accepted.
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$", var.rancher_url))
    error_message = "rancher_url must be an https:// URL of host, optional port and path (letters, digits, '.', '-', '_', '~', '/')."
  }
}

variable "vault" {
  description = <<-EOT
    Where nodes fetch the Rancher registration token from.

    - address: the Vault URL nodes log in to (must be reachable from the VMs).
    - approle_backend: mount path of the AppRole auth method.
    - role_name: the cluster's AppRole; its policy may only read token_path.
    - token_path: API path of the KV v2 secret holding the registration token
      under the key token_field, e.g. "secret/data/<prefix>/rancher/<cluster>".
    - token_field: the secret's key holding the token ("token" by default, as the
      cluster-as-a-service composition writes it).
    - secret_id_ttl: lifetime of each node's single-use SecretID. It must cover the
      time from the start of the apply to the VM's first boot: SecretIDs are minted
      early, and with more nodes than the apply's parallelism (10 by default) later
      VM orders wait for earlier ones.
    - allow_http: accept an http:// address (a local development Vault only).
  EOT
  type = object({
    address         = string
    approle_backend = optional(string, "approle")
    role_name       = string
    token_path      = string
    token_field     = optional(string, "token")
    secret_id_ttl   = optional(string, "2h")
    allow_http      = optional(bool, false)
  })

  validation {
    # SecretIDs and the registration token cross this connection: https only, unless
    # allow_http is set (a local development Vault). Written into a root script at
    # first boot, so only characters that are safe there are accepted.
    condition = can(regex(
      var.vault.allow_http ? "^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$" : "^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$",
      var.vault.address
    ))
    error_message = "vault.address must be an https:// URL of host, optional port and path (http:// only with allow_http)."
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$", var.vault.approle_backend)) && can(regex("^[A-Za-z0-9._-]+$", var.vault.role_name))
    error_message = "vault.approle_backend must be a mount path and vault.role_name a name (letters, digits, '.', '_', '-')."
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+$", var.vault.token_field))
    error_message = "vault.token_field must be a plain key name (letters, digits, '_', '.', '-')."
  }

  validation {
    condition     = can(regex("^[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]+)*/data/[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]+)*$", var.vault.token_path))
    error_message = "vault.token_path must be a KV v2 API path without a leading slash, e.g. secret/data/<prefix>/rancher/<cluster>."
  }
}

variable "base_cloud_init" {
  description = <<-EOT
    Optional base cloud-config for every node (OS preparation). Its write_files and runcmd
    entries run between the Vault fetch and the Rancher registration; every other key is
    kept as is. The base is decoded and encoded again, so file permissions must be quoted
    strings ("0644"): an unquoted 0644 would become the decimal number 644.
  EOT
  type        = string
  default     = ""

  validation {
    condition = (
      trimspace(join("\n", [for line in split("\n", var.base_cloud_init) : line if !startswith(trimspace(line), "#")])) == ""
      || can(keys(yamldecode(var.base_cloud_init)))
    )
    error_message = "base_cloud_init must be a YAML mapping (cloud-config)."
  }

  validation {
    condition = alltrue([
      for f in try([for f in yamldecode(var.base_cloud_init).write_files : f], []) :
      try(f.permissions, null) == null || can(regex("^0[0-7]{3,4}$", f.permissions))
    ])
    error_message = "base_cloud_init write_files permissions must be quoted octal strings, e.g. \"0644\": unquoted, YAML reads 0644 as the number 644, which cloud-init applies as mode 0o1204."
  }
}

variable "ssh_public_key" {
  description = "Optional URL of a Waldur SSH public key to install on every node."
  type        = string
  default     = null
}

variable "create_timeout" {
  description = "How long to wait for a VM order to complete. When it runs out, the apply succeeds with a warning and the VM is adopted by a later refresh once Waldur finishes the order; until then its outputs are empty. Keep it above the usual order time."
  type        = string
  default     = "60m"
}

variable "delete_timeout" {
  description = "How long to wait for a VM termination order to complete."
  type        = string
  default     = "30m"
}
