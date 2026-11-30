# Module `ecr`

Creates any number of ECR repositories from one map. Each repository gets a lifecycle policy and, when cross-account access is configured, a repository policy.

## Usage

```hcl
repositories = {
  "dev/app1/api" = { team = "backend", image_tag_mutability = "MUTABLE", max_image_count = 10 }
}
tags = { Environment = "dev" }
```

The map key is the repository name (`/` is allowed as a namespace separator). Removing a key destroys that repository; renaming a key destroys and recreates it.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `repositories` | `map(object)` | `{}` | Repositories keyed by name. See below. |
| `tags` | `map(string)` | `{}` | Mandatory root tags. They always win over per-repository tags. |

Per repository:

| Field | Default | Description |
|---|---|---|
| `repository_name` | `""` | Explicit name instead of the map key |
| `image_tag_mutability` | `"IMMUTABLE"` | `MUTABLE` or `IMMUTABLE` |
| `scan_on_push` | `true` | Basic scan on push |
| `force_delete` | `false` | Allow deleting a repository that still has images |
| `encryption_type` / `kms_key` | `"AES256"` / `""` | `AES256` or `KMS` (with optional key) |
| `lifecycle_policy` | `""` | Raw JSON; empty uses the default two-rule policy |
| `max_image_count` | `20` | Default policy: keep the newest N images |
| `untagged_expire_days` | `7` | Default policy: expire untagged images after N days |
| `pull_account_ids` / `push_account_ids` | `[]` | Cross-account pull / push (push includes pull) |
| `push_principal_arns` | `[]` | Only these principals may push |
| `repository_policy` | `""` | Raw JSON that replaces the generated policy |
| `team` / `tags` | `""` / `{}` | `Team` tag and extra tags |

## Outputs

`repository_arns`, `repository_names`, `repository_urls`, `registry_ids`: maps keyed like `repositories`.
