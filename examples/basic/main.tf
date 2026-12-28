# Three control-plane nodes and two workers in one existing tenant.
#
# Credentials come from the environment:
#   WALDUR_API_URL, WALDUR_ACCESS_TOKEN   (waldur provider)
#   VAULT_ADDR, VAULT_TOKEN               (vault provider; the token's policy is in vault.tf)
#   TERRAFORM_VAULT_SKIP_CHILD_TOKEN=true (or allow auth/token/create in that policy)

terraform {
  required_version = ">= 1.10.0"
}

module "nodes" {
  source = "../.."

  cluster_name = "demo"

  datacenters = {
    dc1 = {
      tenant_uuid     = "00000000000000000000000000000001"
      subnet_name     = "internal"
      security_groups = ["default", "k8s"]
    }
  }

  nodes = {
    cp-0 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "k8s-node-image", system_disk_gb = 50 }
    cp-1 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "k8s-node-image", system_disk_gb = 50 }
    cp-2 = { datacenter = "dc1", role = "controlplane", flavor = "m1.large", image = "k8s-node-image", system_disk_gb = 50 }
    w-0  = { datacenter = "dc1", role = "worker", flavor = "m1.xlarge", image = "k8s-node-image", system_disk_gb = 50, data_disk_gb = 200 }
    w-1  = { datacenter = "dc1", role = "worker", flavor = "m1.xlarge", image = "k8s-node-image", system_disk_gb = 50, data_disk_gb = 200 }
  }

  rancher_url = "https://rancher.example.com"

  vault = {
    address    = "https://vault.example.com"
    role_name  = "demo-role"
    token_path = "secret/data/k8s/rancher/demo"
  }
}

output "nodes" {
  value = module.nodes.nodes
}
