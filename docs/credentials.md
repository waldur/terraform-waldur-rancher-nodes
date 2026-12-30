# Credentials

The module takes no credentials as variables. Its two providers read them from the environment.

| Variable | Secret | What it is for |
|---|---|---|
| `WALDUR_API_URL` | no | Waldur API, e.g. `https://waldur.example.com/api/` |
| `WALDUR_ACCESS_TOKEN` | **yes** | Look up tenants and their flavors, images and networks; order and terminate VMs |
| `VAULT_ADDR` | no | Vault, as reached from where `tofu` runs |
| `VAULT_TOKEN` | **yes** | Read the AppRole's role ID and mint SecretIDs |
| `TERRAFORM_VAULT_SKIP_CHILD_TOKEN` | no | `true`, unless the Vault token may create child tokens |

`VAULT_ADDR` and the `vault.address` input are the same Vault seen from two places: the first from
`tofu`, the second from the VMs. They may differ.

Under Crossplane, keep them in one Secret in the `Workspace`'s namespace and pass them with
`secretKeyRef`, as in [examples/crossplane](../examples/crossplane).

## Waldur token

Use a dedicated user, not a person's and not staff. It needs a role with these permissions in **every
project that owns one of the tenants**, on the project or on its organization:

| Permission | Without it |
|---|---|
| `ORDER.CREATE` | The VM order is refused (403) |
| `ORDER.APPROVE_PRIVATE` | The order waits for someone to approve it: a tenant's VM offering is private |
| `ORDER.LIST` | The order is placed but cannot be read back (404): **the VM is created, and the next run drops it from the state and orders another** |
| `RESOURCE.LIST` | A VM cannot be terminated (404) |
| `RESOURCE.TERMINATE` | A VM cannot be terminated (403) |

The lookups need no permission beyond membership in the project. Waldur's stock project roles
*Project administrator* and *Project manager* have all five, and more; a custom role with only these
is tighter.

This is the smallest set, tested by creating, replacing and destroying nodes as such a user.
Offerings can add rules of their own: with a purchase order required, or automatic approval
disabled, an order waits for a review whatever the role.

Grant all five before the first apply.

## Vault token

The policy covers one cluster's AppRole:

```hcl
path "auth/<approle_backend>/role/<role_name>/role-id"   { capabilities = ["read"] }
path "auth/<approle_backend>/role/<role_name>/secret-id" { capabilities = ["update"] }
```

A token serving several clusters can use `+` for `<role_name>`. It can then mint a SecretID for
**every** AppRole on that mount, so give the clusters a mount of their own.

A static token expires, and then every plan fails. Use a periodic token and renew it, or another
[auth method of the Vault provider](https://registry.terraform.io/providers/hashicorp/vault/latest/docs#vault-authentication-configuration-options).

The AppRole itself, which the VMs log in with, only needs `read` on `vault.token_path`.

## Who can read what

- **The state** holds every SecretID the module minted. Until its VM boots, a SecretID is enough,
  with the role ID, to read the registration token. Restrict the state backend: with the Kubernetes
  backend it is a Secret, `tfstate-<workspace>-<suffix>`.
- **`user_data`** holds the same SecretID and is shown to anyone who can read the VM in Waldur.
- **The registration token** is in neither: only Vault and the booting VM see it.
