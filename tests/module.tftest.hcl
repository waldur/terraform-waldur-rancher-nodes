# Runs without Waldur or Vault: both providers are mocked, and the data sources
# return fixed URLs so the order payload can be checked.

mock_provider "waldur" {
  mock_data "waldur_openstack_tenant" {
    defaults = {
      name = "tenant-a"
      url  = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas = [
        { name = "vcpu", limit = 64, usage = 0 },
        { name = "ram", limit = 131072, usage = 0 },
        { name = "storage", limit = 1048576, usage = 0 },
        { name = "instances", limit = 10, usage = 0 },
        { name = "volumes", limit = 10, usage = 0 },
        { name = "volumes_size", limit = -1, usage = 0 },
      ]
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
    }
  }
  mock_data "waldur_marketplace_offering" {
    defaults = { url = "https://waldur.example.com/api/marketplace-public-offerings/vm/" }
  }
  mock_data "waldur_openstack_subnet" {
    defaults = {
      url    = "https://waldur.example.com/api/openstack-subnets/s1/"
      tenant = "https://waldur.example.com/api/openstack-tenants/t1/"
    }
  }
  mock_data "waldur_openstack_security_group" {
    defaults = { url = "https://waldur.example.com/api/openstack-security-groups/sg/" }
  }
  mock_data "waldur_openstack_flavor" {
    defaults = { url = "https://waldur.example.com/api/openstack-flavors/f1/", cores = 4, ram = 8192 }
  }
  mock_data "waldur_openstack_image" {
    defaults = { url = "https://waldur.example.com/api/openstack-images/i1/" }
  }
  mock_data "waldur_openstack_volume_type" {
    defaults = { url = "https://waldur.example.com/api/openstack-volume-types/vt/" }
  }
}

mock_provider "vault" {
  mock_data "vault_approle_auth_backend_role_id" {
    defaults = { role_id = "role-id-1" }
  }
  mock_resource "vault_generic_endpoint" {
    defaults = { write_data = { secret_id = "secret-id-1", secret_id_accessor = "accessor-1" } }
  }
}

variables {
  cluster_name = "demo"
  datacenters = {
    dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c" }
  }
  nodes = {
    cp-0 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "os-image", system_disk_gb = 40 }
    w-0  = { datacenter = "dc1", role = "worker", flavor = "m1.large", image = "os-image", system_disk_gb = 40, data_disk_gb = 100, volume_type = "ssd", labels = { "node.example.com/pool" = "general" } }
  }
  rancher_url = "https://rancher.example.com/"
  vault = {
    address    = "https://vault.example.com"
    role_name  = "demo-role"
    token_path = "secret/data/k8s/rancher/demo"
  }
}

