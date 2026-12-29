# Container environment variables

This reference lists the environment variables exposed by the Helm chart and Docker Compose bundle. Start with the required and important settings. The remaining variables already have defaults or are needed only for optional features.

## Required and important settings

### Database password

- `POSTGRES_PASSWORD` and `INDEX_DB_PASSWORD` use the same required database password.
- Helm reads it from key `database.passwordKey` in `database.existingSecret`. The defaults are Secret `noves-canton-data-app-database` and key `postgres-password`.
- Compose reads `DATABASE_PASSWORD` from `.env`. The installer generates it when the example placeholder remains.



### M2M indexing authentication

For the default indexer user, the backend requires:

- `M2M_TOKEN_ENDPOINT`
- `M2M_CLIENT_ID`
- `M2M_CLIENT_SECRET`
- `M2M_AUDIENCE`

Helm reads them from `m2mIndexing.existingSecret`. Compose reads them from `.state/m2m-indexing.env`. A node
with an explicit `m2mIndexing` object instead reads its client secret or static token from the configured
file under `/m2m-indexing-secrets`; those nodes do not use the global token-source variables.

`M2M_INDEXER_ENABLED=true` remains enabled for both global and explicit node credentials. Helm and
Compose both fix it in the backend container; it does not belong in the operator-maintained M2M indexing
file. `M2M_SCOPE` is optional, as are the explicit node client-credential `audience` and `scope`.

### Installation credential files

