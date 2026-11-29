# Contributor note: installation-secret invariants

This note preserves the Helm implementation rules previously embedded in the operator guide. Operator backup and restore policy lives in the [Security model](../security.md#installation-credential-secrets); recovery commands live in the [Helm guide](../helm.md#recover-from-a-kek-generated-by-mistake), including the [lost-KEK fallback](../helm.md#recover-when-the-original-kek-is-lost) and the [offline-render rules](../helm.md#argo-cd-and-helm-template).

The rules are implemented in [`cda.validate` and `cda.installationSecretValues`](../../chart/noves-canton-data-app/templates/_helpers.tpl), the [KEK](../../chart/noves-canton-data-app/templates/installation-kek-secret.yaml), [canary](../../chart/noves-canton-data-app/templates/installation-canary-secret.yaml) and [accounting](../../chart/noves-canton-data-app/templates/accounting-secret.yaml) Secret templates and the [backend](../../chart/noves-canton-data-app/templates/backend.yaml)/[frontend](../../chart/noves-canton-data-app/templates/frontend.yaml) templates. [`scripts/test-chart.sh`](../../scripts/test-chart.sh) pins validation, offline-render, lookup, wrong-restore, recovery and file-permission behavior.

## Secret identity and rendering

- Generated names derive from `cda.fullname`; long names retain a prefix, an eight-character hash and the role suffix within the Kubernetes 63-character limit.
- `installation.kek.existingSecret` and `installation.canary.existingSecret` must be Kubernetes Secret names; their `key` values must be Kubernetes Secret keys. One operator-managed Secret may hold both values only under distinct keys.
- The generated KEK name remains reserved for the KEK and the generated canary name for the capability, even after moving to operator-managed Secrets. Neither role may name its own generated Secret as `existingSecret`: that would remove a mounted Secret from the rendered release. Cross-role reuse could expose the KEK to the frontend.
- `podAnnotations` cannot override `noves.fi/installation-kek-secret`, `checksum/installation-kek` or `checksum/installation-canary`. `backend.extraEnv` cannot override `INSTALLATION_KEK_FILE` or `INSTALLATION_CANARY_CAPABILITY_FILE`.
- Secret values are memoized once per render, so Secret data and pod-template checksums agree. Lookup reuses a generated canary; a missing generated canary Secret/key permits a new value because the capability has no stored state.
- The memo and the namespace probe live in `.Release.cdaRenderState`, which only Helm fills. Values, `--set` and `--skip-schema-validation` cannot pre-seed them.
- Every `lookup` of the chart is in `_helpers.tpl`. The test harness substitutes exactly those and fails if any other lookup exists, so a lookup added elsewhere would be untested.

## Generation needs a readable namespace

- `cda.clusterReadable` reads the `kube-root-ca.crt` ConfigMap that Kubernetes publishes in every namespace. `lookup` answers "not found" both for an absent object and for a renderer without cluster access, and this probe is the only way to tell them apart. It has no values override.
- A value is generated only when the probe is readable and lookup found no Secret for that role. This holds for the KEK, the canary and the accounting key alike.
- When the probe is not readable, every role with neither a Secret found by lookup nor an `existingSecret` is collected and the render fails once, naming all of the missing settings among `installation.kek.existingSecret`, `installation.canary.existingSecret` and `accounting.tokenEncryption.existingSecret`. Without this, `helm template`, client-side dry runs and Argo CD would emit new random keys on every render. `helm lint` turns template failures into notes, so it prints the message and passes; nothing it renders is applied.
- A Secret found by lookup is reused even when the probe is absent. The probe decides only whether a missing Secret may be generated.
- The KEK failures below run before the aggregate failure: a lost or mismatched KEK must be restored, and no `existingSecret` setting repairs it.
- An absent probe is also what `helm install --create-namespace` sees on a namespace that does not exist yet, because Helm renders before creating it. That is a deliberate false positive; the namespace must exist first. A caller forbidden to read ConfigMaps gets Helm's own lookup error.
- With all three Secrets operator-managed, an offline render contains no random data and repeated renders are byte-identical.

## Accounting key

- The accounting key is computed in `cda.installationSecretValues` with the installation secrets. A Secret found by lookup is reused byte for byte.
- A Secret that exists without its configured key is a render failure naming the Secret and the key, for the generated and the operator-managed Secret alike. The key is never generated into an existing Secret.
- The generated Secret is immutable and retained on uninstall. An upgrade from a chart whose Secret was mutable keeps the data and only sets the flag.
- `accounting.tokenEncryption.existingSecret` may name the Secret's own generated name; that name is not reserved, because earlier guides showed it.
- There is deliberately no lost-Secret detection and no rotation for the accounting key: on a readable namespace a missing generated Secret gets a new key. Restoring or rotating is an operator action (delete, recreate, restart the backend). A new key cannot decrypt stored provider credentials, and the backend's disconnect decrypts them before deleting the row, so the operator docs send a failed integration to Noves support instead of promising self-service reconnect.

## Live-backend evidence and recovery

- The release's live `<fullname>-backend` Deployment names its KEK Secret and records the copied value's checksum. A selected KEK Secret missing its key is a render failure. A selected Secret with a value that differs from the live checksum is also a render failure.
- A missing selected KEK Secret is a render failure while that live Deployment names a KEK Secret or carries a KEK checksum. These checks apply to generated and operator-managed Secrets, including transitions between names or keys; a readable value must remain the same.
- The generated KEK Secret is immutable and retained on uninstall. Kubernetes rejects an apply carrying a different value; restoring over an incorrect value requires deleting and recreating the Secret with the original value.
- If both the selected generated Secret and live dependency evidence are absent, the chart generates a KEK and its notes warn by name. This can occur after uninstall, release/fullname renaming, or deletion of both the backend Deployment and KEK Secret, and only on a namespace the render can read; client-side rendering without lookups fails instead. An operator-managed Secret is not generated by the chart.
- A failed backend launched with a newly generated KEK records that new checksum. Selecting the original KEK alone then fails the mismatch guard; deleting only the failed Deployment removes that stale evidence so the next upgrade can restore the original binding. The backend refuses to start if it cannot decrypt the stored credential; generating a different KEK does not recover it. When the original KEK is lost for good, the only way forward is removing the node's `installation_credentials` row so that the node enrolls a new identity; the chart has no reset command for this, and the runtime database role has no `DELETE` on that table. That procedure must delete the failed backend Deployment and recreate it through Helm or Argo CD, never scale it: a Deployment scaled to zero and back keeps the lost KEK's checksum, the backend becomes ready under the replacement KEK, and every later upgrade then fails the mismatch guard. `scripts/test-chart.sh lookup` pins the render side and the wording of the operator procedure.

## File and rollout mechanics

The `installation-secrets` init container runs as the pod's runtime user and copies projected Secrets into a memory-backed `emptyDir` at `/installation-secrets`. It validates the base64 text of 32 bytes (44 characters, no newline), sets owner-only `0600` files and verifies their ownership. The backend user is `1654`; the frontend user is `1000` and never receives the KEK. Application containers mount these copies read-only. The backend is limited to one replica; every frontend replica uses the same canary Secret.

Pod-template checksums roll the consumers when Helm can read changed Secret values. This includes operator-managed Secrets visible to lookup. A client-side renderer cannot obtain those live values, so its pod templates carry no installation checksums; operators supply existing Secrets and restart consumers when changing them outside a Helm upgrade. During a canary rollout the frontend can temporarily receive a refusal until both sides hold the new value; it retries without changing the installation's prior state.