run "orders_vms_with_rancher_user_data" {
  command = apply

  assert {
    condition     = length(waldur_openstack_instance.node) == 2
    error_message = "One VM per node is expected."
  }

  assert {
    condition     = waldur_openstack_instance.node["cp-0"].name == "demo-cp-0"
    error_message = "VM names are <cluster_name>-<node key>."
  }

  assert {
    condition     = waldur_openstack_instance.node["w-0"].system_volume_size == 40960 && waldur_openstack_instance.node["w-0"].data_volume_size == 102400
    error_message = "Disk sizes are sent in MiB."
  }

  assert {
    condition     = waldur_openstack_instance.node["cp-0"].data_volume_size == null && waldur_openstack_instance.node["cp-0"].system_volume_type == null
    error_message = "Without data_disk_gb or volume_type, no data disk and the tenant's default volume type."
  }

  assert {
    condition     = waldur_openstack_instance.node["w-0"].data_volume_type == "https://waldur.example.com/api/openstack-volume-types/vt/"
    error_message = "volume_type applies to the data disk too."
  }

  assert {
    condition     = waldur_openstack_instance.node["cp-0"].offering == "https://waldur.example.com/api/marketplace-public-offerings/vm/" && waldur_openstack_instance.node["cp-0"].project == "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
    error_message = "The VM is ordered from the tenant's VM offering into the tenant's project."
  }

  assert {
    condition     = startswith(local.user_data["cp-0"], "#cloud-config\n")
    error_message = "user_data must be a cloud-config."
  }

  assert {
    condition     = strcontains(local.user_data["cp-0"], "secret-id-1") && strcontains(local.user_data["cp-0"], "role-id-1")
    error_message = "user_data carries the node's AppRole credentials."
  }

  assert {
    condition     = strcontains(local.user_data["cp-0"], "--etcd --controlplane") && !strcontains(local.user_data["cp-0"], "--worker")
    error_message = "A control-plane node registers with the etcd and control-plane roles only."
  }

  assert {
    condition     = strcontains(local.user_data["w-0"], "--worker") && !strcontains(local.user_data["w-0"], "--etcd")
    error_message = "A worker registers with the worker role only."
  }

  assert {
    condition     = strcontains(local.user_data["w-0"], "--node-name 'demo-w-0'") && strcontains(local.user_data["w-0"], "'node.example.com/pool=general'") && strcontains(local.user_data["w-0"], "'waldur.com/node=w-0'")
    error_message = "The node registers under its VM name with its labels."
  }

  assert {
    condition     = strcontains(local.user_data["cp-0"], "VAULT_ADDR=\"https://vault.example.com\"") && strcontains(local.user_data["cp-0"], "RANCHER_URL=\"https://rancher.example.com\"") && strcontains(local.user_data["cp-0"], "/v1/auth/approle/login")
    error_message = "The fetch script gets the Vault address, AppRole mount and Rancher URL (without a trailing slash)."
  }

  assert {
    condition = yamldecode(local.user_data["cp-0"]).runcmd == [
      ["/var/opt/scripts/vault-fetch-rancher-registration.sh"],
      ["/var/opt/scripts/rancher-system-agent-install.sh"],
    ]
    error_message = "The Vault fetch runs first and the Rancher registration last."
  }

  assert {
    condition     = output.nodes["w-0"].role == "worker" && output.nodes["w-0"].datacenter == "dc1"
    error_message = "The nodes output describes every node."
  }
}

run "base_cloud_init_runs_between_fetch_and_registration" {
  command = apply

  variables {
    base_cloud_init = <<-EOT
      #cloud-config
      packages: [curl]
      write_files:
        - path: /etc/sysctl.d/90-k8s.conf
          content: "net.ipv4.ip_forward = 1\n"
      runcmd:
        - [sysctl, --system]
    EOT
  }

  assert {
    condition = yamldecode(local.user_data["cp-0"]).runcmd == [
      ["/var/opt/scripts/vault-fetch-rancher-registration.sh"],
      ["sysctl", "--system"],
      ["/var/opt/scripts/rancher-system-agent-install.sh"],
    ]
    error_message = "The base template's runcmd runs between the fetch and the registration."
  }

  assert {
    condition     = yamldecode(local.user_data["cp-0"]).packages == ["curl"] && contains([for f in yamldecode(local.user_data["cp-0"]).write_files : f.path], "/etc/sysctl.d/90-k8s.conf")
    error_message = "Other keys and files of the base template are kept."
  }
}

run "refuses_unknown_role" {
  command = plan

  variables {
    nodes = {
      n-0 = { datacenter = "dc1", role = "storage", flavor = "m1.large", image = "os-image", system_disk_gb = 40 }
    }
  }

  expect_failures = [var.nodes]
}

run "refuses_unknown_datacenter" {
  command = plan

  variables {
    nodes = {
      n-0 = { datacenter = "dc9", role = "worker", flavor = "m1.large", image = "os-image", system_disk_gb = 40 }
    }
  }

  expect_failures = [var.nodes]
}

