# Helm installation

Use this guide to install the Noves Data App on Kubernetes. The examples place the app in the validator namespace and use Auth0, NGINX Ingress, and Canton's default Service names. You can change the namespace, participant address, scan API URL, identity provider, and routing settings to match your cluster.

## 1. Check the cluster

Set the context and namespace where you want to run the app:

```bash
export KUBE_CONTEXT=
export NAMESPACE=validator

kubectl --context "$KUBE_CONTEXT" config current-context
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" get pods
```

The chart defaults to the first `canton.nodes` entry at `participant:5001` and to `http://validator-app:5003/api/validator` for the scan API. `canton.scanApiUrl` must be the validator application's scan-proxy base path (including `/api/validator`), not the bare service origin. Set each node's `addr` and `canton.scanApiUrl` to addresses that the app pods can reach. The services may run in another namespace or outside the cluster. Array order matters: the first node is the backend's default node.

Check storage and routing:

```bash
kubectl --context "$KUBE_CONTEXT" get storageclass
kubectl --context "$KUBE_CONTEXT" get ingressclass
kubectl --context "$KUBE_CONTEXT" api-resources \
  --api-group=networking.istio.io | grep -i virtualservice || true
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" get pvc
```

Use `routing.provider: ingress` for NGINX or another Kubernetes Ingress controller. Set `routing.ingress.className` to the exact IngressClass name. Use `routing.provider: istio` only when the cluster has the Istio VirtualService CRD and you know the gateway name. `routing.provider: none` creates no public route.

Public routing creates two hostnames by default:

```text
data.example.com      -> frontend/BFF
api.data.example.com  -> backend API and /docs
```

Create DNS records for both names and point them to the same Ingress or Istio gateway address. The chart derives the backend name by adding `api.` to `routing.host`. Set `routing.backend.host` when you need another name, or set `routing.backend.enabled: false` for a frontend-only route.

Production database storage needs encrypted SSD-backed `ReadWriteOnce` block storage. Typical classes are AKS `managed-csi-premium`, encrypted EKS `gp3`, and GKE `premium-rwo`. Set `database.persistence.storageClass` for a new database. The empty default suits local clusters where the default StorageClass is known.

## 2. Arrange registry access

The chart pins the frontend, backend, and database images by tag and digest. Use the chart from the release you are installing. If Noves supplied registry credentials for your release, create one or more `kubernetes.io/dockerconfigjson` Secrets through your secret manager and list them in the values file:

```yaml
imagePullSecrets:
  - name: noves-acr-pull
  - name: noves-ghcr-pull
```

Confirm the Secrets exist before debugging an image-pull failure:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  get secret noves-acr-pull noves-ghcr-pull
```

## 3. Configure browser authentication and the M2M indexing user

Create separate browser and M2M indexing applications using the guide for your provider:

- [Auth0 configuration](authentication/auth0.md)
- [Keycloak configuration](authentication/keycloak.md)

Request a token for the M2M indexing application and copy its exact `sub` claim. That subject becomes the Canton M2M indexing user ID and the `ledger-api-user` Secret value. Human users continue to sign in through the public browser client; their own token subjects and Canton rights remain independent from the M2M user.

The standard validator stores an administrator client in `splice-app-validator-ledger-api-auth`. Use it only to create and inspect the dedicated M2M indexing user. The following commands keep the administrator access token in shell memory.

```bash
ADMIN_SECRET=splice-app-validator-ledger-api-auth

ADMIN_DISCOVERY_URL="$(
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    get secret "$ADMIN_SECRET" -o jsonpath='{.data.url}' | base64 -d
)"
ADMIN_TOKEN_URL="$(
  curl -fsS "$ADMIN_DISCOVERY_URL" | jq -er '.token_endpoint'
)"
ADMIN_CLIENT_ID="$(
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    get secret "$ADMIN_SECRET" -o jsonpath='{.data.client-id}' | base64 -d
)"
ADMIN_CLIENT_SECRET="$(
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    get secret "$ADMIN_SECRET" -o jsonpath='{.data.client-secret}' | base64 -d
)"
ADMIN_AUDIENCE="$(
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    get secret "$ADMIN_SECRET" -o jsonpath='{.data.audience}' | base64 -d
)"
ADMIN_SCOPE="$(
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    get secret "$ADMIN_SECRET" -o jsonpath='{.data.scope}' | base64 -d
)"

export PARTICIPANT_ADMIN_TOKEN="$(
  curl -fsS --request POST "$ADMIN_TOKEN_URL" \
    --header 'content-type: application/x-www-form-urlencoded' \
    --data-urlencode grant_type=client_credentials \
    --data-urlencode client_id="$ADMIN_CLIENT_ID" \
    --data-urlencode client_secret="$ADMIN_CLIENT_SECRET" \
    --data-urlencode audience="$ADMIN_AUDIENCE" \
    --data-urlencode scope="$ADMIN_SCOPE" |
    jq -er '.access_token'
)"
unset ADMIN_CLIENT_SECRET
```

Forward the Ledger API in a second terminal:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  port-forward service/participant 5001:5001
```

If the Ledger API requires TLS or mTLS, replace `-plaintext` in each `grpcurl` command below with `-cacert /secure/path/ca.crt -cert /secure/path/client.crt -key /secure/path/client.key -authority ledger.example.com`. Omit `-cert` and `-key` for server-only TLS, and omit `-cacert` when the server certificate uses normal system trust. Set `-authority` to a DNS name in the participant certificate SAN.

Set the M2M indexing subject, then create the user:

```bash
export M2M_INDEXING_USER_ID='replace-with-the-exact-m2m-indexing-token-subject'

grpcurl -plaintext -expand-headers \
  -H 'authorization: Bearer ${PARTICIPANT_ADMIN_TOKEN}' \
  -d "{\"user\":{\"id\":\"${M2M_INDEXING_USER_ID}\"},\"rights\":[{\"canReadAsAnyParty\":{}}]}" \
  localhost:5001 \
  com.daml.ledger.api.v2.admin.UserManagementService/CreateUser
```

If the user exists without the required right, grant it:

```bash
grpcurl -plaintext -expand-headers \
  -H 'authorization: Bearer ${PARTICIPANT_ADMIN_TOKEN}' \
  -d "{\"userId\":\"${M2M_INDEXING_USER_ID}\",\"rights\":[{\"canReadAsAnyParty\":{}}]}" \
  localhost:5001 \
  com.daml.ledger.api.v2.admin.UserManagementService/GrantUserRights
```

Confirm that `CanReadAsAnyParty` is the only right:

```bash
grpcurl -plaintext -expand-headers \
  -H 'authorization: Bearer ${PARTICIPANT_ADMIN_TOKEN}' \
  -d "{\"userId\":\"${M2M_INDEXING_USER_ID}\"}" \
  localhost:5001 \
  com.daml.ledger.api.v2.admin.UserManagementService/ListUserRights

unset PARTICIPANT_ADMIN_TOKEN ADMIN_CLIENT_ID ADMIN_DISCOVERY_URL ADMIN_TOKEN_URL \
  ADMIN_AUDIENCE ADMIN_SCOPE
```

The Secret's `url` field points to the OpenID Connect discovery document, not the token endpoint. Resolve `token_endpoint` from that document as shown above. Do not place the administrator client or token in a Noves Data App Secret.

## 4. Create application Secrets

Create the database password:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic noves-canton-data-app-database \
  --from-literal=postgres-password='replace-with-a-long-random-value'
