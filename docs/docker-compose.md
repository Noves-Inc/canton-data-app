# Docker Compose installation

Use these instructions to install the Noves Data App with Docker Compose. The examples attach the app to `splice-validator_splice_validator` and use `participant:5001` and `http://validator:5003/api/validator`. Set the network, participant address, and scan API URL to match your deployment when those defaults do not apply.

These instructions keep the configuration in local files.

See [Container environment variables](environment-variables.md) for the variables injected into each container and whether they require operator input.

## 1. Check the host

The installer requires Docker Compose v2, `curl`, `jq`, `openssl`, and Python 3 (`python3`) on the host.
Python uses only its standard library to validate and upgrade retained image pins before containers are changed.

The Noves Data App adds a database, backend, and frontend to the validator host. Check CPU, memory, and disk before starting; the initial indexing will incur some load.
Find a Docker network that the app can use to reach the Ledger API and scan API. The default network name is shown here:

```bash
docker network inspect splice-validator_splice_validator >/dev/null
```

If your deployment uses another network, record its name for `CANTON_DOCKER_NETWORK`. The participant and scan API containers do not need specific Compose service names.

The shipped `.env.example` pins `BACKEND_IMAGE=`, `FRONTEND_IMAGE=`, and `DATABASE_IMAGE=` by tag and digest. Use all three references from the same release. If Noves supplied registry credentials for your release, authenticate with the named registry before running the installer.

## 2. Prepare the installation files

From a checkout of this repository:

```bash
export APP_INSTALL_DIR=/opt/noves-canton-data-app
mkdir -p "$APP_INSTALL_DIR/docker-compose/.state/certificates"
cp docker-compose/.env.example "$APP_INSTALL_DIR/docker-compose/.env"
cp docker-compose/config/nodes-config.json \
  "$APP_INSTALL_DIR/docker-compose/.state/nodes-config.json"
```

Edit `.env`:

- replace `APP_URL` with the public frontend URL;
- leave the three image references pinned;
- set `CANTON_DOCKER_NETWORK` if the validator uses a nonstandard network;
- set `CANTON_SCAN_API_URL` only if `http://validator:5003/api/validator` is not reachable;
- ensure the configured `synchronizer_alias` identifies the participant's Global Synchronizer; and
- configure exactly one browser OIDC provider.

The backend detects mainnet, testnet, or devnet automatically from the exact synchronizer identity. Unknown or conflicting identities keep readiness false instead of guessing.

For embedded mode, add the exact, comma-separated origins allowed to host the iframe to `.env` (wildcards are not supported):

```dotenv
EMBED_ALLOWED_ORIGINS=https://host.example.com
```

Omit the setting for a standalone deployment. See the [embedded mode guide](../embedded_mode.md).

### LocalNet

For LocalNet, set `CANTON_LOCALNET_IDENTITIES` in `.env` to match your network. Leave it empty for mainnet, testnet, and devnet.

Use a single-quoted JSON array on one line:

```dotenv
CANTON_LOCALNET_IDENTITIES='[{"network":"localnet","epoch":"localnet-one","migrationId":0,"synchronizerId":"global-domain::1220<64 lowercase hex characters>","dsoParty":"DSO::1220<64 lowercase hex characters>"}]'
```

Replace the placeholders with your synchronizer ID and DSO party, and use your network's migration ID. Find the synchronizer ID in the participant's connected synchronizers; obtain the DSO party and migration ID from your LocalNet operator or deployment configuration.

Each array entry must contain exactly these fields:

| Field | Value |
|---|---|
| `network` | `localnet` |
| `epoch` | A name for this LocalNet instance: 1–128 lowercase letters, digits, or hyphens, starting with a letter or digit. |
| `migrationId` | The network's migration ID, a nonnegative integer. |
| `synchronizerId` | The full synchronizer ID: `global-domain::1220` followed by 64 lowercase hexadecimal characters. |
| `dsoParty` | The DSO party (not the validator party): `DSO::1220` followed by 64 lowercase hexadecimal characters. |