run "refuses_a_tenant_used_twice" {
  command = plan

  variables {
    datacenters = {
      dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c" }
      dc2 = { tenant_uuid = "0b0e1d2a5f6c4e7a9b8c7d6e5f4a3b2c" }
    }
  }

  expect_failures = [var.datacenters]
}

run "refuses_base_template_writing_owned_files" {
  command = plan

  variables {
    base_cloud_init = <<-EOT
      #cloud-config
      write_files:
        - path: /etc/vault/secret-id
          content: "x"
    EOT
  }

  expect_failures = [waldur_openstack_instance.node]
}

run "user_data_is_sensitive_and_nodes_have_generations" {
  command = apply

  assert {
    condition     = issensitive(waldur_openstack_instance.node["w-0"].user_data)
    error_message = "user_data holds a SecretID and must be sensitive."
  }

  assert {
    condition     = nonsensitive(waldur_openstack_instance.node["w-0"].user_data) == local.user_data["w-0"]
    error_message = "user_data is sent as rendered; the provider keeps it although Waldur trims it."
  }

  assert {
    condition     = terraform_data.generation["w-0"].input == 0
    error_message = "A node's generation defaults to 0."
  }
}

run "a_tenant_not_ok_only_warns" {
  command = apply

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = { state = "Updating", project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/", url = "https://waldur.example.com/api/openstack-tenants/t1/" }
  }

  expect_failures = [check.tenants_ok]

  assert {
    condition     = length(waldur_openstack_instance.node) == 2
    error_message = "A tenant that is not OK must not block the plan."
  }
}

run "security_groups_and_images" {
  command = apply

  variables {
    datacenters = {
      dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c", security_groups = ["default", "k8s", "default"] }
    }
    nodes = {
      w-0 = { datacenter = "dc1", role = "worker", flavor = "m1.large", image = "6c1f7c1e-2b3a-4d5e-8f90-a1b2c3d4e5f6", system_disk_gb = 40 }
    }
  }

  assert {
    condition     = length(waldur_openstack_instance.node["w-0"].security_groups) == 1 && length(data.waldur_openstack_security_group.dc) == 2
    error_message = "Duplicate security group names are looked up and applied once."
  }

  assert {
    condition     = data.waldur_openstack_image.dc["dc1/6c1f7c1e-2b3a-4d5e-8f90-a1b2c3d4e5f6"].id == "6c1f7c1e-2b3a-4d5e-8f90-a1b2c3d4e5f6" && data.waldur_openstack_image.dc["dc1/6c1f7c1e-2b3a-4d5e-8f90-a1b2c3d4e5f6"].filters == null
    error_message = "An image given by UUID is looked up by UUID, not by name."
  }

  assert {
    condition     = data.waldur_openstack_flavor.dc["dc1/m1.large"].filters.name_exact == "m1.large"
    error_message = "A flavor given by name is looked up by name in the tenant."
  }
}

run "base_cloud_init_without_content" {
  command = apply

  variables {
    base_cloud_init = "#cloud-config\n"
  }

  assert {
    condition     = length(yamldecode(local.user_data["cp-0"]).runcmd) == 2
    error_message = "A base that is only a header adds nothing."
  }
}

run "base_cloud_init_with_empty_lists" {
  command = apply

  variables {
    base_cloud_init = "#cloud-config\nwrite_files:\nruncmd:\npackages: [curl]\n"
  }

  assert {
    condition     = length(yamldecode(local.user_data["cp-0"]).runcmd) == 2 && length(yamldecode(local.user_data["cp-0"]).write_files) == 4
    error_message = "Empty write_files and runcmd in the base add nothing."
  }
}

run "base_cloud_init_permissions_quoted" {
  command = apply

  variables {
    base_cloud_init = "#cloud-config\nwrite_files:\n  - path: /etc/x\n    permissions: '0644'\n    content: x\n"
  }

  assert {
    condition     = [for f in yamldecode(local.user_data["cp-0"]).write_files : f.permissions if f.path == "/etc/x"] == ["0644"]
    error_message = "Quoted permissions are kept as given."
  }
}

