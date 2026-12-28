# Plan-time check that each datacenter's tenant can hold the cluster's nodes.
#
# The tenants are created beforehand and owned elsewhere: the module never changes
# their limits. Without this check, a node that does not fit is only noticed when
# Waldur refuses its VM order, mid-apply. What can be checked at plan time is that
# the cluster's own nodes fit the tenant's limits: the VMs this module already runs
# count in the tenant's usage and cannot be told apart from other workloads there,
# so quota taken by other workloads is still only caught by Waldur at order time.

locals {
  # What every datacenter's nodes need, in the units of the tenant's quotas:
  # vcpu and instances are counts, ram and storage MiB.
  datacenter_needs = {
    for dc in keys(var.datacenters) : dc => {
      instances = length([for n in values(var.nodes) : n if n.datacenter == dc])
      volumes   = sum(concat([0], [for n in values(var.nodes) : n.data_disk_gb == null ? 1 : 2 if n.datacenter == dc]))
      vcpu      = sum(concat([0], [for n in values(var.nodes) : data.waldur_openstack_flavor.dc["${dc}/${n.flavor}"].cores if n.datacenter == dc]))
      ram       = sum(concat([0], [for n in values(var.nodes) : data.waldur_openstack_flavor.dc["${dc}/${n.flavor}"].ram if n.datacenter == dc]))
      storage   = sum(concat([0], [for n in values(var.nodes) : (n.system_disk_gb + coalesce(n.data_disk_gb, 0)) * 1024 if n.datacenter == dc]))
    }
  }

  # The tenant's limits and current usage by quota name; a limit of -1 is unlimited.
  datacenter_limits = {
    for dc, tenant in data.waldur_openstack_tenant.dc : dc => {
      for q in coalesce(tenant.quotas, []) : q.name => q.limit
    }
  }
  datacenter_usage = {
    for dc, tenant in data.waldur_openstack_tenant.dc : dc => {
      for q in coalesce(tenant.quotas, []) : q.name => q.usage
    }
  }

  # A need is refused only when it exceeds the limit and also what the tenant
  # already uses: a plan that keeps or shrinks the cluster always passes, so a
  # cluster whose tenant limits were lowered under it can still be scaled down.
  datacenter_quota_violations = {
    for dc, needs in local.datacenter_needs : dc => [
      for name, need in needs : "${name} ${need} > limit ${local.datacenter_limits[dc][name]}"
      if lookup(local.datacenter_limits[dc], name, -1) >= 0
      && need > lookup(local.datacenter_limits[dc], name, -1)
      && need > lookup(local.datacenter_usage[dc], name, 0)
    ]
  }
}

resource "terraform_data" "tenant_quota" {
  for_each = var.datacenters

  input = local.datacenter_needs[each.key]

  lifecycle {
    precondition {
      condition     = length(local.datacenter_quota_violations[each.key]) == 0
      error_message = "The nodes of datacenter ${each.key} do not fit its tenant ${each.value.tenant_uuid}: ${join(", ", local.datacenter_quota_violations[each.key])} (ram and storage in MiB). Ask the tenant's owner to raise its limits in Waldur, or order fewer or smaller nodes."
    }
  }
}
