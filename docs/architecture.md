# Architecture

The module turns a map of nodes into VMs that join a Rancher custom cluster on their own. It talks
to two systems, Waldur and Vault; the VMs talk to Vault and Rancher. It never talks to Rancher
itself.

## Components

```mermaid
flowchart LR
    caller["Caller<br/>(Crossplane Workspace or tofu CLI)"]
    subgraph run["tofu run"]
        module["This module"]
        wp["waldur/waldur provider"]
        vp["hashicorp/vault provider"]
    end
    state[("State<br/>sensitive")]
    waldur["Waldur"]
    openstack["OpenStack tenants<br/>created beforehand"]
    vault["Vault"]
    vm["Node VM"]
    rancher["Rancher"]

    caller -->|"variables and credentials"| module
    module --> wp
    module --> vp
    module <--> state
    wp -->|"look up, order, terminate"| waldur
    vp -->|"read role ID, mint SecretIDs"| vault
    waldur --> openstack
    openstack --> vm
    vm -->|"SecretID for registration token"| vault
    vm -->|"register"| rancher
```

## Creating a node

```mermaid
sequenceDiagram
    participant O as Cluster owner
    participant M as Module
    participant V as Vault
    participant W as Waldur
    participant N as Node VM
    participant R as Rancher

    O->>R: Create the custom cluster
    O->>V: Create its AppRole, store the registration token
    Note over O,V: Both must exist before the module runs
    O->>M: Apply (cluster, datacenters, nodes)
    M->>W: Look up tenant, offering, subnet, flavor, image
    M->>M: Check that the nodes fit the tenant's limits
    M->>V: Read the AppRole's role ID
    M->>V: Mint one single-use SecretID per node
    M->>W: Order one VM per node, cloud-init in user_data
    W-->>N: Create and boot the VM
    M->>W: Wait for the order, record the VM in the state
    N->>V: Log in with the role ID and SecretID
    V-->>N: Registration token
    N->>R: Download the system agent, register
    R-->>N: RKE2 plan
```

The apply ends when the VM exists in Waldur, not when the node is ready: a node that fails to
register is only visible in Rancher.

"Cluster owner" is whatever prepares the cluster. In a Crossplane composition it is the composition
itself, which must hold the `Workspace` back until the registration token is in Vault.

## Removing a node

Remove the node from Rancher first, then its key from `nodes`. The module submits a termination
order for that VM and waits for it. Other nodes and the tenant are not touched. See
[Operating it](../README.md#operating-it) for scaling, recycling and deleting a cluster.

## What lives where

| Data | Where | Lifetime |
|---|---|---|
| Which VMs belong to the cluster | OpenTofu state | The cluster's; if lost, the VMs are ordered again |
| Rancher registration token | Vault only | The cluster's; the module never reads it |
| A node's SecretID | State, and the VM's `user_data` in Waldur | Until the first boot spends it, or `secret_id_ttl` |
| Waldur and Vault credentials | The caller's environment | See [credentials.md](credentials.md) |