run "refuses_unquoted_permissions" {
  command = plan

  variables {
    base_cloud_init = "#cloud-config\nwrite_files:\n  - path: /etc/x\n    permissions: 0644\n    content: x\n"
  }

  expect_failures = [var.base_cloud_init]
}

run "cluster_before_an_image_is_uploaded_again" {
  command = apply
}

run "an_image_uploaded_again_leaves_nodes_alone" {
  command = plan

  override_data {
    target = data.waldur_openstack_image.dc
    values = { url = "https://waldur.example.com/api/openstack-images/uploaded-again/" }
  }

  assert {
    condition     = waldur_openstack_instance.node["cp-0"].image == "https://waldur.example.com/api/openstack-images/i1/"
    error_message = "A changed image lookup must not change (and so replace) existing nodes."
  }
}

run "subnet_by_uuid" {
  command = apply

  variables {
    datacenters = {
      dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c", subnet_uuid = "9f8e7d6c5b4a39281706f5e4d3c2b1a0" }
    }
  }

  assert {
    condition     = data.waldur_openstack_subnet.dc["dc1"].id == "9f8e7d6c5b4a39281706f5e4d3c2b1a0" && data.waldur_openstack_subnet.dc["dc1"].filters == null
    error_message = "A subnet given by UUID is looked up by UUID."
  }

  assert {
    condition     = waldur_openstack_instance.node["w-0"].ports[0].subnet == "https://waldur.example.com/api/openstack-subnets/s1/"
    error_message = "VMs get a port on that subnet."
  }
}

run "refuses_subnet_by_uuid_and_name" {
  command = plan

  variables {
    datacenters = {
      dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c", subnet_uuid = "9f8e7d6c5b4a39281706f5e4d3c2b1a0", subnet_name = "internal" }
    }
  }

  expect_failures = [var.datacenters]
}

run "refuses_subnet_of_another_tenant" {
  command = plan

  variables {
    datacenters = {
      dc1 = { tenant_uuid = "0b0e1d2a-5f6c-4e7a-9b8c-7d6e5f4a3b2c", subnet_uuid = "9f8e7d6c5b4a39281706f5e4d3c2b1a0" }
    }
  }

  override_data {
    target = data.waldur_openstack_subnet.dc
    values = {
      url    = "https://waldur.example.com/api/openstack-subnets/s9/"
      tenant = "https://waldur.example.com/api/openstack-tenants/other/"
    }
  }

  expect_failures = [data.waldur_openstack_subnet.dc]
}

run "token_field_defaults_to_token" {
  command = apply

  assert {
    condition     = strcontains(local.user_data["cp-0"], "json_string \"$${SECRET}\" token)")
    error_message = "The boot script reads the key \"token\" by default."
  }
}

run "token_field_is_configurable" {
  command = apply

  variables {
    vault = {
      address     = "https://vault.example.com"
      role_name   = "demo-role"
      token_path  = "secret/data/k8s/rancher/demo"
      token_field = "clusterToken"
    }
  }

  assert {
    condition     = strcontains(local.user_data["cp-0"], "json_string \"$${SECRET}\" clusterToken)")
    error_message = "The boot script reads the configured key."
  }
}

run "taints_default_by_role" {
  command = apply

  assert {
    condition     = strcontains(local.user_data["cp-0"], "--taint 'node-role.kubernetes.io/control-plane:NoSchedule'") && !strcontains(local.user_data["w-0"], "--taint")
    error_message = "Control-plane nodes register with the control-plane taint by default, workers with none."
  }
}

run "taints_can_be_set_and_cleared" {
  command = apply

  variables {
    nodes = {
      cp-0 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "os-image", system_disk_gb = 40, taints = [] }
      w-0  = { datacenter = "dc1", role = "worker", flavor = "m1.large", image = "os-image", system_disk_gb = 40, taints = ["dedicated=gpu:NoSchedule"] }
    }
  }

  assert {
    condition     = !strcontains(local.user_data["cp-0"], "--taint") && strcontains(local.user_data["w-0"], "--taint 'dedicated=gpu:NoSchedule'")
    error_message = "An explicit taints list replaces the role's default."
  }
}