- `INSTALLATION_KEK_FILE` (backend only): `/installation-secrets/kek`, the key-encryption key for the installation's signing key.
- `INSTALLATION_CANARY_CAPABILITY_FILE` (backend and frontend): `/installation-secrets/canary-capability`, the capability for the frontend's server-side canary call.
- Both are fixed paths, not operator settings. Helm copies the values from `installation.kek` and `installation.canary` Secrets, which it generates unless `existingSecret` is set; offline renderers such as Argo CD must set it (see [Argo CD and helm template](helm.md#argo-cd-and-helm-template)). Compose mounts `.state/installation-kek`, `.state/installation-canary-backend`, and `.state/installation-canary-frontend`, which the installer generates. Each file holds the base64 encoding of 32 random bytes with no newline and is readable only by its container's user. See [Security model](security.md#installation-credential-secrets).

### Browser authentication

The public application URL is required. Set `oidc.appUrl` in Helm or `APP_URL` in Compose. It supplies the redirect and logout URLs.

For Auth0, provide:

- `VITE_AUTH0_DOMAIN`
- `VITE_AUTH0_CLIENT_ID`
- `VITE_AUTH0_AUDIENCE`

For Keycloak, provide:

- `VITE_KEYCLOAK_URL`
- `VITE_KEYCLOAK_REALM`
- `VITE_KEYCLOAK_CLIENT_ID`

Helm uses the matching `oidc.auth0` or `oidc.keycloak` values. Compose reads the variables from `.env`. Leave the inactive provider's variables empty.

### Canton connection

- The backend detects the Canton network from the configured synchronizer alias and its authenticated identity catalog; there is no operator network selector.
- `CANTON_LOCALNET_IDENTITIES` defaults to empty. For LocalNet, set a JSON identity array in Compose's `.env` or Helm's `backend.extraEnv`. See the [LocalNet format and setup instructions](docker-compose.md#localnet).
- `SCAN_PROXY_URL` comes from `canton.scanApiUrl` in Helm or `CANTON_SCAN_API_URL` in Compose. The defaults are `http://validator-app:5003/api/validator` for Helm and `http://validator:5003/api/validator` for Compose. It must be the validator application's scan-proxy base path (including `/api/validator`), not the bare service origin. Override the value when that address is not reachable.

For Helm, add the identity array to your values file, replacing the placeholders and preserving existing `backend.extraEnv` entries:

```yaml
backend:
  extraEnv:
    - name: CANTON_LOCALNET_IDENTITIES
      value: '[{"network":"localnet","epoch":"localnet-one","migrationId":0,"synchronizerId":"global-domain::1220<64 lowercase hex characters>","dsoParty":"DSO::1220<64 lowercase hex characters>"}]'
```

Apply the values with `helm upgrade` to roll the backend pod.

Ledger API TLS and mTLS do not add container environment variables. Helm configures each connection under `canton.nodes[].tls`; its Secret is mounted only in the backend under `/certificates/nodes/<node-id>`. Compose uses `cert_file`, `client_cert_file`, `client_key_file`, and `tls_server_name` in `.state/nodes-config.json`, with certificate files mounted read-only under `/certificates`. See the [Helm](helm.md#4-create-application-secrets) or [Docker Compose](docker-compose.md#optional-ledger-api-tls-and-mtls) instructions.

### S3 features

When S3 exports are enabled, `EXPORTS_S3_BUCKET` is required. When S3 transaction-history backups are enabled, `BACKUP_S3_BUCKET` is required.

Access key and secret key variables are required only when the storage authentication method needs them:

- `EXPORTS_S3_ACCESS_KEY_ID`
- `EXPORTS_S3_SECRET_ACCESS_KEY`
- `BACKUP_S3_ACCESS_KEY_ID`
- `BACKUP_S3_SECRET_ACCESS_KEY`

Helm reads S3 settings from `exports.s3` and `backup.s3`. Compose reads them from optional `.state/storage.env`.

## Optional and defaulted settings



### Database

- `POSTGRES_DB` and `INDEX_DB_NAME` default to `canton_index`.
- `POSTGRES_USER` and `INDEX_DB_USER` default to `appuser`.
- `INDEX_DB_HOST` is generated from the database Service in Helm and fixed to `database` in Compose.
- `INDEX_DB_PORT` defaults to `5432`.
- `PGDATA` is set by Compose to `/home/postgres/pgdata/data`.
- PostgreSQL server tuning (Helm `database.postgresql.*` and `database.shmSize`, or Compose `.env`):
  - `POSTGRES_SHARED_BUFFERS` defaults to `512MB`. Scale to roughly 25% of database memory on larger deployments, and increase `database.shmSize` (default `1Gi`) in Helm accordingly.
  - `POSTGRES_EFFECTIVE_CACHE_SIZE` defaults to `2GB`. Scale to roughly 50–75% of database memory.
  - `POSTGRES_WORK_MEM` defaults to `16MB`.
  - `POSTGRES_MAINTENANCE_WORK_MEM` defaults to `256MB`.
  - `POSTGRES_MAX_CONNECTIONS` defaults to `200`.
  - `POSTGRES_MAX_WAL_SIZE` defaults to `8GB` and `POSTGRES_CHECKPOINT_TIMEOUT` defaults to `15min`.
  - In Helm, `database.postgresql.extraArgs` passes additional PostgreSQL flags (for example `["-c", "random_page_cost=1.1"]`).

For PostgreSQL query identifiers, I/O timing, and externally managed database setup,
see [Database observability](database-observability.md).



### Backend

- `ALLOW_PRIVATE_WEBHOOK_TARGETS` defaults to `false`.
- `NODES_CONFIG_FILE_PATH` is fixed to `/config/nodes-config.json`.
- `M2M_SCOPE` is optional.

Database and read-model tuning:

- `INDEX_DB_WRITE_BATCH_SIZE` defaults to `250`. Lower it for constrained storage.
- `DATABASE_MAX_POOL_SIZE` defaults to `40` in Helm and `20` in Compose or the backend when unset (range `1–1000`). Limits connections per backend pool; it does not change PostgreSQL's server connection limit. A larger pool can increase database CPU, memory and I/O pressure.
- `DATABASE_CONNECTION_TIMEOUT_SECONDS` defaults to `15` (range `1–300`). Limits waiting to open or acquire a database connection.
- `DATABASE_COMMAND_TIMEOUT_SECONDS` defaults to `120` in Helm and `30` in Compose or the backend when unset (range `1–3600`). Sets the default SQL command timeout. Individual operations, request cancellation, and server-side statement timeouts can impose different deadlines. It does not extend the connection-acquisition timeout.

  These three settings apply when the backend builds its connection string from the individual `INDEX_DB_*` settings. An explicit `INDEX_DB_CONNECTION_STRING` retains precedence; adjust or remove that override to use the standalone settings. Configuration changes require a backend restart. Increasing timeouts does not remove database contention and can keep connections occupied longer.
- `DATABASE_MAX_PARALLEL_WORKERS_PER_GATHER` defaults to `0`. Increase it only when parallel PostgreSQL queries fit the pod's shared memory.
- `DATABASE_TEMP_FILE_LIMIT_MB` is supported in **4.2.9+**, is unset by default in Helm and Compose,
  and accepts an integer from `1` to `2097151` MiB. It sets a finite temporary-file budget per
  PostgreSQL process, including individual parallel workers; it does not increase physical storage.
  `8192` allows 8 GiB. Automatic startup applies it to the runtime role and validates a fresh
  connection. Restricted migration owners need an administrator to preconfigure the same global
  runtime-role default; `validate` mode never changes it. Unlike the connection tuning above, this
  setting also applies with `INDEX_DB_CONNECTION_STRING`. Restart the backend after a change.
  Omitting it preserves the earlier 2 GiB validation ceiling. Before downgrading to an older backend,
  restore 2048 MiB or less using 4.2.9 and restart. If already rolled back, an administrator can run
  `ALTER ROLE "<runtime-role>" SET temp_file_limit = '2GB';` and recycle runtime connections; restore any conflicting database/session override too.
  The setting is global to the runtime role, so use a dedicated role on shared servers. A larger budget is not a fix for lock timeouts.
- `DATABASE_SYNCHRONOUS_COMMIT` defaults to `off`. Changing it trades ingestion throughput for stronger synchronous WAL durability.
- `READ_MODEL_TOTAL_CAPACITY` defaults to `4`.
- `READ_MODEL_RESERVED_LIVE_CAPACITY` defaults to `1` and must remain lower than total capacity.
- `DATABASE_VOLUME_CAPACITY` is the size of the volume the database is stored on, written the way the
  storage is requested (`256Gi`, `500G`) or as plain bytes. A release that changes how transaction
  history is defined rebuilds every materialization, writing the new copy beside the one still being
  served, so the database is briefly larger than its settled size. Background indexing pauses at 85%
  of this figure by default and resumes below 82.45%, instead of filling the volume.
  Reads and live indexing are never held back by it. Unset, or `0`, leaves the limit unevaluated and
  is the behaviour of earlier releases.

  The Helm chart fills it in from `database.persistence.size`, which is the right answer only when
  the chart creates the claim from that value. On an existing claim, and while `migration.enabled`
  runs the database on `migration.existingClaim`, the chart renders `0` and the size has to be given
  in `backend.performance.readModel.databaseVolumeCapacity`. Compose installations set it themselves.

  Nothing in the app measures the disk, so expanding the volume does not lift a pause on its own:
  raise this figure with it. A figure smaller than the database pauses background indexing with no
  way back, which the app reports as an error at startup.

  The figure the app compares against it is the size of the database. A volume also carries the
  write-ahead log and temporary files, which is why the default limit sits at 85% rather than at the brim.
  On a volume shared with anything other than this database, declare the share this database may
  use rather than the size of the disk.

  Space a retired generation leaves behind is returned by rebuilding the affected indexes, which
  the app does by itself, one at a time, after a generation is retired. This requires the database
  role the app connects as to own its tables, which is the case for every installation the chart or
  the Compose bundle creates. An installation that migrates as one role and runs as another keeps
  working but reclaims nothing, and says so in the log.
- `DATABASE_VOLUME_USAGE_LIMIT` sets the fraction of the declared database capacity at which
  background indexing pauses. It defaults to `0.85`; use a finite number greater than `0` and at
  most `1`. Helm uses `backend.performance.readModel.databaseVolumeUsageLimit` as a numeric value
  (for example, `databaseVolumeUsageLimit: 0.9` in your values file). On the command line use
  `--set-json backend.performance.readModel.databaseVolumeUsageLimit=0.9`: `--set` passes the
  value as a string, which the chart rejects. After a pause, usage must fall
  below 97% of the chosen limit before indexing resumes: the default resumes below 82.45%, and a
  limit of `0.9` resumes below 87.3%. Changing the setting requires a backend restart. It has no
  effect when `DATABASE_VOLUME_CAPACITY` is unset or `0`.

  This setting requires a Data App release later than 4.2.7. Backends 4.2.7 and earlier
  ignore it and always pause at 85%.

  Check actual free disk space before raising the limit. This comparison uses database size and
  the declared capacity, not measured filesystem usage; it does not include WAL, temporary files,
  or other data on the volume. Raising it adds no storage and does not override other resource
  safeguards. Keep sufficient space for those files, background work, and ongoing ledger growth.
- `BACKGROUND_INDEXING_DUTY_PERCENT` defaults to `100`. Values from `1` through `99` pace background indexing.

**Export selection limits**

For indexed transaction and cost-basis exports, the row limit covers all parties in
one export. The backend selects rows in pages within a single database snapshot.
File generation and public scan candidate collection have separate limits.

| Compose variable | Helm value | Default | Whole number range |
|---|---|---|---|
| `ACCOUNTING_EXPORT_MAX_ROWS` | `backend.accountingExport.maxRows` | 1000000 | 1 to 100000000 rows |
| `ACCOUNTING_EXPORT_SELECTION_TIMEOUT_SECONDS` | `backend.accountingExport.selectionTimeoutSeconds` | 30 | 1 to 3600 seconds |

The timeout applies to each SQL statement during selection, including any time
that statement spends waiting for a lock. With the default of 30 seconds, an
export can spend several minutes selecting rows if each statement finishes
within 30 seconds. The overall job runtime limit still applies. You can change
the selection timeout independently of `DATABASE_COMMAND_TIMEOUT_SECONDS`.
The backend rejects out-of-range values at startup.

If the export exceeds the row limit, try a shorter date range or fewer parties.
Check free disk space before raising the cap. If a page times out, check database
load and indexing lag before increasing the timeout. Live indexing can record
progress during selection, but a long snapshot delays cleanup of old row versions.

Stream delivery tuning:

- `STREAM_POLL_INTERVAL_MS` defaults to `5000`.
- `STREAM_PAGE_SIZE` defaults to `100`.
- `STREAM_RETRY_DELAY_MS` defaults to `2000`.
- `STREAM_WEBSOCKET_BUFFER_LIMIT` defaults to `10000`.
- `STREAM_DATABASE_TIMEOUT_SECONDS` defaults to `60`.
- `STREAM_DEDUPLICATION_WINDOW_RECORDS` defaults to `1000000`.
- `STREAM_DELIVERY_RECENCY_MINUTES` defaults to `1440`.

Helm exposes these as typed `backend.performance` and `backend.streaming` values. Compose exposes the matching variables in `.env`. `backend.extraEnv` remains available for backend settings that are not part of this supported tuning surface.



### Frontend

- `BACKEND_BASE_URL` is generated from the backend Service.
- `CANTON_DATA_APP_URL` is set by Helm from `oidc.appUrl`.
- `VITE_AUTH0_REDIRECT_URI`, `VITE_AUTH0_LOGOUT_URL`, `VITE_KEYCLOAK_REDIRECT_URI`, and `VITE_KEYCLOAK_LOGOUT_URL` are generated from the public application URL.
- `EMBED_ALLOWED_ORIGINS` is empty by default. Set exact comma-separated origins in Compose, or use `embedded.allowedOrigins` in Helm.
- `PORT` is set to `3000` by Compose.



### S3

- `EXPORTS_S3_ENDPOINT_URL`, `EXPORTS_S3_REGION`, and `EXPORTS_S3_SESSION_TOKEN` are optional.
- `BACKUP_S3_ENDPOINT_URL`, `BACKUP_S3_REGION`, and `BACKUP_S3_SESSION_TOKEN` are optional.



### Migration

`DATABASE_EXPECTED_SOURCE=v3` is set automatically during a v3.16.1 migration and is absent otherwise.

See [Helm installation](helm.md), [Docker Compose installation](docker-compose.md), [Auth0 configuration](authentication/auth0.md), and [Keycloak configuration](authentication/keycloak.md) for setup procedures.
