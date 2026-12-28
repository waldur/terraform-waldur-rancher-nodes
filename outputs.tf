output "nodes" {
  description = "Every node's VM, keyed like var.nodes. state is Waldur's resource state (OK, Erred, ...), runtime_state the VM's own (ACTIVE, SHUTOFF, ...). Both are as of the last apply."
  value = {
    for key, vm in waldur_openstack_instance.node : key => {
      name                      = vm.name
      uuid                      = vm.id
      marketplace_resource_uuid = vm.marketplace_resource_uuid
      datacenter                = var.nodes[key].datacenter
      role                      = var.nodes[key].role
      state                     = vm.state
      runtime_state             = vm.runtime_state
      internal_ips              = vm.internal_ips
    }
  }
}

output "datacenters" {
  description = "The tenant behind every datacenter, keyed like var.datacenters."
  value = {
    for key, tenant in data.waldur_openstack_tenant.dc : key => {
      tenant_uuid = tenant.id
      tenant_name = tenant.name
      project     = tenant.project
    }
  }
}