run "refuses_malformed_taint" {
  command = plan

  variables {
    nodes = {
      w-0 = { datacenter = "dc1", role = "worker", flavor = "m1.large", image = "os-image", system_disk_gb = 40, taints = ["x'; reboot; ':NoSchedule"] }
    }
  }

  expect_failures = [var.nodes]
}

run "credentials_never_on_a_command_line" {
  command = apply

  assert {
    condition     = strcontains(local.user_data["cp-0"], "--data @-") && strcontains(local.user_data["cp-0"], "-H @\"$${HEADERS}\"")
    error_message = "The login body goes to curl on stdin and the Vault token from a file."
  }
}

run "refuses_plain_http_vault" {
  command = plan

  variables {
    vault = {
      address    = "http://vault.example.com"
      role_name  = "demo-role"
      token_path = "secret/data/k8s/rancher/demo"
    }
  }

  expect_failures = [var.vault]
}

run "allows_plain_http_vault_when_asked" {
  command = plan

  variables {
    vault = {
      address    = "http://vault.example.com:8200"
      role_name  = "demo-role"
      token_path = "secret/data/k8s/rancher/demo"
      allow_http = true
    }
  }
}

run "refuses_shell_characters_in_script_values" {
  command = plan

  variables {
    rancher_url = "https://rancher.example.com/$(reboot)"
  }

  expect_failures = [var.rancher_url]
}

run "refuses_shell_characters_in_token_path" {
  command = plan

  variables {
    vault = {
      address    = "https://vault.example.com"
      role_name  = "demo-role"
      token_path = "secret/data/k8s/rancher/demo\"; reboot; \""
    }
  }

  expect_failures = [var.vault]
}

run "quota_needs_are_summed_per_datacenter" {
  command = apply

  assert {
    condition = terraform_data.tenant_quota["dc1"].input == {
      instances = 2, volumes = 3, vcpu = 8, ram = 16384, storage = (40 + 40 + 100) * 1024
    }
    error_message = "Each node counts its flavor's cores and RAM, its disks in MiB, and one volume per disk."
  }
}

run "refuses_nodes_beyond_the_tenant_vcpu_limit" {
  command = plan

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = {
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
      url     = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas  = [{ name = "vcpu", limit = 6, usage = 0 }]
    }
  }

  expect_failures = [terraform_data.tenant_quota]
}

run "refuses_disks_beyond_the_tenant_storage_limit" {
  command = plan

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = {
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
      url     = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas  = [{ name = "storage", limit = 100 * 1024, usage = 0 }]
    }
  }

  expect_failures = [terraform_data.tenant_quota]
}

run "unlimited_quotas_pass" {
  command = plan

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = {
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
      url     = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas  = [{ name = "vcpu", limit = -1, usage = 0 }, { name = "ram", limit = -1, usage = 0 }]
    }
  }
}

run "scale_down_passes_below_a_lowered_limit" {
  command = plan

  # The tenant runs the cluster's 2 nodes (usage 8 vCPU) and its owner lowered the
  # limit to 3: shrinking to 1 node (4 vCPU) must stay possible.
  variables {
    nodes = {
      cp-0 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "os-image", system_disk_gb = 40 }
    }
  }

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = {
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
      url     = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas  = [{ name = "vcpu", limit = 3, usage = 8 }]
    }
  }
}

run "tenant_without_quotas_passes" {
  command = plan

  override_data {
    target = data.waldur_openstack_tenant.dc
    values = {
      state   = "OK"
      project = "https://waldur.example.com/api/projects/1a2b3c4d5e6f40718293a4b5c6d7e8f9/"
      url     = "https://waldur.example.com/api/openstack-tenants/t1/"
      quotas  = null
    }
  }
}
