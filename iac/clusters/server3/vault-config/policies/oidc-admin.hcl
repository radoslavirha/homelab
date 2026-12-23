# openbao.admin — everything, including sys/, auth/ and policies.
# Same grant as the userpass `admin` policy (docs/quickstart.md), plus `patch`.
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}
