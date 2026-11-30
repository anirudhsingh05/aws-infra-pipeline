# Module `sqs`

Creates SQS queues from one map. Each queue can get its own dead-letter queue and redrive policy. Messages are encrypted at rest (SQS-managed keys by default, or a KMS key).

## Usage

```hcl
name_prefix = "infra-dev"
queues = {
  "orders"        = { visibility_timeout_seconds = 60, max_receive_count = 5 }
  "notifications" = { fifo = true }
}
```

Queue name: `<name_prefix>-<key>` (`.fifo` appended for FIFO queues). The dead-letter queue is `<name>-dlq`.

## Inputs

| Name | Type | Default | Description |
|---|---|---|---|
| `name_prefix` | `string` | | Prefix of every queue name |
| `queues` | `map(object)` | `{}` | Queues keyed by short name. See below. |
| `tags` | `map(string)` | `{}` | Mandatory root tags. They always win. |

Per queue:

| Field | Default | Description |
|---|---|---|
| `fifo` | `false` | FIFO queue with content-based deduplication |
| `visibility_timeout_seconds` | `30` | 0 to 43200 |
| `message_retention_seconds` | `345600` | 60 to 1209600 |
| `delay_seconds` | `0` | Delivery delay |
| `receive_wait_time_seconds` | `10` | Long polling |
| `dlq_enabled` | `true` | Create a dead-letter queue and redrive policy |
| `max_receive_count` | `5` | Receives before a message moves to the DLQ |
| `dlq_retention_seconds` | `1209600` | Retention of the DLQ |
| `kms_key_id` | `""` | KMS key; empty uses SQS-managed encryption |
| `team` / `tags` | `""` / `{}` | `Team` tag and extra tags |

## Outputs

`queue_urls`, `queue_arns`, `dlq_arns`: maps keyed like `queues`.
