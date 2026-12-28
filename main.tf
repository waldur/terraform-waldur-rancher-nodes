# VMs for a Rancher custom cluster, ordered in Waldur into OpenStack tenants that
# already exist. Waldur orders no tenant here. Each VM registers itself with Rancher
# at first boot (see cloudinit.tf); from then on Rancher manages it as a node.

locals {
  uuid_pattern = "^[0-9a-fA-F]{8}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{4}-?[0-9a-fA-F]{12}$"

  # Lookups are made once per datacenter and name (or UUID), not once per node.
  flavors = {
    for pair in distinct([for n in values(var.nodes) : { dc = n.datacenter, ref = n.flavor }]) :
    "${pair.dc}/${pair.ref}" => pair
  }
  images = {
    for pair in distinct([for n in values(var.nodes) : { dc = n.datacenter, ref = n.image }]) :
    "${pair.dc}/${pair.ref}" => pair
  }
  volume_types = {
    for pair in distinct([for n in values(var.nodes) : { dc = n.datacenter, name = n.volume_type } if n.volume_type != null]) :
    "${pair.dc}/${pair.name}" => pair
  }
  datacenter_security_groups = {
    for dc_key, dc in var.datacenters : dc_key => distinct(dc.security_groups)
  }
  security_groups = merge([
    for dc_key, names in local.datacenter_security_groups : {
      for name in names : "${dc_key}/${name}" => { dc = dc_key, name = name }
    }
  ]...)
}

data "waldur_openstack_tenant" "dc" {
  for_each = var.datacenters

  id = each.value.tenant_uuid
}

# A tenant that is not OK is reported, not refused: refusing would block every plan
# of the cluster (scaling other datacenters, removing nodes, destroying) whenever one
# tenant is briefly updating. An order into a tenant that is not OK fails in Waldur.
check "tenants_ok" {
  assert {
    condition     = alltrue([for t in values(data.waldur_openstack_tenant.dc) : t.state == "OK"])
    error_message = "Tenants not in state OK: ${join(", ", [for k, t in data.waldur_openstack_tenant.dc : "${k} (${t.state})" if t.state != "OK"])}. New VMs cannot be ordered into them."
  }
}

# The tenant's VM offering: Waldur creates one for every tenant (type
# OpenStack.Instance, in the tenant's project), and VMs are ordered from it.
#
# It is found by its name, which Waldur sets to "Virtual machine in <tenant name>"
# and keeps in step when the tenant is renamed. The offerings' scope_uuid filter
# cannot find it by the tenant's UUID: that filter only matches offerings scoped
# to service settings, and this one is scoped to the tenant.
data "waldur_marketplace_offering" "instance" {
  for_each = var.datacenters

  filters = {
    type         = "OpenStack.Instance"
    state        = "Active"
    project_uuid = regex("/projects/([0-9a-fA-F-]+)/?$", data.waldur_openstack_tenant.dc[each.key].project)[0]
    name_exact   = "Virtual machine in ${data.waldur_openstack_tenant.dc[each.key].name}"
  }
}