```

Create the M2M indexing Secret with the dedicated machine application. This example uses Auth0, where `scope` is normally empty:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic noves-canton-data-app-m2m-indexing-auth \
  --from-literal=ledger-api-user="$M2M_INDEXING_USER_ID" \
  --from-literal=token-endpoint='https://TENANT.auth0.com/oauth/token' \
  --from-literal=client-id='replace-with-m2m-indexing-client-id' \
  --from-literal=client-secret='replace-with-m2m-indexing-client-secret' \
  --from-literal=audience='https://canton.network.global' \
  --from-literal=scope=''
```

For Keycloak, use its realm token endpoint and normally set `scope` to `daml_ledger_api`. The `audience` value is still the participant Ledger API audience; Keycloak emits it through the client scope or audience mapper configured in the [Keycloak guide](authentication/keycloak.md#add-the-ledger-api-audience).

The Helm values under `m2mIndexing` identify the Secret and its data keys:

| Helm value | Default | Meaning |
|---|---|---|
| `existingSecret` | `noves-canton-data-app-m2m-indexing-auth` | Name of the Kubernetes Secret. |
| `ledgerApiUserKey` | `ledger-api-user` | Key that records the exact M2M token `sub` used to provision the matching Canton user. Canton authorizes the subject in the JWT; this entry is not a second credential. |
| `tokenEndpointKey` | `token-endpoint` | Key containing the OAuth token endpoint. |
| `clientIdKey` | `client-id` | Key containing the confidential M2M Client ID. |
| `clientSecretKey` | `client-secret` | Key containing the M2M Client Secret. |
| `audienceKey` | `audience` | Key containing the participant Ledger API audience. |
| `scopeKey` | `scope` | Key containing the optional OAuth scope. Keycloak commonly uses `daml_ledger_api`; Auth0 commonly leaves it empty. |

The `*Key` values are key names, not credential values. Keep their defaults when creating the Secret exactly as shown above. The browser client ID and M2M client ID are different values and must not be interchanged.

If the participant Ledger API requires mTLS, create a separate Secret from the unencrypted PEM files. `ca.crt` verifies the participant server; `client.crt` and `client.key` are the Data App's client identity:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic noves-canton-ledger-mtls \
  --from-file=ca.crt=/secure/path/ca.crt \
  --from-file=client.crt=/secure/path/client.crt \
  --from-file=client.key=/secure/path/client.key
```

The CA Secret key may contain either one DER certificate or a PEM bundle with multiple trust anchors. The chart projects configured certificate keys with mode `0440`; the backend pod's `fsGroup` supplies read access. Do not put the private key in a ConfigMap or values file.

Certificates are loaded into long-lived channels when a backend pod starts. Updating an existing Secret does not reload those channels. For rotation, first make the participant trust both old and new client issuers or identities, then atomically apply all replacement Secret keys and restart the backend deployment:

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic noves-canton-ledger-mtls \
  --from-file=ca.crt=/secure/path/ca.crt \
  --from-file=client.crt=/secure/path/client.crt \
  --from-file=client.key=/secure/path/client.key \
  --dry-run=client -o yaml | \
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" apply -f -

kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  rollout restart deployment/<release-name>-noves-canton-data-app-backend
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  rollout status deployment/<release-name>-noves-canton-data-app-backend
```

For an unrelated server-CA rollover, first update `ca.crt` to a PEM bundle containing the old and new roots and restart the deployment. Verify connectivity to the participant's old certificate, switch the participant to its new certificate, and verify again. Then replace `ca.crt` with the new root only and restart once more. If a trust-overlap bundle or cross-signed participant certificate is not available, schedule a maintenance window instead. Remove old client trust only after every backend pod is healthy with the new identity.

The chart needs three more secrets that belong to this installation alone. When Helm installs or upgrades against the cluster, the chart generates them; no values are required:

| Secret | Used by | Lifecycle |
|---|---|---|
| `<fullname>-accounting-token-encryption` | backend, as `ACCOUNTING_TOKEN_ENCRYPTION_KEY`; encrypts the accounting provider credentials stored in the database | Immutable when newly generated; an existing Secret is left as it is. Retained during uninstall, reused on every upgrade and reinstall |
| `<fullname>-installation-kek` | backend only; encrypts the installation credential stored in the database | Immutable, retained during uninstall, reused on every upgrade and reinstall, never regenerated |
| `<fullname>-installation-canary` | backend and frontend | Reused on upgrade, deleted on uninstall, new on every reinstall |

`<fullname>` is the release name, or `fullnameOverride` when you set it. The last two are the secrets behind the installation credential (see [Security model](security.md#installation-credential-secrets)). Back up the accounting key and the KEK with the database: each one decrypts data stored there, and a new key cannot replace a lost one.

The chart generates a value only when Helm reads the cluster and finds no Secret for it. `helm install` and `helm upgrade` read the cluster, so they generate the three Secrets on a new installation and reuse them afterwards. This includes `helm install --create-namespace` into a namespace that does not exist yet. Helm needs permission to list and read Secrets in the release namespace; without it the command stops with Helm's own lookup error.

A renderer without cluster access cannot generate and stops with `Refusing to generate secrets`: `helm template`, `--dry-run=client` and Argo CD render offline. Follow [Argo CD and helm template](#argo-cd-and-helm-template).

An accounting Secret that already exists keeps the mutability it has. An upgrade from a chart that generated it without the immutable flag reuses the key byte for byte and does not add the flag; only a newly generated accounting Secret is immutable. Because the Secret stays mutable, a `helm rollback` to the revision before that upgrade does not fail on the immutable-field error. That holds only while the accounting key is the same in both revisions.

**Rollback across an accounting key change is not safe.** Every Helm revision that rendered the generated Secret stores the key bytes of that time, and a rollback applies them again. Against a mutable Secret the rollback can succeed and still overwrite a key you restored or replaced by hand with the earlier one; against an immutable Secret it fails. After restoring or replacing the key, run the installation's normal `helm upgrade` so that the newest revision records the current key. Revisions older than that still hold another key: do not roll back to them. See [Restore or rotate the accounting key](#restore-or-rotate-the-accounting-key).

Any newly generated accounting Secret is immutable: the one a new installation creates, and one the chart generates during an upgrade because the earlier Secret was lost. A rollback or deliberate downgrade to a chart version whose manifest for this Secret omits the immutable flag can then fail, because Kubernetes rejects an update that removes the flag from an immutable Secret. A new installation has no earlier revision, so there the caveat concerns only a deliberate downgrade. An upgrade that regenerates the Secret does have earlier revisions, and regenerating a Secret also changes the key: those revisions can contain a different key, and removing the immutable flag does not make a rollback to them safe. This compatibility note concerns only a chart downgrade that keeps the current key. That downgrade can proceed only after you explicitly recreate the Secret without the flag and with the same key. Changing the key does not help: the rejected change is the flag, not the value, and a different key cannot decrypt the stored accounting provider credentials.

Upgrade from 4.1.3 using the new chart defaults plus a values file containing only your deployment overrides:

```bash
helm upgrade <release> ./noves-canton-data-app-<version>.tgz \
  --namespace <namespace> --values deployment-values.yaml
```

Keep node access, storage, ingress and operator-managed Secret settings in that file. Remove old
`backend.image`, `frontend.image` and `database.image` blocks unless you deliberately supply the new
release's matching digest pins. Do not use `--reuse-values`: it retains the old image digests even
when the new chart is installed. `helm get values --all` also includes the old image pins and must not
be reused without removing them. A missing or partial `installation` block uses the new defaults.
After upgrading, verify all three Deployment/StatefulSet images match the new release manifest.

The generated Secret names use the release's full name. When a new KEK is generated, the install and upgrade notes print its Secret name; `kubectl get secret -l app.kubernetes.io/instance=<release>` lists the generated Secrets.

Each pod receives its installation secrets as read-only files at startup; a `helm upgrade` that changes a secret value rolls the pods holding the old one. Values must be the base64 encoding of 32 bytes (44 characters, no newline), or the pod cannot start.

Keep the KEK with your database backup; see the [KEK backup and restore rule](security.md#installation-credential-secrets). Helm refuses to replace a KEK that the live backend depends on. If the release name or `fullnameOverride` changes, set `installation.kek.existingSecret` to the retained KEK Secret, for example `<old-fullname>-installation-kek`. If the notes warn that a new KEK was generated for a database you reused, follow [Recover from a KEK generated by mistake](#recover-from-a-kek-generated-by-mistake).

If the immutable generated KEK Secret contains the wrong value, delete and recreate that Secret from the original backup; never generate a new key for a database you keep. Only when no copy of the original KEK exists anywhere, follow [Recover when the original KEK is lost](#recover-when-the-original-kek-is-lost).

### Recover from a KEK generated by mistake

Use this when the notes warned about a new KEK on a release whose database was reused, and the backend does not start. Delete only the failed backend Deployment as shown below so Helm can restart it with the original KEK.

1. Identify the retained Secret that holds the original KEK, for example `<old-fullname>-installation-kek`, or recreate it from the backup taken with the database.
2. Set `installation.kek.existingSecret` to that Secret name (and `installation.kek.key` if its key is not `installation-kek`) in the values file.
3. Delete the failed backend Deployment. Use the same kubectl context and namespace as the `helm` command; the command stops unless `KUBE_CONTEXT` and `NAMESPACE` are set, because an empty context would make kubectl use its current one, possibly another cluster. The release namespace is also printed in the warning. The backend is not serving while it refuses to start, so this adds no downtime:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set KUBE_CONTEXT to the exact context the helm command used}" \
     --namespace "${NAMESPACE:?set NAMESPACE to the exact namespace the helm command used}" \
     delete deployment <fullname>-backend
   ```

4. Run the same `helm upgrade` as before. The chart recreates the backend with the original KEK.
5. Verify that the backend starts and decrypts its credential:

   ```bash
   kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
     rollout status deployment/<fullname>-backend --timeout=20m
   kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
     port-forward service/<fullname>-backend 8090:8090
   curl -fsS http://127.0.0.1:8090/ready
   curl -fsS http://127.0.0.1:8090/startupStatus | jq
   ```

   The backend refuses to start when it cannot decrypt its stored installation credential, so a ready backend has opened it with the original KEK. The **Installation Identity** section of the Backend Status page shows the installation status it had before.
6. The mistakenly generated `<fullname>-installation-kek` Secret is kept by its retention policy but no longer used. Delete it once the backend is healthy, so that it is never mistaken for the original.

### Recover when the original KEK is lost

Use this only when the original KEK cannot be recovered at all: no backup, no retained Secret, no copy in a secret manager. If any copy exists, restore it as described above instead. This procedure gives up the installation's current identity. Docker Compose installations follow the [same procedure for Compose](docker-compose.md#recover-when-the-original-kek-is-lost).

The symptom is a backend that exits at startup after logging:

```text
Installation key store failed closed: the configured key-encryption key does not decrypt the installation key stored for node <node id>.
```

The database keeps one installation credential per node in the `installation_credentials` table. Removing a node's row makes the backend treat that node as never enrolled: at the next start it creates a new signing key, encrypts it with the KEK it is given, and starts a new enrollment. A validator operator may need to approve it. Nothing else in the database changes. Ledger history, indexes, reports, exports and settings stay as they are. The node receives a new installation identity, and its account features (the Platform API key, the Account page, purchases, add-ons, subscription linking and earnings withdrawal) stay unavailable until the new enrollment is active.

The procedure also deletes the failed backend Deployment, and that step is required. The Deployment records the checksum of the KEK it was created with, and the chart refuses every later `helm upgrade` or sync whose KEK differs from that record. Scaling the Deployment to zero and back keeps the record of the lost KEK: the backend would start, and the next upgrade would then reject the KEK the installation now depends on. Deleting the Deployment and letting Helm or Argo CD create it again records the replacement KEK instead. This is not a way around the check for any other case: when the original KEK exists, restore it.

Do not delete the database, its volume or any other table to recover from a lost KEK.

Set the variables every command below uses. An empty context would make kubectl use its current one, possibly another cluster, so each command stops unless they are set:

```bash
export KUBE_CONTEXT=
export NAMESPACE=
export FULLNAME=noves-canton-data-app   # the release name, or fullnameOverride when set
export RELEASE=noves-canton-data-app    # the Helm release name
```

1. Decide which KEK the installation uses from now on, and keep that choice until the end of this procedure. Normally it is the value in the Secret your values already select (`installation.kek.existingSecret`, or the generated `<fullname>-installation-kek`): keep that Secret and store its value with the database backup now. If no KEK Secret exists, create one as shown in [Argo CD and helm template](#argo-cd-and-helm-template) and set `installation.kek.existingSecret`; with `helm upgrade` you may instead leave it empty, and step 6 generates one.
2. Pause everything that reconciles this release automatically, before you delete anything. With Argo CD, run `argocd app set <application> --sync-policy none`, or remove `spec.syncPolicy.automated` where the Application is defined. With Flux, suspend the HelmRelease or Kustomization. Otherwise the controller creates the backend again while its credential row is being removed. Helm alone does not.
3. Delete the failed backend Deployment. Do not scale it instead. The block refuses to delete a Deployment that has a ready pod, because a ready backend has decrypted its credential and its KEK is not lost:

   ```bash
   (
   set -eu
   : "${KUBE_CONTEXT:?set the exact context}" "${NAMESPACE:?set the exact namespace}"
   : "${FULLNAME:?set the release full name}"
   ready="$(kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
     get deployment "$FULLNAME-backend" -o 'jsonpath={.status.readyReplicas}')"
   if [ "${ready:-0}" != 0 ]; then
     echo "The backend has a ready pod, so its KEK works. Nothing was deleted." >&2
     exit 1
   fi
   kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
     delete deployment "$FULLNAME-backend"
   )
   ```

   Then confirm that no backend pod is left:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     get pods -l "app.kubernetes.io/instance=${RELEASE:?set the release name},app.kubernetes.io/component=backend"
   ```

   If the first block reports that the Deployment was not found, it is already gone; continue. Repeat the second command until it lists no pods. The backend was not serving while it refused to start, so deleting its Deployment adds no downtime.
4. List the stored credentials and save the output for comparison after recovery. The query returns only node IDs, statuses and installation IDs:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     exec "${FULLNAME:?set the release full name}-database-0" -c database -- \
     sh -ec 'export PGPASSWORD="$POSTGRES_PASSWORD"; exec psql -X -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT validator_node_id, status, installation_id FROM installation_credentials ORDER BY validator_node_id"'
   ```

   One KEK protects the credential of every node, and the log names only the first node it could not decrypt. The affected nodes are the ids from your `canton.nodes` list whose status is not `none`. A single-node installation has one, `main-node` unless you changed it.
5. Remove the row of one affected node. Set `NODE_ID` to its exact id; the value is passed to `psql` as a quoted literal and never becomes part of the SQL text:

   ```bash
   export NODE_ID=main-node

   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     exec -i "${FULLNAME:?set the release full name}-database-0" -c database -- \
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

   The command prints `Removed the installation credential of node <node id>` when it removed exactly that row. For any other node id it changes nothing and fails. In a multi-node deployment, run it once for each affected node id from step 4.

   The statement must run as the role that owns the application tables. In the chart's database pod that is the role in `POSTGRES_USER` (`database.user`, `appuser` by default), which the command uses from inside the pod with the password the pod already holds. Do not use a restricted application login instead: an installation that migrates with one database role and runs with another gives the runtime role no `DELETE` on this table, and the statement fails with `permission denied for table installation_credentials`. Use the migration or owner role there.
6. Create the backend again with the KEK chosen in step 1. Run your normal `helm upgrade` with the same values, or sync the Application in Argo CD. Do not create the Deployment by hand. The new Deployment records the checksum of this KEK, and later upgrades accept it. Then wait for the backend and turn automatic reconciliation back on:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     rollout status "deployment/${FULLNAME:?set the release full name}-backend" --timeout=20m
   ```

7. Verify. The backend is ready and no longer logs `failed closed`:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     port-forward "service/${FULLNAME:?set the release full name}-backend" 8090:8090
   curl -fsS http://127.0.0.1:8090/ready
   ```

   Run the `curl` command from another terminal. Then open **Backend Status → Installation Identity**. Select each recovered node and [approve enrollment](account-setup.md#approve-installation-enrollment) if prompted. Use **Check status** to confirm that each node becomes **Active**. Account features return when the node is active.

   Run the read-only query from step 4 again. For each recovered node that had an installation ID before recovery, confirm that the new ID differs from the one you saved.

### Argo CD and helm template

`helm template`, `helm install --dry-run=client` and Argo CD, which renders charts with `helm template`, do not read the cluster. Such a render cannot see the Secrets an earlier install generated. If the chart generated keys there, every render would contain three new random keys: each Argo CD sync would replace the accounting key and the canary, restart both Deployments, and present a different KEK. The chart therefore stops an offline render, before it produces any manifest, unless all three Secrets are ones you manage:

```yaml
accounting:
  tokenEncryption:
    existingSecret: noves-canton-data-app-operator-accounting-key
    key: accounting-token-encryption-key

installation:
  kek:
    existingSecret: noves-canton-data-app-operator-kek
    key: installation-kek
  canary:
    existingSecret: noves-canton-data-app-operator-canary
    key: installation-canary-capability
```

With all three set, the render contains no random data. Repeated renders are identical, and Argo CD sees no difference between one sync and the next.

The chart reserves the names it generates. `installation.kek.existingSecret` and `installation.canary.existingSecret` must not name `<fullname>-installation-kek` or `<fullname>-installation-canary`, and the render fails if they do. `accounting.tokenEncryption.existingSecret` may still name `<fullname>-accounting-token-encryption`, which earlier versions of this guide showed, but a distinct name is safer: once the chart stops rendering a Secret, Argo CD prunes it when pruning is enabled, and Helm's `helm.sh/resource-policy: keep` annotation does not prevent that. The example names above end differently from every generated name, so they cannot collide whatever the release is called.

`helm template --dry-run=server`, `helm install --dry-run=server` and `helm upgrade --dry-run=server` read the cluster and behave like a real install. `helm lint` also renders offline, but it only reports the `Refusing to generate secrets` message and passes, because lint treats template failures as notes; set the three values to lint without the message.

#### New installation

Use this only for a database that holds no data yet. Create the namespace and the three Secrets before the first sync. Each value is the base64 encoding of 32 random bytes (44 characters, no newline). The commands write each value to a private file, so no key appears on a command line or in the terminal:

```bash
(
set -eu
: "${KUBE_CONTEXT:?set the exact context}" "${NAMESPACE:?set the exact namespace}"
umask 077
secret_dir="$(mktemp -d)"
create_secret() {
  openssl rand -base64 32 | tr -d '\n' > "$secret_dir/$2"
  kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
    create secret generic "$1" --from-file="$2=$secret_dir/$2"
}
create_secret noves-canton-data-app-operator-accounting-key accounting-token-encryption-key
create_secret noves-canton-data-app-operator-kek installation-kek
create_secret noves-canton-data-app-operator-canary installation-canary-capability
echo "Back up the accounting key and the KEK from $secret_dir, then delete that directory."
)
```

Store `accounting-token-encryption-key` and `installation-kek` from the printed directory in your secret manager, next to the database backup, then delete the directory. If a secret manager or an operator such as External Secrets delivers Secrets to the cluster, create the three values there instead, under the same key names.

#### Existing installation

An installation that Helm installed, or that Argo CD synced with an earlier chart, already has generated Secrets, and its database depends on two of them. Move to Secrets you manage in exactly this order. Do not change the values first.

Set the variables the commands use. Do not note or copy anything from the running installation yet; step 1 comes first:

```bash
export KUBE_CONTEXT=
export NAMESPACE=
export FULLNAME=noves-canton-data-app   # the release name, or fullnameOverride when set
export ARGOCD_APP=                      # the Argo CD Application that syncs this release
export SOURCE_ACCOUNTING_SECRET="$FULLNAME-accounting-token-encryption"
export SOURCE_KEK_SECRET="$FULLNAME-installation-kek"
export SOURCE_CANARY_SECRET="$FULLNAME-installation-canary"
```

The three `SOURCE_` variables name the Secrets the installation uses now. The chart shortens generated names when the full name is long, so compare them with the output of `kubectl get secret -l app.kubernetes.io/instance=<release>` and set the exact names it lists. `ARGOCD_APP` is used only with Argo CD.

1. With Argo CD, pause automatic sync before you note or copy anything. While the earlier chart is still the sync target, an automatic sync or self-heal can write a new accounting key and a new canary into the generated Secrets and restart the backend. If that happens after you copy the values in step 3 and before the sync in step 6, the copies no longer match what the backend used in between, and accounting provider credentials stored in that time cannot be decrypted with the copied key. First look at the current policy, because step 9 restores exactly that:

   ```bash
   argocd app get "${ARGOCD_APP:?set the Argo CD Application name}" -o yaml
   ```

   Note whether `spec.syncPolicy.automated` is present, and the `prune`, `selfHeal`, `allowEmpty` and `enabled` values it sets. If it is absent, or has `enabled: false`, sync is already manual and there is nothing to pause. Otherwise pause it:

   ```bash
   argocd app set "${ARGOCD_APP:?set the Argo CD Application name}" --sync-policy none
   ```

   If the Application is defined declaratively (in Git, by a parent app-of-apps Application, by an ApplicationSet template or by another tool), pause it there instead, by removing `spec.syncPolicy.automated` from that definition, and wait until the change has reached the Application. A change made only with the CLI is reverted by whatever owns the definition, which turns automatic sync back on in the middle of the migration. Run the `argocd app get` command again and continue only when `spec.syncPolicy` shows no `automated` block, or one with `enabled: false`.

   An automatic sync that was already running when you paused is not stopped by the pause, and a sync that failed (with an earlier chart, often on the immutable-field error listed below) may still be retrying. Before you note the installation identity or copy any live value, let that operation finish or terminate it, and confirm in Argo CD that the Application has no operation still running or retrying. The earlier chart's sync does not have to succeed; it only has to be over.

   Leave automatic sync paused through step 8, and do not start a sync of the earlier chart by hand. If you apply `helm template` output yourself instead, do not apply output of the earlier chart during these steps.
2. Only now open the Backend Status page and note the installation ID and status in the **Installation Identity** section.
3. Copy the live values into new Secrets whose names differ from the generated ones. The copies go through private files that are removed afterwards, and the command confirms each copy without printing a value:

   ```bash
   (
   set -eu
   : "${KUBE_CONTEXT:?set the exact context}" "${NAMESPACE:?set the exact namespace}"
   : "${SOURCE_ACCOUNTING_SECRET:?set the current accounting key Secret name}"
   : "${SOURCE_KEK_SECRET:?set the current KEK Secret name}"
   : "${SOURCE_CANARY_SECRET:?set the current canary Secret name}"
   umask 077
   secret_dir="$(mktemp -d)"
   trap 'rm -rf "$secret_dir"' EXIT
   secret_data() {
     kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
       get secret "$1" -o "jsonpath={.data.$2}"
   }
   copy_secret() {
     secret_data "$1" "$2" | base64 -d > "$secret_dir/$2"
     test "$(wc -c < "$secret_dir/$2" | tr -d ' ')" = 44
     kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
       create secret generic "$3" --from-file="$2=$secret_dir/$2"
     test "$(secret_data "$1" "$2")" = "$(secret_data "$3" "$2")"
   }
   copy_secret "$SOURCE_ACCOUNTING_SECRET" accounting-token-encryption-key \
     noves-canton-data-app-operator-accounting-key
   copy_secret "$SOURCE_KEK_SECRET" installation-kek \
     noves-canton-data-app-operator-kek
   copy_secret "$SOURCE_CANARY_SECRET" installation-canary-capability \
     noves-canton-data-app-operator-canary
   echo "Copied all three values."
   )
   ```

   The block stops at the first failure and prints `Copied all three values.` only when every copy matches its source.
4. With Argo CD, keep it from pruning the old Secrets during the next sync, so that they stay until you have verified the result:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     annotate secret \
     "${SOURCE_ACCOUNTING_SECRET:?set the current accounting key Secret name}" \
     "${SOURCE_KEK_SECRET:?set the current KEK Secret name}" \
     "${SOURCE_CANARY_SECRET:?set the current canary Secret name}" \
     argocd.argoproj.io/sync-options=Prune=false
   ```

   Argo CD reports the Application as out of sync while Secrets it would prune remain. Helm keeps the accounting and KEK Secrets by itself and removes only the old canary.
5. Set all three `existingSecret` values shown above in your values, together with the new chart version.
6. Sync the Application by hand, for example with `argocd app sync "$ARGOCD_APP"`, or run `helm upgrade`. Automatic sync stays paused. The backend and frontend restart once to mount the new Secrets.
7. Verify before removing anything. The backend becomes ready, and the **Installation Identity** section of the Backend Status page shows the same installation ID and status you noted in step 2:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     rollout status "deployment/${FULLNAME:?set the release full name}-backend" --timeout=20m
   ```

   Then check each accounting provider integration as described below.
8. Only then remove the old generated Secrets. Make sure the accounting key and the KEK are in your backup first:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     delete secret \
     "${SOURCE_ACCOUNTING_SECRET:?set the current accounting key Secret name}" \
     "${SOURCE_KEK_SECRET:?set the current KEK Secret name}" \
     "${SOURCE_CANARY_SECRET:?set the current canary Secret name}"
   ```

9. With Argo CD, restore the sync policy you noted in step 1, and only now that step 7 has passed and step 8 is done. If sync was manual before, leave it manual. Otherwise:

   ```bash
   argocd app set "${ARGOCD_APP:?set the Argo CD Application name}" --sync-policy automated
   ```

   Add `--auto-prune`, `--self-heal` and `--allow-empty` to that command only for the options that were on in step 1. Do not enable an option that was off before. For a declaratively defined Application, put the `spec.syncPolicy.automated` block back into its definition exactly as it was.

**The accounting key may already have been replaced.** With earlier chart versions the generated accounting Secret was not immutable, so every Argo CD sync could write a new random key into it while Kubernetes rejected the new KEK in the same sync. The value you copy in step 3 is then the latest key, not the one your stored provider credentials were encrypted with, and the earlier key cannot be read back from the live Secret. If you have a backup of the earlier key, use it as the value of the new accounting Secret; see [Restore or rotate the accounting key](#restore-or-rotate-the-accounting-key). After the migration, open each accounting provider integration (QuickBooks, Xero) and confirm that it still refreshes and exports. If one fails and no backup of its key exists, contact Noves support to reset that integration so that it can be connected again; **Disconnect** may fail as well, because it reads the stored credentials first. From this release on the chart never generates a key in an offline render, so the key no longer changes on its own.

#### Sync errors

| Error | Meaning | Action |
|---|---|---|
| ``Secret "<fullname>-installation-kek" is invalid: data: Forbidden: field is immutable when `immutable` is set``, reported by the Kubernetes API during a sync or apply | An offline render of an earlier chart tried to replace the KEK, and Kubernetes refused. The live KEK is intact and protected. | Do not delete the Secret to make the sync pass: the next sync would install a KEK that cannot decrypt the installation credential. Follow [Existing installation](#existing-installation). |
| `Refusing to generate secrets`, reported while rendering, in Argo CD as a manifest generation error | This chart stopped an offline render that would have generated new keys. It lists the `existingSecret` values that are still empty. The render produced no manifest, so nothing was applied and the running installation is unchanged. | Create the listed Secrets as described in this section and set the values. |

### Manage the installation Secrets yourself

The same three operator-managed Secrets also suit installations that Helm installs directly. Create them as shown in [Argo CD and helm template](#argo-cd-and-helm-template). If the database already uses an installation KEK or an accounting key, reuse the original values instead of generating new ones. The canary has no stored state and may be generated anew.

When restoring an installation into a new namespace, create its KEK Secret from a private file containing the original 44-character KEK value, without a newline. Use the backup value instead of generating a new key:

```bash
kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
  --namespace "${NAMESPACE:?set the exact namespace}" \
  create secret generic noves-canton-data-app-operator-kek \
  --from-file=installation-kek="${KEK_BACKUP_FILE:?set the private original KEK value file}"
```

Restore the accounting key the same way, into `noves-canton-data-app-operator-accounting-key` under the key `accounting-token-encryption-key`.

To rotate an existing canary, delete only its Secret, then create it again from a new private file:

```bash
(
set -eu
: "${KUBE_CONTEXT:?set the exact context}" "${NAMESPACE:?set the exact namespace}"
umask 077
value_file="$(mktemp)"
trap 'rm -f "$value_file"' EXIT
openssl rand -base64 32 | tr -d '\n' > "$value_file"
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  delete secret noves-canton-data-app-operator-canary
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic noves-canton-data-app-operator-canary \
  --from-file=installation-canary-capability="$value_file"
)
```

After changing the canary Secret, run `helm upgrade` to roll both deployments. If you update it without a Helm upgrade, restart both deployments so they read the new value. If the database already uses an installation KEK, keep that original key; see the [Security model](security.md#installation-credential-secrets).

### Restore or rotate the accounting key

The accounting key never changes on its own. A Secret the chart newly generates for it is immutable: Kubernetes rejects any apply that carries a different value. A Secret that an earlier chart generated without the immutable flag stays as it is; the chart reuses its key on every upgrade and does not add the flag. In both cases, restoring the original key from a backup, or deliberately replacing the key, means deleting the Secret and creating it again from a private file, then restarting the backend, which reads the key only at startup.

The block below keeps the mutability the Secret had. It reads the live `immutable` flag before it deletes anything, and the replacement is immutable only if the Secret it replaces was. A Secret that was mutable stays mutable; a Secret that was immutable keeps rejecting any apply that carries a different key. The block never turns a mutable Secret into an immutable one.

Set every variable the block uses; it stops with nothing changed if one is empty:

- `KUBE_CONTEXT`, `NAMESPACE` and `FULLNAME`, as in the procedures above.
- `ACCOUNTING_SECRET`: the Secret that holds the key now. It is `<fullname>-accounting-token-encryption` for the generated Secret, or the name in `accounting.tokenEncryption.existingSecret`.
- `ACCOUNTING_KEY_NAME`: the data key inside that Secret, which is the value of `accounting.tokenEncryption.key` in your values. If your values do not set it, it is the chart default, `accounting-token-encryption-key`. The block has no default of its own: set the variable to the configured name in every case.
- `ACCOUNTING_KEY_FILE`: a private file that holds the key value to install. The block only reads it.

The block replaces the whole Secret, so it accepts only a Secret dedicated to this key. Before it deletes anything it lists the Secret's key names, never their values, and stops with nothing changed unless the Secret holds exactly the key named in `ACCOUNTING_KEY_NAME` and no other. If the accounting key shares a Secret with other data, first move it into a Secret of its own and point `accounting.tokenEncryption.existingSecret` at that one; see [Manage the installation Secrets yourself](#manage-the-installation-secrets-yourself).

```bash
(
set -eu
: "${KUBE_CONTEXT:?set the exact context}" "${NAMESPACE:?set the exact namespace}"
: "${ACCOUNTING_SECRET:?set the accounting key Secret name}"
: "${ACCOUNTING_KEY_NAME:?set the key name configured in accounting.tokenEncryption.key}"
: "${ACCOUNTING_KEY_FILE:?set the private key value file}"
: "${FULLNAME:?set the release full name}"
test -s "$ACCOUNTING_KEY_FILE"
umask 077
work_dir="$(mktemp -d)"
retain_manifest=false
finish() {
  if [ "$retain_manifest" = true ]; then
    echo "Stopped while replacing Secret $ACCOUNTING_SECRET (context $KUBE_CONTEXT, namespace $NAMESPACE); it may be missing. The replacement manifest is kept in $work_dir/secret.yaml. Follow the recovery steps in the guide, then delete $work_dir." >&2
  else
    rm -rf "$work_dir"
  fi
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  get deployment "$FULLNAME-backend" -o name > /dev/null
was_immutable="$(kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  get secret "$ACCOUNTING_SECRET" -o 'jsonpath={.immutable}')"
key_names="$(kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  get secret "$ACCOUNTING_SECRET" \
  -o 'go-template={{range $name, $value := .data}}{{println $name}}{{end}}')"
if [ "$key_names" != "$ACCOUNTING_KEY_NAME" ]; then
  echo "Nothing was changed. Secret $ACCOUNTING_SECRET must hold the key $ACCOUNTING_KEY_NAME and no other key. Its key names are:" >&2
  printf '%s\n' "$key_names" >&2
  exit 1
fi
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create secret generic "$ACCOUNTING_SECRET" \
  --from-file="$ACCOUNTING_KEY_NAME=$ACCOUNTING_KEY_FILE" \
  --dry-run=client -o yaml > "$work_dir/mutable.yaml"
if [ "$was_immutable" = true ]; then
  kubectl patch --local -f "$work_dir/mutable.yaml" --type merge \
    -p '{"immutable":true}' -o yaml > "$work_dir/secret.yaml"
  echo "The Secret was immutable; the replacement is immutable too."
else
  cp "$work_dir/mutable.yaml" "$work_dir/secret.yaml"
  echo "The Secret was mutable; the replacement stays mutable."
fi
test -s "$work_dir/secret.yaml"
retain_manifest=true
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  delete secret "$ACCOUNTING_SECRET"
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  create -f "$work_dir/secret.yaml"
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  get secret "$ACCOUNTING_SECRET" -o name > /dev/null
retain_manifest=false
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  rollout restart "deployment/$FULLNAME-backend"
)
```

Everything is prepared before the delete: the block stops with nothing changed if a variable is empty, the key file is missing or empty, the backend Deployment or the Secret is not found, or the Secret does not hold exactly the configured key. The replacement manifest is built in a private directory, so the key appears neither on a command line nor in the terminal, and the file in `ACCOUNTING_KEY_FILE` is never changed or deleted. Because the block reads the flag from the live Secret, it cannot recreate a Secret that no longer exists; to supply one, see [Manage the installation Secrets yourself](#manage-the-installation-secrets-yourself).

If the block stops before it attempts the delete, it removes the private directory. From just before the delete until the new Secret is confirmed to exist, it keeps the prepared manifest whatever stops it: an interrupt, a termination, a failed delete or a failed create. It then prints the path of the retained `secret.yaml`. That file holds the key, in a directory only your user can read, and keeping it is safer than removing the only prepared copy after the Secret is gone. Once the new Secret is confirmed, the block removes the directory; if only the final restart fails, run that `rollout restart` command again.

When the block reports a retained manifest, check whether the Secret exists:

```bash
kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
  --namespace "${NAMESPACE:?set the exact namespace}" \
  get secret "${ACCOUNTING_SECRET:?set the accounting key Secret name}" -o name
```

If it exists, run the block above again; it replaces the Secret from `ACCOUNTING_KEY_FILE` as before. If it is not found, create it from the retained manifest and restart the backend. Set `RETAINED_MANIFEST` to the path the block printed:

```bash
kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
  --namespace "${NAMESPACE:?set the exact namespace}" \
  create -f "${RETAINED_MANIFEST:?set the retained secret.yaml path the block printed}"
kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
  --namespace "${NAMESPACE:?set the exact namespace}" \
  rollout restart "deployment/${FULLNAME:?set the release full name}-backend"
```

In both cases, delete the retained directory afterwards.

A restored original key makes the stored accounting provider credentials readable again. A new key cannot decrypt them, so every accounting provider integration stops working. **Disconnect** may fail as well, because it reads the stored credentials first. Contact Noves support to reset each integration so that it can be connected again; rotate the key only when you have planned for that. The chart does not detect a lost accounting Secret. If the generated Secret is deleted, the next `helm upgrade` creates a new key in a new immutable Secret.

After the block has replaced the key of a generated Secret, run the installation's normal `helm upgrade`, with the chart version and values it already uses, so that the newest Helm revision records the key now in the cluster. Earlier revisions still hold the previous key and remain unsafe: a `helm rollback` to one of them writes that key back over a mutable Secret, even when the rollback succeeds, and fails against an immutable one. Do not roll back across a key change. A Secret named in `accounting.tokenEncryption.existingSecret` is not rendered by the chart, so the revisions that use it hold no key; a rollback to a revision from before you set that value makes the backend use the generated Secret again, with the key that revision stored.

A rollback or downgrade can also be rejected because the earlier manifest omits the immutable flag that the live Secret has. That applies to every immutable accounting Secret, whether a new installation generated it or an upgrade generated it after the earlier one was lost. Replacing the key does not get past it: the Secret would have to be recreated without the flag and with the same key. Regenerating a Secret also changes the key. A new installation has no earlier revision, but an upgrade that regenerated the Secret does, and those earlier revisions can contain a different key; removing the immutable flag does not make a rollback to them safe. This compatibility note concerns only a chart downgrade that keeps the current key.


## 5. Write the values file

Start with:

```yaml
imagePullSecrets:
  - name: noves-acr-pull
  - name: noves-ghcr-pull

database:
  existingSecret: noves-canton-data-app-database
  persistence:
    storageClass: managed-csi-premium

m2mIndexing:
  existingSecret: noves-canton-data-app-m2m-indexing-auth

canton:
  scanApiUrl: http://validator-app:5003/api/validator
  nodes:
    - id: main-node
      addr: participant:5001
      validatorParty: ""
      synchronizerAlias: global
      tls:
        existingSecret: noves-canton-ledger-mtls
        certificateKey: ca.crt
        clientCertificateKey: client.crt
        clientPrivateKeyKey: client.key
        serverName: ledger.example.com
      m2mIndexing:
        mode: global

oidc:
  provider: auth0
  appUrl: https://data.example.com
  auth0:
    domain: TENANT.auth0.com
    clientId: replace-with-browser-client-id
    audience: https://canton.network.global

routing:
  provider: ingress
  host: data.example.com
  tlsSecret: data-example-com-tls
  backend:
    enabled: true
    host: ""
    tlsSecret: ""
  ingress:
    className: nginx
```

An empty backend host produces `api.data.example.com`. An empty backend TLS Secret reuses `routing.tlsSecret`; that certificate must include both hostnames. Set `routing.backend.tlsSecret` when the backend uses a separate certificate. With Istio, the Gateway terminates TLS, so its certificate must cover both names.

Each node's `tls.certificateKey` is the participant server CA, not the client certificate. When the participant uses a publicly or otherwise system-trusted server certificate, keep the client pair and set `certificateKey: ""`; the chart then omits `cert_file` and the backend performs normal system hostname validation. The client keys must be set together and require `tls.existingSecret`.

`tls.serverName` is optional and should match the participant certificate SAN when `addr` uses a different internal host name.

For embedded mode, add the exact origins allowed to host the iframe:

```yaml
embedded:
  allowedOrigins:
    - https://host.example.com
```

Leave `embedded.allowedOrigins` empty for a standalone deployment. See the [embedded mode guide](../embedded_mode.md).

The backend stores exports on the retained `/exports` PVC by default. Set `exports.storage: s3` only when you have configured the typed `exports.s3` block and bucket access. Transaction-history backups use the independent `backup.s3` block. See [`values.yaml`](../chart/noves-canton-data-app/values.yaml) for the Secret key names and optional endpoint and region fields, and see [Container environment variables](environment-variables.md) for the variables injected into each container.

The defaults under `backend.performance` and `backend.streaming` suit a standard deployment. Change one value at a time while observing database load, backend memory, M2M indexing lag, and stream delivery.

Each `canton.nodes` entry is connected and indexed independently. Array order selects only the default node used by requests that omit `nodeId`; it does not establish a leader/follower or replication relationship.

For example, two participants that accept the same global M2M credentials can use:

```yaml
m2mIndexing:
  existingSecret: noves-canton-data-app-m2m-indexing-auth

canton:
  nodes:
    - id: validator-a
      addr: participant-a:5001
      validatorParty: "ValidatorA::..."
      synchronizerAlias: global
      tls: {}
      m2mIndexing:
        mode: global

    - id: validator-b
      addr: participant-b:5001
      validatorParty: "ValidatorB::..."
      synchronizerAlias: global
      tls: {}
      m2mIndexing:
        mode: global
```

`id`, `addr`, `tls`, and `m2mIndexing.mode` are required for every entry. `validatorParty` is an optional override for automatic discovery. `synchronizerAlias` is optional and defaults to `global`. An empty `tls: {}` selects plaintext and is valid only when the internal Ledger API connection does not require TLS.

`m2mIndexing.mode: global` uses the top-level `m2mIndexing.existingSecret` for every node that selects it. The same M2M token is presented to each participant, so its exact `sub` must exist as a Canton user with only `CanReadAsAnyParty` on every distinct participant. This is one shared user ID provisioned independently on each participant, not multiple users per validator.

To use a node-specific identity, create a separate
Secret and select `clientCredentials` or `staticToken`. The chart projects only that node's chosen
secret file into the backend pod under `/m2m-indexing-secrets/<node-id>`; the ConfigMap contains metadata
and a file path, never a secret value, and the frontend receives no mount.

```yaml
canton:
  nodes:
    - id: validator-a
      addr: participant-a:5001
      tls: {}
      m2mIndexing:
        mode: clientCredentials
        tokenEndpoint: https://TENANT.auth0.com/oauth/token
        clientId: noves-canton-data-app-m2m-indexing
        audience: "" # optional
        scope: "" # optional
        existingSecret: noves-canton-data-app-node-m2m-indexing
        clientSecretKey: client-secret
```

Create that Secret with `client-secret` from your secret manager. For a static token, use
`mode: staticToken`, set `existingSecret` and `staticTokenKey`, and leave the client-credentials
fields empty. Missing fields or mixed modes fail chart rendering; an explicit invalid file leaves
that node unready without using the global fallback. Restart the backend deployment after changing
the selected Secret because M2M indexing clients read the file at startup. The chart keeps
`M2M_INDEXER_ENABLED=true` in every mode; global token-source environment variables are rendered if
any node uses global mode. The top-level `m2mIndexing.existingSecret` is required only in that case.

## 6. Render and install

Render before changing the cluster. `--dry-run=server` lets the render read the cluster, which the chart needs to decide whether its Secrets already exist; it applies nothing:

```bash
helm template noves-canton-data-app ./chart/noves-canton-data-app \
  --kube-context "$KUBE_CONTEXT" \
  --namespace "$NAMESPACE" \
  --dry-run=server \
  --values enterprise-values.yaml |
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  apply --dry-run=server -f - >/dev/null
```

The rendered manifests contain Secret values, so the output is discarded here; do not paste it into a ticket or a log. Plain `helm template` renders offline and stops with `Refusing to generate secrets` unless the three Secrets are operator-managed; see [Argo CD and helm template](#argo-cd-and-helm-template).

Install the exact published OCI chart with the checked-out helper. `--version` selects the OCI chart
version; the checkout supplies its default but the helper never installs the local chart directory:

```bash
scripts/install-helm.sh \
  --kube-context "$KUBE_CONTEXT" \
  --namespace "$NAMESPACE" \
  --version 4.2.14 \
  --values /secure/path/values.yaml
```

The equivalent direct command is context- and version-explicit:

```bash
helm upgrade --install noves-canton-data-app \
  oci://ghcr.io/noves-inc/charts/noves-canton-app \
  --version 4.2.14 \
  --kube-context "$KUBE_CONTEXT" \
  --namespace "$NAMESPACE" \
  --values enterprise-values.yaml \
  --wait \
  --timeout 20m
```

## 7. Verify startup and M2M indexing

```bash
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" get pods
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  rollout status deployment/noves-canton-data-app-backend --timeout=20m
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  rollout status deployment/noves-canton-data-app-frontend --timeout=10m
kubectl --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  port-forward service/noves-canton-data-app-backend 8090:8090
```

From another terminal:

```bash
curl -fsS http://127.0.0.1:8090/health
curl -fsS http://127.0.0.1:8090/startupStatus | jq
curl -fsS http://127.0.0.1:8090/ready
curl -fsS http://127.0.0.1:8090/api/v2/capture/status | jq
```

After DNS and TLS are ready, verify the public backend route:

```bash
export BACKEND_URL=https://api.data.example.com

curl -fsS "$BACKEND_URL/health"
curl -fsS "$BACKEND_URL/ready"
curl -fsS "$BACKEND_URL/docs/v1/openapi.json" | jq '.info'
```

Open `https://api.data.example.com/docs` for Swagger UI. Requests to `/docs` on `data.example.com` still go to the frontend SPA because that hostname routes to the frontend Service.

`/ready` proves that startup and database preparation finished. It does not prove that participant M2M indexing is running. The M2M indexing response should report `captureEnabled: true`; after initial loading, the node should report `initialCaptureComplete: true` and `caughtUp: true`.

Backend readiness does not guarantee account access. After signing in, check **Backend Status → Installation Identity** for each node. If prompted, a validator operator with `CanActAs` rights for the validator party must [approve enrollment](account-setup.md#approve-installation-enrollment). Confirm that the node becomes **Active**.

## Troubleshooting

### Existing runtime ServiceAccounts and component placement

`backend`, `frontend` and `database` each accept `serviceAccountName` and
`automountServiceAccountToken`. An empty or absent name uses the namespace default
ServiceAccount; token mounting is `false` by default. A supplied name must identify
an existing ServiceAccount in the release namespace. The chart creates no
ServiceAccount, Role or RoleBinding and grants no Kubernetes API permissions, so
review the permissions of the ServiceAccount you name. Keep token mounting disabled
for ordinary application runtimes.

Each component also accepts `nodeSelector` and `tolerations`. Missing or `null` values
inherit the existing global setting. Explicit `{}` and `[]` clear that component's
setting; nonempty values replace it. Global `affinity` remains unchanged. Setting
only backend/frontend placement leaves the database workload and volume claims
unchanged. To move the database, plan a maintenance window, stop database writers
and confirm that its storage can attach to the destination nodes and zones.

Changing placement or a ServiceAccount does not change the database/export PVCs or
the accounting and installation Secret names. Keep using the original installation
KEK; see the [Security model](security.md#installation-credential-secrets).

| Symptom | Check |
|---|---|
| `ImagePullBackOff` | `kubectl describe pod`; fix ACR or GHCR access and `imagePullSecrets` |
| Database pod pending | `kubectl get pvc` and `kubectl describe pvc`; check the StorageClass and zone constraints |
| Ingress has no address | `kubectl get ingressclass` and `kubectl describe ingress`; confirm `routing.ingress.className` |
| Backend hostname does not resolve | Check the `api.` DNS record or the explicit `routing.backend.host` value |
| Backend TLS certificate mismatch | Add both names to the shared certificate or set `routing.backend.tlsSecret` |
| Istio render fails server dry-run | Install the VirtualService CRD or select `routing.provider: ingress` |
| Backend stays unready | Read `/startupStatus`, then backend logs |
| Ledger API TLS handshake fails | Check the node's client certificate/key pair, server CA or system trust, server-auth EKU, and that `canton.nodes[].tls.serverName` or `canton.nodes[].addr` matches a certificate SAN |
| Ledger API rejects the client | Confirm the participant trusts the client issuer and that `client.crt` includes any required intermediate certificates |
| Init container `installation-secrets` fails | Read its log; the named Secret key must hold the base64 encoding of 32 bytes (44 characters, no newline) |
| `helm upgrade` reports a missing installation KEK | Re-apply the backed-up `<release>-installation-kek` Secret; never let the chart generate a replacement for a database you keep |
| Backend exits after logging `Installation key store failed closed` | The KEK it was given does not decrypt the installation credential in the database. Restore the original KEK: [Recover from a KEK generated by mistake](#recover-from-a-kek-generated-by-mistake). Only if no copy of it exists, follow [Recover when the original KEK is lost](#recover-when-the-original-kek-is-lost) |
| Argo CD sync or `kubectl apply` fails with ``field is immutable when `immutable` is set`` on the KEK or accounting Secret | An apply tried to change an immutable Secret and Kubernetes refused; the live key is intact. Do not delete the Secret or change its key to make the apply pass. If an offline render of an earlier chart tried to replace a key, follow [Argo CD and helm template](#argo-cd-and-helm-template). On the accounting Secret, a rollback or downgrade causes the same error when its revision holds another key or its manifest omits the immutable flag: see [Restore or rotate the accounting key](#restore-or-rotate-the-accounting-key) |
| Render fails with `Refusing to generate secrets` | The render had no cluster access, as with `helm template`, `--dry-run=client` and Argo CD. Set the `existingSecret` values it lists: [Argo CD and helm template](#argo-cd-and-helm-template). To preview a Helm install or upgrade, use `--dry-run=server` |
| Accounting provider integration stops refreshing or exporting after a key change | The accounting key differs from the one that encrypted the stored credentials. Restore the original key from a backup. If none exists, contact Noves support to reset the integration so that it can be connected again: [Restore or rotate the accounting key](#restore-or-rotate-the-accounting-key) |
| M2M indexing disabled or stale | Read `/api/v2/capture/status`; verify the M2M indexing Secret, token subject, Canton user, and its exact rights |
| Browser login loops | Compare the Auth0 callback, logout, origin, audience, and `oidc.appUrl` values |
| Browser sign-in succeeds but Ledger API calls return `401` | Inspect a newly issued browser token; confirm its issuer, Ledger API audience, provider-required scope, and exact `sub`, then confirm the matching Canton user exists on the selected participant |
| Startup fails while reading connected synchronizers | Inspect the M2M token and confirm its issuer, Ledger API audience, exact `sub`, matching Canton user, and `CanReadAsAnyParty` right for the affected node |

## Uninstall

```bash
helm uninstall noves-canton-data-app \
  --kube-context "$KUBE_CONTEXT" \
  --namespace "$NAMESPACE"
```

Helm retains the database PVC, exports PVC, generated accounting-key Secret, and generated installation KEK Secret. Remove them only after satisfying backup and retention requirements; see the [Security model](security.md#installation-credential-secrets). Helm deletes the canary capability Secret, and the next installation gets a new one.

## Database connection limits and timeouts

Set these independently in your values file; no connection-string Secret is needed:

```yaml
backend:
  performance:
    database:
      maxPoolSize: 40
      connectionTimeoutSeconds: 15
      commandTimeoutSeconds: 120
      # Optional; leave unset to preserve the existing budget.
      # tempFileLimitMb: 8192
```

These are the Helm defaults: up to 40 connections per backend pool and a 120-second default SQL command deadline. `connectionTimeoutSeconds` separately controls waiting for a connection, including when the pool is full, and defaults to 15 seconds. These settings do not change browser or operation-specific deadlines. Values explicitly set in your overrides file take precedence over the chart defaults.

Apply through your normal Helm upgrade with the chart and backend from the release that introduces these settings. The backend rolls when these values change. If you previously set `INDEX_DB_CONNECTION_STRING` through `backend.extraEnv`, remove that entry to use these standalone settings; the complete connection string otherwise takes precedence. Preserve any custom connection or TLS options before removing an override.

Increase limits one at a time while monitoring database load and request latency. Raising the pool limit increases potential database concurrency; raising command timeouts can keep connections occupied longer. Neither change is a substitute for diagnosing slow or blocked queries. See [environment variables](environment-variables.md#backend) for supported ranges and Compose equivalents.

Starting with **4.2.9**, `tempFileLimitMb` controls PostgreSQL temporary-file space per process,
independently of the volume capacity and command timeout. For example, `tempFileLimitMb: 8192`
allows 8 GiB per process. When unset, existing settings are preserved and the earlier 2 GiB ceiling remains in force. Use a finite budget that fits the actual
free database storage and concurrent queries; parallel workers can each consume their own budget.
Increasing this value does not resolve lock contention or guarantee that an export will complete.
Keep an explicitly raised value in your values file on later upgrades. Removing the override
restores the earlier validation ceiling and refuses startup if the effective role budget is still above 2 GiB.

The backend applies this setting to its runtime database role during automatic startup and checks
it on a fresh connection. With restricted migration credentials, a database administrator must
preconfigure that role's global `temp_file_limit` to the same value, for example:

```sql
ALTER ROLE "<runtime-role>" SET temp_file_limit = '8192MB';
```

This is a server-wide default for that role: use a dedicated runtime role on a shared server.
Database/session overrides must match the configured budget; conflicting overrides fail validation.
External connection poolers must recycle existing server connections to pick up a new role default. In migration `validate` mode,
the backend checks the effective value without changing it. The setting also applies when an
explicit connection string is used. Restart the backend after changing it.

Before downgrading to 4.2.8 or earlier, set the budget back to 2048 MiB or less while running 4.2.9
and restart it to apply the change: older backends reject values above 2 GiB at startup.
Do this before `helm rollback`, which changes the backend image and values together. If already
rolled back, a database administrator can restore the global runtime-role setting with
`ALTER ROLE "<runtime-role>" SET temp_file_limit = '2GB';` and recycle runtime connections.
Restore any database/session override above 2 GiB too.
