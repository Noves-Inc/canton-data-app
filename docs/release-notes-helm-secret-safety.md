# Helm chart: secret safety for Argo CD and helm template (draft)

> Draft for the next chart release. The version number, image pins and release date are decided at release time; nothing here is published yet.

## What changes

- **Offline renders no longer generate keys.** `helm template`, client-side dry runs and Argo CD render the chart without reading the cluster. Earlier charts generated three new random keys in every such render. The chart now stops with `Refusing to generate secrets` before it produces any manifest, and lists the settings that are still empty among `accounting.tokenEncryption.existingSecret`, `installation.kek.existingSecret` and `installation.canary.existingSecret`.
- **The generated accounting key Secret is immutable.** Kubernetes rejects any apply that would replace `ACCOUNTING_TOKEN_ENCRYPTION_KEY`. An upgrade keeps the existing key byte for byte and only sets the flag.
- **An accounting Secret without its key fails the render.** The chart names the Secret and the key instead of writing a new key into it.
- **A lost KEK has a documented fallback.** When the original KEK cannot be recovered at all, the backend log now links to [Recover when the original KEK is lost](helm.md#recover-when-the-original-kek-is-lost). With Helm it deletes the failed backend Deployment and lets Helm or Argo CD create it again, so that later upgrades accept the replacement KEK; scaling the Deployment down and up is not enough. Docker Compose has the [same procedure](docker-compose.md#recover-when-the-original-kek-is-lost).

`helm install` and `helm upgrade` against a cluster work as before: they read the namespace, reuse the Secrets they find, and generate the three Secrets on a new installation. Docker Compose installations are not affected by the chart changes.

## Before you upgrade with Helm

- **Create the namespace before the first install.** Helm renders the chart before `--create-namespace` creates the namespace, and the chart cannot tell a missing namespace from an offline render. On an existing installation nothing changes.
- **Replace plain `helm template` checks.** Use `helm template --dry-run=server` or `helm upgrade --dry-run=server`, which read the cluster. A `--dry-run` without `=server` renders offline and stops like `helm template`. `helm lint` still passes and prints the refusal as a note.
- **Restoring or rotating the accounting key** now means deleting and recreating its Secret and restarting the backend. A new key cannot decrypt stored accounting provider credentials, and **Disconnect** may fail as well; contact Noves support to reset the integrations so that they can be connected again. See [Restore or rotate the accounting key](helm.md#restore-or-rotate-the-accounting-key).

## Argo CD and helm template: required migration

An installation synced by Argo CD, or applied from `helm template` output, must manage all three Secrets itself before it moves to this chart. Follow the steps in this order. Do not change the values first.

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

The three `SOURCE_` variables name the Secrets the installation uses now. The chart shortens generated names when the full name is long, so compare them with the output of `kubectl get secret -l app.kubernetes.io/instance=<release>` and set the exact names it lists.

1. **Pause automatic sync before you note or copy anything.** While the earlier chart is still the sync target, an automatic sync or self-heal can write a new accounting key and a new canary into the generated Secrets and restart the backend. If that happens after you copy the values in step 3 and before the sync in step 6, the copies no longer match what the backend used in between, and accounting provider credentials stored in that time cannot be decrypted with the copied key. First look at the current policy, because step 9 restores exactly that:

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
2. **Only now note the installation identity.** Open the Backend Status page and note the installation ID and status in the **Installation Identity** section.
3. **Copy the live values into new Secrets** whose names differ from the generated ones. The copies go through private files that are removed afterwards, and the command confirms each copy without printing a value:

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
4. **Keep Argo CD from pruning the old Secrets** during the next sync, so that they stay until you have verified the result. Helm's `helm.sh/resource-policy: keep` annotation does not stop Argo CD from pruning:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     annotate secret \
     "${SOURCE_ACCOUNTING_SECRET:?set the current accounting key Secret name}" \
     "${SOURCE_KEK_SECRET:?set the current KEK Secret name}" \
     "${SOURCE_CANARY_SECRET:?set the current canary Secret name}" \
     argocd.argoproj.io/sync-options=Prune=false
   ```

   Argo CD reports the Application as out of sync while Secrets it would prune remain.
5. **Set all three `existingSecret` values**, together with the new chart version:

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

   `installation.kek.existingSecret` and `installation.canary.existingSecret` must not name `<fullname>-installation-kek` or `<fullname>-installation-canary`: the chart reserves the names it generates. Use distinct names for all three.
6. **Sync the Application by hand**, for example with `argocd app sync "$ARGOCD_APP"`. Automatic sync stays paused. The backend and frontend restart once to mount the new Secrets. With these values the render contains no random data, so later syncs show no difference and restart nothing.
7. **Verify before removing anything.** The backend becomes ready, and the **Installation Identity** section of the Backend Status page shows the same installation ID and status you noted in step 2:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     rollout status "deployment/${FULLNAME:?set the release full name}-backend" --timeout=20m
   ```

   Then check each accounting provider integration, as described below.
8. **Only then remove the old generated Secrets.** Make sure the accounting key and the KEK are in your backup first:

   ```bash
   kubectl --context "${KUBE_CONTEXT:?set the exact context}" \
     --namespace "${NAMESPACE:?set the exact namespace}" \
     delete secret \
     "${SOURCE_ACCOUNTING_SECRET:?set the current accounting key Secret name}" \
     "${SOURCE_KEK_SECRET:?set the current KEK Secret name}" \
     "${SOURCE_CANARY_SECRET:?set the current canary Secret name}"
   ```

9. **Restore the sync policy you noted in step 1**, and only now that step 7 has passed and step 8 is done. If sync was manual before, leave it manual. Otherwise:

   ```bash
   argocd app set "${ARGOCD_APP:?set the Argo CD Application name}" --sync-policy automated
   ```

   Add `--auto-prune`, `--self-heal` and `--allow-empty` to that command only for the options that were on in step 1. Do not enable an option that was off before. For a declaratively defined Application, put the `spec.syncPolicy.automated` block back into its definition exactly as it was.

**The accounting key may already have been replaced.** With earlier chart versions the generated accounting Secret was not immutable, so every Argo CD sync could write a new random key into it while Kubernetes rejected the new KEK in the same sync. The value you copy in step 3 is then the latest key, not the one your stored provider credentials were encrypted with, and the earlier key cannot be read back from the live Secret. If you have a backup of the earlier key, use it as the value of the new accounting Secret; see [Restore or rotate the accounting key](helm.md#restore-or-rotate-the-accounting-key). After the migration, open each accounting provider integration (QuickBooks, Xero) and confirm that it still refreshes and exports. If one fails and no backup of its key exists, contact Noves support to reset that integration so that it can be connected again; **Disconnect** may fail as well, because it reads the stored credentials first.

**A new Argo CD installation** creates the namespace and the three Secrets before the first sync, each from `openssl rand -base64 32 | tr -d '\n'` written to a private file. See [New installation](helm.md#new-installation).

### Errors you may see

| Error | Meaning | Action |
|---|---|---|
| ``Secret "<fullname>-installation-kek" is invalid: data: Forbidden: field is immutable when `immutable` is set``, reported by the Kubernetes API during a sync | An offline render of an earlier chart tried to replace the KEK, and Kubernetes refused. The live KEK is intact and protected. | Do not delete the Secret to make the sync pass. Follow the migration above. |
| `Refusing to generate secrets`, reported while rendering, in Argo CD as a manifest generation error | This chart stopped an offline render that would have generated new keys. The render produced no manifest, so nothing was applied and the running installation is unchanged. | Create the Secrets the message lists and set the values. |

The complete reference is [Argo CD and helm template](helm.md#argo-cd-and-helm-template).