# The subnet every VM of the datacenter gets a port on: by UUID when given (an order
# stores the subnet the customer picked), else by name, else the tenant's only one.
data "waldur_openstack_subnet" "dc" {
  for_each = var.datacenters

  id = each.value.subnet_uuid
  filters = each.value.subnet_uuid != null ? null : {
    tenant_uuid = data.waldur_openstack_tenant.dc[each.key].id
    name_exact  = each.value.subnet_name
  }

  lifecycle {
    postcondition {
      condition     = self.tenant == data.waldur_openstack_tenant.dc[each.key].url
      error_message = "Subnet ${coalesce(each.value.subnet_uuid, each.value.subnet_name, "(the tenant's only one)")} of datacenter ${each.key} is not in its tenant ${each.value.tenant_uuid}."
    }
  }
}

data "waldur_openstack_security_group" "dc" {
  for_each = local.security_groups

  filters = {
    tenant_uuid = data.waldur_openstack_tenant.dc[each.value.dc].id
    name_exact  = each.value.name
  }
}

# Flavors and images are given by name or by UUID. A name must match exactly one
# object in the tenant; while two images share a name (during an image rotation, for
# example) every plan fails, so give the image by UUID then.
data "waldur_openstack_flavor" "dc" {
  for_each = local.flavors

  id = can(regex(local.uuid_pattern, each.value.ref)) ? each.value.ref : null
  filters = can(regex(local.uuid_pattern, each.value.ref)) ? null : {
    tenant_uuid = data.waldur_openstack_tenant.dc[each.value.dc].id
    name_exact  = each.value.ref
  }
}

data "waldur_openstack_image" "dc" {
  for_each = local.images

  id = can(regex(local.uuid_pattern, each.value.ref)) ? each.value.ref : null
  filters = can(regex(local.uuid_pattern, each.value.ref)) ? null : {
    tenant_uuid = data.waldur_openstack_tenant.dc[each.value.dc].id
    name_exact  = each.value.ref
  }
}

data "waldur_openstack_volume_type" "dc" {
  for_each = local.volume_types

  filters = {
    tenant_uuid = data.waldur_openstack_tenant.dc[each.value.dc].id
    name_exact  = each.value.name
  }
}

# Bumping a node's generation replaces its SecretID, and with it the VM (see
# replace_triggered_by below): the way to recycle a node, or to retry one whose
# order failed, with a SecretID it has not spent yet.
resource "terraform_data" "generation" {
  for_each = var.nodes

  input = each.value.generation
}

resource "waldur_openstack_instance" "node" {
  for_each = var.nodes

  name        = "${var.cluster_name}-${each.key}"
  description = "Rancher ${each.value.role} node of cluster ${var.cluster_name}"

  offering = data.waldur_marketplace_offering.instance[each.value.datacenter].url
  project  = data.waldur_openstack_tenant.dc[each.value.datacenter].project
  flavor   = data.waldur_openstack_flavor.dc["${each.value.datacenter}/${each.value.flavor}"].url
  image    = data.waldur_openstack_image.dc["${each.value.datacenter}/${each.value.image}"].url

  system_volume_size = each.value.system_disk_gb * 1024
  system_volume_type = each.value.volume_type == null ? null : data.waldur_openstack_volume_type.dc["${each.value.datacenter}/${each.value.volume_type}"].url
  data_volume_size   = each.value.data_disk_gb == null ? null : each.value.data_disk_gb * 1024
  data_volume_type   = each.value.data_disk_gb == null || each.value.volume_type == null ? null : data.waldur_openstack_volume_type.dc["${each.value.datacenter}/${each.value.volume_type}"].url

  ports = [
    { subnet = data.waldur_openstack_subnet.dc[each.value.datacenter].url }
  ]
  security_groups = [
    for name in local.datacenter_security_groups[each.value.datacenter] :
    { url = data.waldur_openstack_security_group.dc["${each.value.datacenter}/${name}"].url }
  ]

  ssh_public_key = var.ssh_public_key
  # Marked sensitive: it holds the node's SecretID, which must not appear in plan
  # output or in the logs of whatever runs the plan. Sent as rendered: Waldur trims
  # surrounding whitespace, and the provider keeps the configured value (Waldur's
  # copy is in stored_user_data).
  user_data = sensitive(local.user_data[each.key])

  delete_volumes = true

  timeouts {
    create = var.create_timeout
    delete = var.delete_timeout
  }

  # Checked before any VM is ordered (quota.tf).
  depends_on = [terraform_data.tenant_quota]

  lifecycle {
    precondition {
      condition     = length(setintersection(local.owned_paths, local.base_paths)) == 0
      error_message = "base_cloud_init writes files this module owns: ${join(", ", setintersection(local.owned_paths, local.base_paths))}."
    }

    # Once ordered, a node belongs to Rancher and is never changed or replaced by a
    # plan. Every attribute below would replace the VM (or, for ports, move its
    # address under Rancher) and most come from lookups that are read again on every
    # plan: an image uploaded again under the same name, or another SSH key, would
    # otherwise replace every node at once. To change a node, add one under a new key
    # and remove the old one, or bump its generation.
    ignore_changes = [
      user_data,
      offering,
      project,
      flavor,
      image,
      ssh_public_key,
      system_volume_size,
      system_volume_type,
      data_volume_size,
      data_volume_type,
      ports,
    ]

    # Only a new generation replaces the VM, together with its SecretID (vault.tf).
    # Not the SecretID itself: anything replacing it would replace every VM at once.
    replace_triggered_by = [terraform_data.generation[each.key]]
  }
}