Set the node's `synchronizer_alias` in `.state/nodes-config.json` to that synchronizer's alias. Include additional identities in the array for other LocalNets or earlier migrations whose history you need to index.

Keep `epoch` unchanged across restarts and migrations of the same LocalNet. For a new LocalNet instance, use a new epoch and a fresh Data App database. The backend rejects a different epoch for a node already recorded in the database.

For an existing installation, update `compose.yaml` to include this setting, then recreate the backend after editing `.env`:

```bash
cd "$APP_INSTALL_DIR/docker-compose"
docker compose --env-file .env -f compose.yaml up -d --no-deps --force-recreate backend
```

A container restart alone does not apply environment changes. If readiness stays false at `network-identity`, check the backend logs and compare the configured alias and ID with the participant's connected synchronizers.

### Optional Ledger API TLS and mTLS

`cert_file` verifies the participant's server certificate with a private CA. It accepts either one DER certificate or a PEM bundle containing multiple trust anchors; it is not a client certificate. When the Ledger API requires mTLS, copy the unencrypted PEM client identity into the mounted certificate directory:

```bash
cp /secure/path/ca.crt "$APP_INSTALL_DIR/docker-compose/.state/certificates/ca.crt"
cp /secure/path/client.crt "$APP_INSTALL_DIR/docker-compose/.state/certificates/client.crt"
cp /secure/path/client.key "$APP_INSTALL_DIR/docker-compose/.state/certificates/client.key"
chmod 600 "$APP_INSTALL_DIR/docker-compose/.state/certificates/"*
```

Set the primary node fields in `.state/nodes-config.json`:

```json
"cert_file": "/certificates/ca.crt",
"client_cert_file": "/certificates/client.crt",
"client_key_file": "/certificates/client.key",
"tls_server_name": "ledger.example.com"
```

The client certificate and key must be configured together. `client.crt` may contain the leaf followed by intermediate certificates. Omit `cert_file` or leave it empty when the participant certificate uses normal system trust. A client pair or `tls_server_name` still enables TLS; the app never falls back to plaintext after any TLS setting is configured. `tls_server_name` controls SNI and hostname verification when `addr` is an internal service name that is not in the participant certificate SAN.

The installer rejects paths outside `/certificates`, missing files, partial client pairs, and files the non-root backend cannot read. After pulling the backend image, it uses a root one-shot container to set the certificate directory to group `1654` with mode `0750` and configured files to group `1654` with mode `0440`. This gives the backend's non-root user access without making the private key world-readable. It stores only paths in `nodes-config.json`; certificate and key contents remain in `.state/certificates` and are mounted read-only.

Certificates are loaded into long-lived channels at backend startup. To rotate them, first configure the participant to accept both old and new client issuers or identities for the transition. Copy each replacement to a temporary file in `.state/certificates`, then rename all replacements into place before restarting anything. Rerun `install-compose.sh` with the same `--directory` to restore group `1654` and `0440` permissions, then reload the channels:

```bash
cd "$APP_INSTALL_DIR/docker-compose"
docker compose --env-file .env -f compose.yaml restart backend
```

For an unrelated server-CA rollover, create `ca-bundle.pem` with the old root followed by the new root. Point `cert_file` at that bundle, restart the backend, and verify it still reaches the participant using the old certificate. Then switch the participant to its new certificate and verify connectivity. Finally replace the bundle with the new root only and restart the backend again. If a trust-overlap bundle or cross-signed participant certificate is not available, schedule a maintenance window instead. For a client-identity rollover, keep both client identities trusted until the restarted backend is healthy.

