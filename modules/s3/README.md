# Module `s3`

Creates secure-by-default S3 buckets from one map.

Every bucket gets: all public access blocked, ACLs disabled (`BucketOwnerEnforced`), default encryption, optional versioning, a housekeeping lifecycle rule (old versions, incomplete multipart uploads, optional expiry), and a bucket policy that denies any request not sent over TLS.

## Usage

```hcl
name_prefix = "infra-dev"
name_suffix = "123456789012" # account ID keeps names globally unique
buckets = {
  "assets" = { versioning = true, expire_noncurrent_days = 30 }
  "logs"   = { versioning = false, expire_days = 90 }
}
```

Bucket name: `<name_prefix>-<key>[-<name_suffix>]`, for example `infra-dev-assets-123456789012`.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name_prefix` | `string` | | Prefix of every bucket name |
| `name_suffix` | `string` | `""` | Optional suffix, normally the account ID |
| `buckets` | `map(object)` | `{}` | Buckets keyed by short name. See below. |
| `tags` | `map(string)` | `{}` | Mandatory root tags. They always win. |

Per bucket:

| Field | Default | Description |
|---|---|---|
| `versioning` | `true` | Keep object versions |
| `force_destroy` | `false` | Allow deleting a non-empty bucket |
| `sse_algorithm` | `"AES256"` | `AES256` or `aws:kms` |
| `kms_key_id` | `""` | KMS key when `aws:kms`; empty uses the AWS-managed key |
| `expire_noncurrent_days` | `30` | Delete old versions after N days |
| `expire_days` | `0` | Delete current objects after N days; `0` disables |
| `team` / `tags` | `""` / `{}` | `Team` tag and extra tags |

## Outputs

`bucket_names`, `bucket_arns`: maps keyed like `buckets`.