See [Configure the validator party](account-setup.md#configure-the-validator-party) to set the validator identity before startup.

## 3. Configure browser login and M2M indexing

Create separate browser and M2M indexing clients. Do not reuse the validator's client.

- [Keycloak](authentication/keycloak.md)
- [Auth0](authentication/auth0.md)

For Keycloak, `.env` contains the public browser settings:

```dotenv
APP_URL=https://data.example.com
VITE_AUTH0_DOMAIN=
VITE_AUTH0_CLIENT_ID=
VITE_AUTH0_AUDIENCE=
VITE_KEYCLOAK_URL=https://keycloak.example.com
VITE_KEYCLOAK_REALM=canton
VITE_KEYCLOAK_CLIENT_ID=noves-canton-data-app-browser
```

Create `.state/m2m-indexing.env` with the dedicated machine client:

```dotenv
M2M_TOKEN_ENDPOINT=https://keycloak.example.com/realms/canton/protocol/openid-connect/token
M2M_CLIENT_ID=noves-canton-data-app-m2m-indexing
M2M_CLIENT_SECRET=replace-with-the-generated-client-secret
M2M_AUDIENCE=https://canton.network.global
M2M_SCOPE=daml_ledger_api
```

The M2M indexing token's exact `sub` must match a Canton user with only `CanReadAsAnyParty`. When at least one node needs the global fallback, the installer treats a missing or invalid global M2M indexing file as an error instead of silently starting without M2M indexing. An unused invalid `.state/m2m-indexing.env` does not block an all-explicit node configuration.

### Multiple nodes with global M2M indexing credentials

Each entry in `.state/nodes-config.json` is connected and indexed independently. `primaryNodeId` selects only the default node used when a request omits `nodeId`; it does not create a leader/follower relationship.

For example, two participants that accept the same `.state/m2m-indexing.env` credentials can use:

```json
{
  "primaryNodeId": "validator-a",
  "nodes": {
    "validator-a": {
      "addr": "participant-a:5001",
      "validator_party": "ValidatorA::...",
      "synchronizer_alias": "global"
    },
    "validator-b": {
      "addr": "participant-b:5001",
      "validator_party": "ValidatorB::...",
      "synchronizer_alias": "global"
    }
  }
}
```

Omitting the per-node `m2mIndexing` object selects the global credentials. The same M2M token is presented to each participant, so its exact `sub` must exist as a Canton user with only `CanReadAsAnyParty` on every distinct participant. This is one shared user ID provisioned independently on each participant, not multiple users per validator.

`validator_party` is an optional override for automatic discovery, and `synchronizer_alias` defaults to `global`. Add the TLS fields described above when a participant does not accept plaintext Ledger API connections.

### Optional node-specific M2M indexing credentials

`.state/m2m-indexing.env` remains the default global M2M indexing identity. For an individual node, add a
`m2mIndexing` object to that node in `.state/nodes-config.json`; it takes precedence over the global
file. Use either client credentials with a secret file or a static token file. The backend fails
closed when an explicit object is incomplete or its file is unreadable; it does not fall back to
`.state/m2m-indexing.env` for that node.

Keep secret values out of `nodes-config.json`. Initially create the directory with mode `0700` and
every secret file with mode `0600`. Before startup, the installer uses the pinned backend image as a
root one-shot container to assign the root and referenced subdirectories to group `1654` with mode
`0750`, and referenced files to group `1654` with mode `0440`. It then proves the backend container
user can read every configured file. Compose mounts the directory read-only only into the backend at
`/m2m-indexing-secrets`, never into the frontend:

```bash
install -d -m 0700 "$APP_INSTALL_DIR/docker-compose/.state/m2m-indexing-secrets/main-node"
install -m 0600 /secure/path/m2m-indexing-client-secret \
  "$APP_INSTALL_DIR/docker-compose/.state/m2m-indexing-secrets/main-node/client-secret"
```

For client credentials, the nonsecret endpoint metadata stays in the node configuration while the
secret stays in the mounted file:

```json
"m2mIndexing": {
  "token_endpoint": "https://auth.example.com/oauth/token",
  "client_id": "noves-canton-data-app-m2m-indexing",
  "audience": "https://canton.network.global",
  "scope": "daml_ledger_api",
  "client_secret_file": "/m2m-indexing-secrets/main-node/client-secret"
}
```

For a static token, use only `"static_token_file": "/m2m-indexing-secrets/main-node/token"`. Restart
the backend after changing either secret file because M2M indexing clients are created at startup.
`M2M_INDEXER_ENABLED=true` remains required and active with either explicit source; only the global
token-source variables are bypassed for that node. Rerun the installer after adding or replacing a
secret file so it reapplies and verifies the constrained permissions before restarting the backend.

## 4. Create the M2M indexing user

Use your validator's administrator procedure to obtain a short-lived Ledger API administrator token. The example below reads the settings used by Canton's Compose bundle. If your deployment stores them elsewhere, export the same values from your own secret manager. Set `M2M_INDEXING_USER_ID` to the exact `sub` from the M2M indexing token check in the Keycloak or Auth0 guide:

```bash
export VALIDATOR_DIR=/path/to/splice-node/docker-compose/validator
export M2M_INDEXING_USER_ID='replace-with-the-exact-m2m-indexing-token-subject'
export PARTICIPANT_ADDRESS=participant:5001

set -a
. "$VALIDATOR_DIR/.env"
. "$APP_INSTALL_DIR/docker-compose/.env"
set +a

: "${AUTH_WELLKNOWN_URL:?missing from the validator .env}"
: "${VALIDATOR_AUTH_CLIENT_ID:?missing from the validator .env}"
: "${VALIDATOR_AUTH_CLIENT_SECRET:?missing from the validator .env}"
: "${LEDGER_API_AUTH_AUDIENCE:?missing from the validator .env}"
: "${LEDGER_API_AUTH_SCOPE:?missing from the validator .env}"

ADMIN_TOKEN_URL="$(
  curl -fsS "$AUTH_WELLKNOWN_URL" | jq -er '.token_endpoint'
)"
export PARTICIPANT_ADMIN_TOKEN="$(
  curl -fsS --request POST "$ADMIN_TOKEN_URL" \
    --header 'content-type: application/x-www-form-urlencoded' \
    --data-urlencode grant_type=client_credentials \
    --data-urlencode client_id="$VALIDATOR_AUTH_CLIENT_ID" \
    --data-urlencode client_secret="$VALIDATOR_AUTH_CLIENT_SECRET" \
    --data-urlencode audience="$LEDGER_API_AUTH_AUDIENCE" \
    --data-urlencode scope="$LEDGER_API_AUTH_SCOPE" |
    jq -er '.access_token'
)"
unset VALIDATOR_AUTH_CLIENT_SECRET
```

The validator's `AUTH_WELLKNOWN_URL` is an OpenID Connect discovery URL. It is not a token endpoint; the command above resolves `token_endpoint` from the discovery document.

Use a pinned `grpcurl` container on the validator network:

```bash
export GRPCURL_IMAGE='fullstorydev/grpcurl:v1.9.3@sha256:085e183ca334eb4e81ca81ee12cbb2b2737505d1d77f5e33dabc5d066593d998'
```

The example uses `-plaintext`. For an mTLS-only Ledger API, add `--volume "$APP_INSTALL_DIR/docker-compose/.state/certificates:/certificates:ro"` to each `docker run` command and replace `-plaintext` with `-cacert /certificates/ca.crt -cert /certificates/client.crt -key /certificates/client.key -authority ledger.example.com` for the user-management calls.

The backend discovers the live participant identity through this authenticated Ledger API connection.

Create the Canton user with the M2M indexing token's exact subject:

```bash
docker run --rm \
  --network "$CANTON_DOCKER_NETWORK" \
  --env PARTICIPANT_ADMIN_TOKEN \
  "$GRPCURL_IMAGE" \
  -plaintext -expand-headers \
  -H 'authorization: Bearer ${PARTICIPANT_ADMIN_TOKEN}' \
  -d "{\"user\":{\"id\":\"${M2M_INDEXING_USER_ID}\"},\"rights\":[{\"canReadAsAnyParty\":{}}]}" \
  "$PARTICIPANT_ADDRESS" \
  com.daml.ledger.api.v2.admin.UserManagementService/CreateUser
```

If `CreateUser` reports that the user already exists, inspect its rights before changing anything:

```bash
docker run --rm \
  --network "$CANTON_DOCKER_NETWORK" \
  --env PARTICIPANT_ADMIN_TOKEN \
  "$GRPCURL_IMAGE" \
  -plaintext -expand-headers \
  -H 'authorization: Bearer ${PARTICIPANT_ADMIN_TOKEN}' \
  -d "{\"userId\":\"${M2M_INDEXING_USER_ID}\"}" \
  "$PARTICIPANT_ADDRESS" \
  com.daml.ledger.api.v2.admin.UserManagementService/ListUserRights

unset PARTICIPANT_ADMIN_TOKEN PARTICIPANT_ADDRESS VALIDATOR_AUTH_CLIENT_ID \
  AUTH_WELLKNOWN_URL ADMIN_TOKEN_URL LEDGER_API_AUTH_AUDIENCE \
  LEDGER_API_AUTH_SCOPE
```

The final rights response must contain only `can_read_as_any_party`. Do not place the validator administrator client or token in Noves Data App files.

On upgrade, rerun the installer from the chosen release. It updates the three official image pins in the retained `.env` to that release and saves a private `.env.pre-image-upgrade.*` backup. All other configuration and secrets remain intact. A custom image override is refused before any container stops; review it and set the release's digest pin before rerunning.

## 5. Create local secrets

`install-compose.sh` generates the database password when `.env` still contains the example placeholder. It also creates `.state/accounting.env` with a random 32-byte `ACCOUNTING_TOKEN_ENCRYPTION_KEY`. The file is reused on every installer run. Back it up with the database: replacing it makes stored accounting-provider credentials unreadable. Restore the original file from a backup; if none exists, contact Noves support to reset the affected integrations so that they can be connected again.

For a manual installation that does not use the installer, generate it once:

```bash
umask 077
printf 'ACCOUNTING_TOKEN_ENCRYPTION_KEY=%s\n' \
  "$(openssl rand -base64 32 | tr -d '\n')" \
  > "$APP_INSTALL_DIR/docker-compose/.state/accounting.env"
```

### Installation credential secrets

The installer also creates the two files behind the installation credential (see [Security model](security.md#installation-credential-secrets)):

| File | Mounted into | Owner and mode | Installer behaviour |
|---|---|---|---|
| `.state/installation-kek` | backend only, at `/installation-secrets/kek` | `1654:1654`, `0600` | Generated on the first run, never regenerated |
| `.state/installation-canary-backend` | backend only, at `/installation-secrets/canary-capability` | `1654:1654`, `0600` | Replaced on every run |
| `.state/installation-canary-frontend` | frontend only, at `/installation-secrets/canary-capability` | `1000:1000`, `0600` | Replaced on every run with the same value as the backend copy |

If an interrupted installer leaves `.state/.install.lock`, remove that directory only after confirming no installer is running. After a failure, fix the reported error and rerun the same installer command; the backend and frontend may be stopped or partly recreated, so do not restart either separately while their canary files may differ.

Keep `.state/installation-kek` with your database backup; see the [KEK backup and restore rule](security.md#installation-credential-secrets). If the installer reports a missing KEK, restore that file before rerunning. Delete `.state/installation-kek.created` only when you have discarded the database and are starting a new installation. If the whole `.state` directory was lost but the database remains, restore the original KEK before running the installer. Only when no copy of the original KEK exists, follow [Recover when the original KEK is lost](#recover-when-the-original-kek-is-lost).

For a manual installation that does not use the installer, create the files as root before starting the app. Create the KEK only if it does not exist yet:

```bash
(
cd "$APP_INSTALL_DIR/docker-compose"
set -e
docker compose --env-file .env -f compose.yaml stop backend frontend
umask 077
[ -e .state/installation-kek ] ||
  openssl rand -base64 32 | tr -d '\n' > .state/installation-kek
canary="$(openssl rand -base64 32 | tr -d '\n')"
printf '%s' "$canary" > .state/installation-canary-backend
printf '%s' "$canary" > .state/installation-canary-frontend
unset canary
chown 1654:1654 .state/installation-kek .state/installation-canary-backend
chown 1000:1000 .state/installation-canary-frontend
chmod 600 .state/installation-kek .state/installation-canary-backend .state/installation-canary-frontend
for file in .state/installation-kek .state/installation-canary-backend .state/installation-canary-frontend; do
  test "$(wc -c < "$file" | tr -d ' ')" = 44
  grep -Eqx '[A-Za-z0-9+/]{43}=' "$file"
done
cmp -s .state/installation-canary-backend .state/installation-canary-frontend
docker compose --env-file .env -f compose.yaml run --rm --no-deps --entrypoint /bin/sh backend -ec \
  'test -r "$INSTALLATION_KEK_FILE" && test -r "$INSTALLATION_CANARY_CAPABILITY_FILE" && test "$(stat -c "%u %a" "$INSTALLATION_KEK_FILE")" = "$(id -u) 600" && test "$(stat -c "%u %a" "$INSTALLATION_CANARY_CAPABILITY_FILE")" = "$(id -u) 600"'
docker compose --env-file .env -f compose.yaml run --rm --no-deps --entrypoint /bin/sh frontend -ec \
  'test -r "$INSTALLATION_CANARY_CAPABILITY_FILE" && test "$(stat -c "%u %a" "$INSTALLATION_CANARY_CAPABILITY_FILE")" = "$(id -u) 600" && test ! -e /installation-secrets/kek'
)
```

Then recreate both containers so they read the same canary value: `docker compose --env-file .env -f compose.yaml up -d --force-recreate backend frontend`.

If a step fails after stopping the readers, the backend and frontend remain stopped. Fix the reported error, rerun the complete block, then recreate both containers together with the command above. Do not restart either reader separately while their canary files may differ.

Protect all local configuration:

```bash
chmod 600 \
  "$APP_INSTALL_DIR/docker-compose/.env"
if [ -f "$APP_INSTALL_DIR/docker-compose/.state/m2m-indexing.env" ]; then
  chmod 600 "$APP_INSTALL_DIR/docker-compose/.state/m2m-indexing.env"
fi
chmod 644 "$APP_INSTALL_DIR/docker-compose/.state/nodes-config.json"
```

The installer applies mode `0600` to the generated accounting file. The node configuration contains certificate paths but no credential contents; mode `0644` lets the non-root backend read its bind mount. Keep the private key in `.state/certificates` group-readable only as needed by the container user.

#### Recover when the original KEK is lost

Use this only when the original `.state/installation-kek` cannot be recovered at all: no backup and no other copy. If any copy exists, restore that file instead. This procedure gives up the installation's current identity.

The symptom is a backend that exits at startup after logging:

```text
Installation key store failed closed: the configured key-encryption key does not decrypt the installation key stored for node <node id>.
```

The database keeps one installation credential per node in the `installation_credentials` table. Removing a node's row makes the backend treat that node as never enrolled: at the next start it creates a new signing key, encrypts it with the KEK file it is given, and starts a new enrollment. A validator operator may need to approve it. Nothing else in the database changes. Ledger history, indexes, reports, exports and settings stay as they are. The node receives a new installation identity, and its account features stay unavailable until the new enrollment is active.

Do not remove the database volume or run `down --volumes` to recover from a lost KEK.

1. Stop the backend:

   ```bash
   cd "${APP_INSTALL_DIR:?set the installation directory}/docker-compose"
   docker compose --env-file .env -f compose.yaml stop backend
   ```

2. List the stored credentials and save the output for comparison after recovery. The query returns only node IDs, statuses and installation IDs:

   ```bash
   cd "${APP_INSTALL_DIR:?set the installation directory}/docker-compose"
   docker compose --env-file .env -f compose.yaml exec -T database \
     sh -ec 'export PGPASSWORD="$POSTGRES_PASSWORD"; exec psql -X -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT validator_node_id, status, installation_id FROM installation_credentials ORDER BY validator_node_id"'
   ```

   One KEK protects the credential of every node, and the log names only the first node it could not decrypt. The affected nodes are the ids from `.state/nodes-config.json` whose status is not `none`. A single-node installation has one, `main-node` unless you changed it.
3. Remove the row of one affected node. Set `NODE_ID` to its exact id; the value is passed to `psql` as a quoted literal and never becomes part of the SQL text:

   ```bash
   export NODE_ID=main-node

   cd "${APP_INSTALL_DIR:?set the installation directory}/docker-compose"
   docker compose --env-file .env -f compose.yaml exec -T database \
     sh -ec 'export PGPASSWORD="$POSTGRES_PASSWORD"; exec psql -X -v ON_ERROR_STOP=1 -v node="$1" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f -' \
     sh "${NODE_ID:?set NODE_ID to the affected node id}" <<'SQL'
   \set ON_ERROR_STOP on
   BEGIN;
   DELETE FROM installation_credentials WHERE validator_node_id = :'node';
   SELECT :ROW_COUNT = 1 AS removed \gset
   \if :removed
   COMMIT;
   \echo Removed the installation credential of node :node
   \else
   ROLLBACK;
   DO $$ BEGIN RAISE EXCEPTION 'No installation credential is stored for that node id. Nothing was changed.'; END $$;
   \endif
   SQL
   ```

   The command prints `Removed the installation credential of node <node id>` when it removed exactly that row. For any other node id it changes nothing and fails. With several nodes, run it once for each affected node id from step 2.

   The statement runs as the database role in `POSTGRES_USER` (`appuser`), which owns the application tables in a Compose installation. A restricted runtime login that you configured separately has no `DELETE` on this table and fails with `permission denied for table installation_credentials`.
4. Start the backend with the KEK the installation uses from now on, then back that file up with the database:

   - If `.state/installation-kek` exists, it becomes the installation's KEK. Start the backend:

     ```bash
     cd "${APP_INSTALL_DIR:?set the installation directory}/docker-compose"
     docker compose --env-file .env -f compose.yaml up -d backend
     ```

   - If the file is gone, the installer refuses to create a key while `.state/installation-kek.created` exists. The credential rows are removed now, so delete that record and rerun the installer, which creates a new KEK and starts both containers. The command removes only that one file and succeeds if it is already missing, as it is when the whole `.state` directory was lost:

     ```bash
     rm -f "${APP_INSTALL_DIR:?set the installation directory}/docker-compose/.state/installation-kek.created"
     ./scripts/install-compose.sh --directory "$APP_INSTALL_DIR"
     ```

5. Verify that the backend is ready and no longer logs `failed closed`:

   ```bash
   curl -fsS http://127.0.0.1:8090/ready
   ```

   Then open **Backend Status → Installation Identity**. Select each recovered node and [approve enrollment](account-setup.md#approve-installation-enrollment) if prompted. Use **Check status** to confirm that each node becomes **Active**. Account features return when the node is active.

   Run the read-only query from step 2 again. For each recovered node that had an installation ID before recovery, confirm that the new ID differs from the one you saved.

### Optional S3 storage

The default deployment writes exports to the named `noves-canton-data-app-v4-exports` volume. Set `EXPORTS_VOLUME` in `.env` to use another volume name. No S3 settings are required. The installer prepares this volume for the non-root backend user (`1654`) before starting the app; it is safe to rerun and repairs ownership left by an older deployment. The backend owns the named export volume, while the frontend downloads artifacts through the backend API rather than mounting it.

To use S3 export or backup storage, copy the separate example and fill only the block you need:

```bash
cp docker-compose/config/storage.env.example \
  "$APP_INSTALL_DIR/docker-compose/.state/storage.env"
chmod 600 "$APP_INSTALL_DIR/docker-compose/.state/storage.env"
```

The supported settings are `EXPORTS_S3_*` and `BACKUP_S3_*`. The local export volume remains mounted even when the optional file is present.

## 6. Install and wait for readiness

Run:

```bash
./scripts/install-compose.sh --directory "$APP_INSTALL_DIR"
```

The installer validates required files and placeholders, confirms the external network, pulls the three images, prepares the installation secrets, starts the project, and waits for `http://127.0.0.1:8090/ready`. Each run recreates the backend and frontend containers.

Useful local endpoints:

```text
Frontend/BFF:  http://127.0.0.1:8091
Backend API:   http://127.0.0.1:8090
Startup:       http://127.0.0.1:8090/startupStatus
Backend docs:  http://127.0.0.1:8090/docs
OpenAPI JSON:  http://127.0.0.1:8090/docs/v1/openapi.json
```

`FRONTEND_BIND_ADDRESS`, `FRONTEND_PORT`, `BACKEND_BIND_ADDRESS`, and `BACKEND_PORT` control the published host bindings. Keep both addresses on `127.0.0.1` when a reverse proxy runs directly on the host.

## 7. Add DNS, TLS, and NGINX

Use two public names:

```text
data.example.com      -> frontend/BFF
api.data.example.com  -> backend API and /docs
```

Both A records can point to the validator host.

For NGINX running as a container on the validator network, start with [`docker-compose/nginx/noves-canton-data-app.conf.example`](../docker-compose/nginx/noves-canton-data-app.conf.example). Replace its hostnames and certificate paths and mount the include into the existing NGINX configuration.

If you added a mount or changed the bind-mounted `nginx.conf`, recreate only the validator's NGINX service with the same Compose files used for the validator deployment:

```bash
cd "$VALIDATOR_DIR"
docker compose -f compose.yaml -f compose-traffic-topups.yaml \
  up -d --no-deps --force-recreate nginx
docker exec <nginx-container> nginx -t
```

Use the same `-f` arguments as your validator deployment if it uses different override files.

A reload is enough after editing an include that was already mounted:

```bash
docker exec <nginx-container> nginx -t
docker exec <nginx-container> nginx -s reload
```

Some editors, including `sed -i`, replace a file instead of updating its existing inode. A running container keeps the old bind-mounted inode until the service is recreated.

The example resolves the app container names at request time, so NGINX can reload while the app is stopped. It also forwards the HTTP/1.1 upgrade headers required by frontend WebSockets.

If NGINX runs directly on the host instead of in Docker, use loopback upstreams:

```text
http://127.0.0.1:8091
http://127.0.0.1:8090
```

Do not set either bind address to `0.0.0.0` unless a firewall or trusted private network controls direct access.

## 8. Verify

Check local readiness before diagnosing DNS or TLS:

```bash
curl -fsS http://127.0.0.1:8090/health
curl -fsS http://127.0.0.1:8090/ready
curl -fsS http://127.0.0.1:8090/startupStatus | jq
curl -fsS http://127.0.0.1:8090/docs/v1/openapi.json | jq '.info'
```

Then check both public hosts:

```bash
curl -fsS https://data.example.com >/dev/null
curl -fsS https://api.data.example.com/ready
curl -fsS https://api.data.example.com/docs/v1/openapi.json | jq '.info'
```

Open `https://data.example.com`, sign in, and confirm the browser returns to `https://data.example.com/callback`. Check M2M indexing separately:

```bash
curl -fsS http://127.0.0.1:8090/api/v2/capture/status | jq
```

The M2M indexing status must show the indexer running across every configured participant without a network or token error. Complete the browser and M2M checks in [Verify authentication](authentication/verify.md).

Backend readiness does not guarantee account access. After signing in, check **Backend Status → Installation Identity** for each node. If prompted, a validator operator with `CanActAs` rights for the validator party must [approve enrollment](account-setup.md#approve-installation-enrollment). Confirm that the node becomes **Active**.

## Operations and upgrades

```bash
cd "$APP_INSTALL_DIR/docker-compose"
docker compose --env-file .env -f compose.yaml ps
docker compose --env-file .env -f compose.yaml logs -f backend
docker compose --env-file .env -f compose.yaml down
```

`down` preserves the named database and export volumes. Never use `down --volumes` during an upgrade. Preserve `.state/accounting.env` and the installation KEK files; follow the [backup and restore rule](security.md#installation-credential-secrets).

For encrypted local storage, set `DATABASE_DATA_PATH` to an absolute path on an encrypted filesystem. See [Encryption at rest](../encryption_at_rest.md).

The shipped `.env.example` contains only the normal installation choices. The optional overrides below remain supported by `compose.yaml`; add a setting to `.env` only when you need to change its default.

Set `ALLOW_PRIVATE_WEBHOOK_TARGETS=true` only when an alert or connector must deliver to a receiver on a private network. The default blocks those targets. Traffic cost analysis and stream processing run in the backend without extra services. Keep the database, read-model, and stream-delivery defaults until measurements justify a change.
