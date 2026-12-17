#!/usr/bin/env bash
set -euo pipefail

# Chart render contracts. Everything here is client-side: KUBECONFIG points at an empty file, so neither
# helm lint nor helm template can reach a cluster, and lookup always answers "not found". That is the
# state of helm template and of Argo CD's repo server, and offline_secret_contracts pins what the chart
# does there, on the unmodified chart. Every other contract needs cluster state, which the lookup
# harness below supplies: a chart copy whose lookups (the Secret list probe, the three Secrets and the
# backend Deployment) read a fake cluster state from a file. render and expect_render_failure put the
# unmodified chart behind a harness whose Secret list is a valid, empty SecretList, which is what helm
# install sees on a fresh namespace and on one that --create-namespace has yet to create.

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
chart="$root/chart/noves-canton-data-app"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
export KUBECONFIG="$scratch/empty-kubeconfig"
: >"$KUBECONFIG"

fail() { echo "FAIL: $*" >&2; exit 1; }
command -v helm >/dev/null 2>&1 || fail "helm is required"
python3 -c 'import yaml' 2>/dev/null || fail "python3 with PyYAML is required"

values="$scratch/values.yaml"
cat >"$values" <<'EOF'
oidc:
  provider: auth0
  appUrl: https://data.example.com
  auth0:
    domain: tenant.auth0.com
    clientId: browser-client
    audience: https://canton.network.global
EOF

# Sets resolved_chart to a chart copy behind the lookup harness. A directory that already is a harness
# (it has lookup-state.yaml) is used as it is. The unmodified chart gets one shared copy whose namespace
# is readable and empty; any other chart directory gets its own.
readable_chart=""
online_chart() {
  if [[ -f "$1/lookup-state.yaml" ]]; then
    resolved_chart="$1"
  elif [[ "$1" == "$chart" ]]; then
    [[ -n "$readable_chart" ]] || readable_chart="$(readable_harness "$chart")" || fail "lookup harness could not be built"
    resolved_chart="$readable_chart"
  else
    resolved_chart="$(readable_harness "$1")" || fail "lookup harness could not be built"
  fi
}

render() {
  local target="$1" resolved_chart
  online_chart "$2"
  shift 2
  helm template cda "$resolved_chart" --namespace cda-test --values "$values" "$@" >"$target"
}

# Runs a Python assertion block against a rendered manifest. The block sees `docs` (all objects),
# `find(kind, name)`, `pod(component)` and `check(condition, message)`.
assert_render() {
  local manifest="$1" label="$2"
  python3 - "$manifest" "$label" 3<&0 <<'PY'
import base64, os, sys, yaml

manifest, label = sys.argv[1], sys.argv[2]
with open(manifest) as handle:
    docs = [d for d in yaml.safe_load_all(handle) if d]

def find(kind, name):
    matches = [d for d in docs if d.get("kind") == kind and d["metadata"]["name"] == name]
    return matches[0] if matches else None

def pod(component):
    deployment = find("Deployment", f"cda-{component}")
    if deployment is None:
        raise SystemExit(f"FAIL [{label}]: missing {component} Deployment")
    return deployment["spec"]["template"]

def check(condition, message):
    if not condition:
        raise SystemExit(f"FAIL [{label}]: {message}")

def secret_value(secret, key):
    raw = base64.b64decode(secret["data"][key])
    check(len(raw) == 44, f"{secret['metadata']['name']} value is {len(raw)} bytes, expected 44")
    check(len(base64.b64decode(raw, validate=True)) == 32, "value does not decode to 32 bytes")
    return raw

exec(os.fdopen(3).read())
PY
}

# What a renderer without cluster state gets from the unmodified chart: helm template and Argo CD.
# It must never generate a key, because every render would generate a different one.
offline_secret_contracts() {
  local output="$scratch/offline-failure.out" stdout="$scratch/offline-stdout.yaml"
  local -a settings=(installation.kek.existingSecret installation.canary.existingSecret accounting.tokenEncryption.existingSecret)
  local -a managed=(
    --set installation.kek.existingSecret=operator-kek
    --set installation.canary.existingSecret=operator-canary
    --set accounting.tokenEncryption.existingSecret=operator-accounting
  )
  local setting selected needle example
  offline() { helm template cda "$chart" --namespace cda-test --values "$values" "$@"; }

  if offline >"$stdout" 2>"$output"; then
    fail "[offline-default] a renderer without cluster state generated fresh secrets"
  fi
  [[ ! -s "$stdout" ]] || fail "[offline-default] a failed render still emitted manifests"
  for setting in "${settings[@]}"; do
    grep -Fq "$setting" "$output" || { cat "$output" >&2; fail "[offline-default] the failure does not list $setting"; }
  done
  [[ "$(grep -o 'Refusing to generate secrets' "$output" | wc -l | tr -d ' ')" == 1 ]] ||
    { cat "$output" >&2; fail "[offline-default] expected exactly one aggregate failure"; }
  for needle in 'no cluster state for namespace cda-test' 'helm template' 'Argo CD' 'new random keys on every render' \
    'reuse the existing key values' '--dry-run=server' \
    'https://github.com/Noves-Inc/canton-data-app/blob/master/docs/helm.md#argo-cd-and-helm-template'; do
    grep -Fq -- "$needle" "$output" || { cat "$output" >&2; fail "[offline-default] the failure does not explain: $needle"; }
  done
  # An offline render says nothing about whether the namespace exists, and helm install
  # --create-namespace is supported: the failure must not blame a missing namespace, name a bootstrap
  # object, or present creating the namespace as the fix.
  for needle in 'kube-root-ca' 'ConfigMap' 'create namespace' 'create the namespace' 'does not exist' 'create it first'; do
    ! grep -Fiq -- "$needle" "$output" ||
      { cat "$output" >&2; fail "[offline-default] the failure blames the namespace: $needle"; }
  done
  # The section the failure sends operators to exists in the guide.
  grep -Fxq '### Argo CD and helm template' "$root/docs/helm.md" ||
    fail "[offline-default] docs/helm.md has no 'Argo CD and helm template' section"
  # So does the section the backend's fail-closed log links to, and its Compose counterpart.
  grep -Fxq '### Recover when the original KEK is lost' "$root/docs/helm.md" ||
    fail "[offline-default] docs/helm.md has no 'Recover when the original KEK is lost' section"
  grep -Fxq '#### Recover when the original KEK is lost' "$root/docs/docker-compose.md" ||
    fail "[offline-default] docs/docker-compose.md has no 'Recover when the original KEK is lost' section"

  # Each role is judged on its own: the failure lists exactly the settings that are still empty.
  for selected in "${settings[@]}"; do
    if offline --set "$selected=operator-secret" >"$stdout" 2>"$output"; then
      fail "[offline-partial] rendered with only $selected set"
    fi
    for setting in "${settings[@]}"; do
      if [[ "$setting" == "$selected" ]]; then
        ! grep -Fq "$setting" "$output" || fail "[offline-partial] $setting is set but listed as missing"
      else
        grep -Fq "$setting" "$output" || fail "[offline-partial] $setting is not listed with only $selected set"
      fi
    done
    local -a others=()
    for setting in "${settings[@]}"; do
      [[ "$setting" == "$selected" ]] || others+=(--set "$setting=operator-secret-${#others[@]}")
    done
    if offline "${others[@]}" >"$stdout" 2>"$output"; then
      fail "[offline-partial] rendered with $selected empty"
    fi
    for setting in "${settings[@]}"; do
      if [[ "$setting" == "$selected" ]]; then
        grep -Fq "$setting" "$output" || fail "[offline-partial] $setting is the only empty setting but is not listed"
      else
        ! grep -Fq "$setting" "$output" || fail "[offline-partial] $setting is set but listed as missing"
      fi
    done
  done

  # The probe has no override. The schema rejects internal state as values, and without the schema
  # neither a value nor a pre-seeded memo makes an offline render generate or adopt a key.
  cat >"$scratch/forged-values.yaml" <<'YAML'
__clusterReadable: true
__installationSecretValues:
  kek: Zm9yZ2VkLWtlaw==
  canary: Zm9yZ2VkLWNhbmFyeQ==
  accounting: Zm9yZ2VkLWFjY291bnRpbmc=
cdaRenderState:
  clusterReadable: true
  secretValues:
    kek: Zm9yZ2VkLWtlaw==
YAML
  if offline --values "$scratch/forged-values.yaml" >"$stdout" 2>"$output"; then
    fail "[offline-override] the schema accepted internal render state as values"
  fi
  if offline --skip-schema-validation --values "$scratch/forged-values.yaml" >"$stdout" 2>"$output"; then
    fail "[offline-override] values overrode the cluster probe"
  fi
  grep -Fq 'Refusing to generate secrets' "$output" || { cat "$output" >&2; fail "[offline-override] unexpected failure"; }
  [[ ! -s "$stdout" ]] || fail "[offline-override] a failed render still emitted manifests"

  # helm lint renders without a cluster too. Lint turns a template failure into a note and applies
  # nothing, so it passes; it must still say why a real render would stop, and say nothing once the
  # three Secrets are operator-managed.
  helm lint "$chart" --values "$values" >"$output" 2>&1 || { cat "$output" >&2; fail "[offline-lint] helm lint"; }
  grep -Fq 'Refusing to generate secrets' "$output" || { cat "$output" >&2; fail "[offline-lint] lint does not report the refusal"; }
  helm lint "$chart" --values "$values" "${managed[@]}" >"$output" 2>&1 ||
    { cat "$output" >&2; fail "[offline-lint] helm lint with operator-managed Secrets"; }
  ! grep -Fq 'Refusing to generate secrets' "$output" || fail "[offline-lint] lint reports a refusal although nothing is generated"

  # With all three Secrets operator-managed the render holds no random value: two renders are identical.
  offline "${managed[@]}" >"$scratch/offline-one.yaml"
  offline "${managed[@]}" >"$scratch/offline-two.yaml"
  cmp "$scratch/offline-one.yaml" "$scratch/offline-two.yaml" || fail "[offline-managed] repeated manifests differ"
  assert_render "$scratch/offline-one.yaml" offline-managed <<'PY'
check([d["metadata"]["name"] for d in docs if d.get("kind") == "Secret"] == [],
      "an offline render with operator-managed Secrets must render no Secret")
backend = pod("backend")
annotations = backend["metadata"]["annotations"]
check(annotations["noves.fi/installation-kek-secret"] == "operator-kek", "KEK marker names the operator Secret")
check(not any(k.startswith("checksum/installation-") for k in annotations),
      "values an offline render cannot read must not be checksummed")
main = [c for c in backend["spec"]["containers"] if c["name"] == "backend"][0]
refs = [e["valueFrom"]["secretKeyRef"] for e in main["env"] if e["name"] == "ACCOUNTING_TOKEN_ENCRYPTION_KEY"]
check(refs == [{"name": "operator-accounting", "key": "accounting-token-encryption-key"}], f"accounting key reference {refs}")
sources = {v["name"]: v for v in backend["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check([s["secret"]["name"] for s in sources] == ["operator-kek", "operator-canary"], "backend projection")
fsources = {v["name"]: v for v in pod("frontend")["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check([s["secret"]["name"] for s in fsources] == ["operator-canary"], "frontend projection")
PY

  # The Secret names the Helm guide tells operators to create are accepted for the release name the
  # guide installs, where a name ending like a generated one would be refused as reserved.
  local -a documented=(
    --set accounting.tokenEncryption.existingSecret=noves-canton-data-app-operator-accounting-key
    --set installation.kek.existingSecret=noves-canton-data-app-operator-kek
    --set installation.canary.existingSecret=noves-canton-data-app-operator-canary
  )
  for needle in "${documented[@]}"; do
    [[ "$needle" == --set ]] || grep -Fq "existingSecret: ${needle#*=}" "$root/docs/helm.md" ||
      fail "[offline-documented] docs/helm.md does not show ${needle#*=}"
  done
  helm template noves-canton-data-app "$chart" --namespace validator --values "$values" "${documented[@]}" >"$scratch/documented.yaml"
  if helm template noves-canton-data-app "$chart" --namespace validator --values "$values" "${documented[@]}" \
    --set installation.kek.existingSecret=noves-canton-data-app-installation-kek >"$stdout" 2>"$output"; then
    fail "[offline-documented] the generated KEK name was accepted as an operator Secret"
  fi
  grep -Fq 'own generated Secret' "$output" || { cat "$output" >&2; fail "[offline-documented] reserved-name failure"; }
  ! grep -Eq 'noves-canton-data-app-(installation-(kek|canary)|accounting-token-encryption)\b' "$root/docs/helm.md" ||
    fail "[offline-documented] docs/helm.md still shows a generated Secret name as an operator Secret"

  # The shipped example values render offline once the three Secrets are named, and only then.
  for example in enterprise istio; do
    offline --values "$chart/examples/$example-values.yaml" "${managed[@]}" >"$scratch/example-$example.yaml"
    EXAMPLE="$example" assert_render "$scratch/example-$example.yaml" "example-$example" <<'PY'
kinds = {d["kind"] for d in docs}
check({"Deployment", "StatefulSet", "Service", "ConfigMap"} <= kinds, f"example renders {sorted(kinds)}")
check(("Ingress" if os.environ["EXAMPLE"] == "enterprise" else "VirtualService") in kinds, "example routing objects")
check("Secret" not in kinds, "example renders no Secret offline")
PY
    if offline --values "$chart/examples/$example-values.yaml" >"$stdout" 2>"$output"; then
      fail "[example-$example] the example generated secrets offline"
    fi
  done
}

expect_render_failure() {
  local label="$1" expected="$2" chart_dir="$3"
  shift 3
  local resolved_chart
  online_chart "$chart_dir"
  chart_dir="$resolved_chart"
  if helm template cda "$chart_dir" --namespace cda-test --values "$values" "$@" >"$scratch/failure.out" 2>&1; then
    fail "[$label] render succeeded"
  fi
  # Helm versions render schema paths either as JSON pointers or dotted keys.
  # Require the same field in either form; rendering must still have failed.
  local dotted="${expected#/}"
  dotted="${dotted//\//.}"
  grep -Fq -- "$expected" "$scratch/failure.out" || {
    [[ "$expected" == /* ]] && grep -Fq -- "$dotted" "$scratch/failure.out"
  } || { echo "args: $*" >&2;
    cat "$scratch/failure.out" >&2
    fail "[$label] failure does not mention: $expected"
  }
}

database_tuning_contracts() {
  local manifest="$scratch/database-tuning.yaml"
  render "$manifest" "$chart"
  assert_render "$manifest" database-defaults <<'PYTEST'
env = {e['name']: e.get('value') for e in pod('backend')['spec']['containers'][0]['env']}
for name, value in [('DATABASE_MAX_POOL_SIZE', '40'), ('DATABASE_CONNECTION_TIMEOUT_SECONDS', '15'), ('DATABASE_COMMAND_TIMEOUT_SECONDS', '120')]:
    check(env.get(name) == value, f"{name} default")
check(env.get('ACCOUNTING_EXPORT_MAX_ROWS') == '1000000', 'export row default')
check(env.get('ACCOUNTING_EXPORT_SELECTION_TIMEOUT_SECONDS') == '30', 'export timeout default')
check('DATABASE_TEMP_FILE_LIMIT_MB' not in env, 'unset temp budget preserves existing defaults')
check(env.get('DATABASE_VOLUME_USAGE_LIMIT') == '0.85', 'database volume usage default')

db = find('StatefulSet', 'cda-database')['spec']['template']['spec']
db_container = db['containers'][0]
db_env = {e['name']: e.get('value') for e in db_container['env']}
for name, value in [
    ('POSTGRES_SHARED_BUFFERS', '512MB'),
    ('POSTGRES_EFFECTIVE_CACHE_SIZE', '2GB'),
    ('POSTGRES_WORK_MEM', '16MB'),
    ('POSTGRES_MAINTENANCE_WORK_MEM', '256MB'),
    ('POSTGRES_MAX_CONNECTIONS', '200'),
    ('POSTGRES_MAX_WAL_SIZE', '8GB'),
    ('POSTGRES_CHECKPOINT_TIMEOUT', '15min'),
]:
    check(db_env.get(name) == value, f"{name} default")
check('args' not in db_container, 'database container should omit args when extraArgs is empty')
dshm = [v for v in db['volumes'] if v['name'] == 'dshm'][0]
check(dshm['emptyDir']['sizeLimit'] == '1Gi', 'dshm default sizeLimit')
PYTEST
  render "$manifest" "$chart" \
    --set backend.accountingExport.maxRows=100000000 \
    --set backend.accountingExport.selectionTimeoutSeconds=3600 \
    --set backend.performance.database.maxPoolSize=20 \
    --set backend.performance.database.connectionTimeoutSeconds=45 \
    --set backend.performance.database.commandTimeoutSeconds=30 \
    --set backend.performance.database.tempFileLimitMb=8192 \
    --set database.shmSize=4Gi \
    --set database.postgresql.sharedBuffers=4GB \
    --set database.postgresql.effectiveCacheSize=12GB \
    --set database.postgresql.workMem=64MB \
    --set database.postgresql.maintenanceWorkMem=64kB \
    --set database.postgresql.extraArgs[0]=-c \
    --set database.postgresql.extraArgs[1]=random_page_cost=1.1
  assert_render "$manifest" database-overrides <<'PYTEST'
env = {e['name']: e.get('value') for e in pod('backend')['spec']['containers'][0]['env']}
check(env.get('ACCOUNTING_EXPORT_MAX_ROWS') == '100000000', 'export row override')
check(env.get('ACCOUNTING_EXPORT_SELECTION_TIMEOUT_SECONDS') == '3600', 'export timeout override')
for name, value in [('DATABASE_MAX_POOL_SIZE', '20'), ('DATABASE_CONNECTION_TIMEOUT_SECONDS', '45'), ('DATABASE_COMMAND_TIMEOUT_SECONDS', '30'), ('DATABASE_TEMP_FILE_LIMIT_MB', '8192')]:
    check(env.get(name) == value, f"{name} override")
db = find('StatefulSet', 'cda-database')['spec']['template']['spec']
db_container = db['containers'][0]
db_env = {e['name']: e.get('value') for e in db_container['env']}
check(db_env.get('POSTGRES_SHARED_BUFFERS') == '4GB', 'sharedBuffers override')
check(db_env.get('POSTGRES_EFFECTIVE_CACHE_SIZE') == '12GB', 'effectiveCacheSize override')
check(db_env.get('POSTGRES_WORK_MEM') == '64MB', 'workMem override')
check(db_env.get('POSTGRES_MAINTENANCE_WORK_MEM') == '64kB', 'maintenanceWorkMem 64kB floor override')
check(db_container.get('args') == ['postgres', '-c', 'random_page_cost=1.1'], 'extraArgs override')
dshm = [v for v in db['volumes'] if v['name'] == 'dshm'][0]
check(dshm['emptyDir']['sizeLimit'] == '4Gi', 'dshm sizeLimit override')
PYTEST
  for setting in maxRows=0 maxRows=100000001 maxRows=bad selectionTimeoutSeconds=0 selectionTimeoutSeconds=3601 selectionTimeoutSeconds=1.5; do
    expect_render_failure export-invalid "${setting%%=*}" "$chart" --set "backend.accountingExport.$setting"
  done
  for setting in maxPoolSize=0 maxPoolSize=1001 maxPoolSize=bad connectionTimeoutSeconds=0 connectionTimeoutSeconds=301 commandTimeoutSeconds=0 commandTimeoutSeconds=3601 tempFileLimitMb=0 tempFileLimitMb=-1 tempFileLimitMb=2097152 tempFileLimitMb=bad; do
    expect_render_failure database-invalid "${setting%%=*}" "$chart" --set "backend.performance.database.$setting"
  done
  for setting in \
    sharedBuffers=512M \
    sharedBuffers=64kB \
    sharedBuffers=9TB \
    effectiveCacheSize=bad \
    effectiveCacheSize=4kB \
    workMem=32kB \
    workMem=3TB \
    maintenanceWorkMem=32kB \
    maxWalSize=16MB \
    checkpointTimeout=15m \
    checkpointTimeout=10s \
    checkpointTimeout=2d \
    maxConnections=5 \
    maxConnections=300000; do
    expect_render_failure postgres-invalid "${setting%%=*}" "$chart" --set "database.postgresql.$setting"
  done
  expect_render_failure shm-invalid shmSize "$chart" --set database.shmSize=bad
  for limit in 0.9 1; do
    # A values file keeps the ratio numeric; Helm --set treats decimal values as strings.
    printf 'backend:\n  performance:\n    readModel:\n      databaseVolumeUsageLimit: %s\n' "$limit" >"$scratch/volume-limit.yaml"
    render "$manifest" "$chart" --values "$scratch/volume-limit.yaml"
    assert_render "$manifest" "volume-limit-override-$limit" <<'PYTEST'
env = {e['name']: e.get('value') for e in pod('backend')['spec']['containers'][0]['env']}
check(float(env['DATABASE_VOLUME_USAGE_LIMIT']) == float(label.rsplit('-', 1)[1]), 'database volume usage override')
PYTEST
  done
  for limit in 0 -0.1 1.01 '"bad"' '"NaN"'; do
    printf 'backend:\n  performance:\n    readModel:\n      databaseVolumeUsageLimit: %s\n' "$limit" >"$scratch/volume-limit.yaml"
    expect_render_failure volume-limit-invalid databaseVolumeUsageLimit "$chart" --values "$scratch/volume-limit.yaml"
  done
  printf 'backend:\n  performance:\n    readModel:\n      databaseVolumeUsageLimit: .inf\n' >"$scratch/volume-limit.yaml"
  expect_render_failure volume-limit-nonfinite 'unsupported value' "$chart" --values "$scratch/volume-limit.yaml"
}

default_render_contracts() {
  local manifest="$scratch/default.yaml"
  render "$manifest" "$chart"
  assert_render "$manifest" default <<'PY'
kek = find("Secret", "cda-installation-kek")
canary = find("Secret", "cda-installation-canary")
accounting = find("Secret", "cda-accounting-token-encryption")
check(kek is not None, "KEK Secret is not rendered")
check(canary is not None, "canary Secret is not rendered")
check(accounting is not None, "accounting Secret is not rendered")
check(accounting.get("immutable") is True, "generated accounting Secret must be immutable")
secret_value(accounting, "accounting-token-encryption-key")
check(kek["metadata"].get("annotations", {}).get("helm.sh/resource-policy") == "keep",
      "KEK Secret is not kept across uninstall")
check("helm.sh/resource-policy" not in (canary["metadata"].get("annotations") or {}),
      "canary Secret must be deleted on uninstall so a reinstall rotates it")
check(list(kek["data"]) == ["installation-kek"], "KEK Secret keys")
check(kek.get("immutable") is True, "the generated KEK Secret must be immutable so no apply can replace its value")
check("immutable" not in canary, "the canary Secret must stay replaceable")
check(list(canary["data"]) == ["installation-canary-capability"], "canary Secret keys")
check(secret_value(kek, "installation-kek") != secret_value(canary, "installation-canary-capability"),
      "KEK and canary must be independent values")

backend = pod("backend")
spec = backend["spec"]
import hashlib
def digest(secret, key):
    return hashlib.sha256(base64.b64decode(secret["data"][key])).hexdigest()
annotations = backend["metadata"]["annotations"]
check(annotations.get("checksum/installation-kek") == digest(kek, "installation-kek"),
      "backend pod template must change when the KEK value changes")
check(annotations.get("checksum/installation-canary") == digest(canary, "installation-canary-capability"),
      "backend pod template must change when the canary value changes")
check(pod("frontend")["metadata"]["annotations"].get("checksum/installation-canary") ==
      digest(canary, "installation-canary-capability"), "frontend pod template must change with the canary value")
check("checksum/installation-kek" not in pod("frontend")["metadata"]["annotations"], "frontend must not depend on the KEK")
check(backend["metadata"]["annotations"].get("noves.fi/installation-kek-secret") == "cda-installation-kek",
      "backend pod template does not record the KEK Secret it depends on")
inits = {c["name"]: c for c in spec["initContainers"]}
check("installation-secrets" in inits, "backend has no installation-secrets init container")
init = inits["installation-secrets"]
main = [c for c in spec["containers"] if c["name"] == "backend"][0]
check(init["image"] == main["image"], "backend init container must use the backend image")
check(init["securityContext"] == main["securityContext"], "backend init container must run as the backend user")
check(init["securityContext"]["runAsUser"] == 1654, "backend runtime uid")
volumes = {v["name"]: v for v in spec["volumes"]}
sources = volumes["installation-secret-sources"]["projected"]
check(sources["defaultMode"] == 0o444, "backend projected Secret mode must not depend on fsGroup")
projected = {s["secret"]["name"]: s["secret"]["items"] for s in sources["sources"]}
check(projected == {
    "cda-installation-kek": [{"key": "installation-kek", "path": "kek"}],
    "cda-installation-canary": [{"key": "installation-canary-capability", "path": "canary-capability"}],
}, f"backend projection {projected}")
check(volumes["installation-secrets"]["emptyDir"]["medium"] == "Memory", "backend copies must stay in memory")
init_mounts = {m["name"]: m for m in init["volumeMounts"]}
check(init_mounts["installation-secret-sources"]["readOnly"] is True, "init source mount must be read-only")
check(not init_mounts["installation-secrets"].get("readOnly", False), "init target mount must be writable")
main_mounts = {m["name"]: m for m in main["volumeMounts"]}
check("installation-secret-sources" not in main_mounts, "backend main container must not mount the projected Secret")
check(main_mounts["installation-secrets"] == {"name": "installation-secrets", "mountPath": "/installation-secrets",
                                              "readOnly": True}, "backend main mount")
env = {e["name"]: e.get("value") for e in main["env"]}
check(env.get("INSTALLATION_KEK_FILE") == "/installation-secrets/kek", "backend INSTALLATION_KEK_FILE")
check(env.get("INSTALLATION_CANARY_CAPABILITY_FILE") == "/installation-secrets/canary-capability",
      "backend INSTALLATION_CANARY_CAPABILITY_FILE")
script = init["command"][-1]
for needle in ("for name in kek canary-capability; do", 'source="/installation-secret-sources/$name"',
               'target="/installation-secrets/$name"', "chmod 0600", "stat -c '%u %a'", "[A-Za-z0-9+/]{43}="):
    check(needle in script, f"backend copy script lacks {needle}")

frontend = pod("frontend")
fspec = frontend["spec"]
finits = {c["name"]: c for c in fspec["initContainers"]}
check(list(finits) == ["installation-secrets"], "frontend init containers")
finit = finits["installation-secrets"]
fmain = [c for c in fspec["containers"] if c["name"] == "frontend"][0]
check(finit["image"] == fmain["image"], "frontend init container must use the frontend image")
check(finit["securityContext"] == fmain["securityContext"], "frontend init container must run as the frontend user")
check(finit["securityContext"]["runAsUser"] == 1000, "frontend runtime uid")
fvolumes = {v["name"]: v for v in fspec["volumes"]}
fsources = fvolumes["installation-secret-sources"]["projected"]
check(fsources["defaultMode"] == 0o444, "frontend projected Secret mode")
check([s["secret"]["name"] for s in fsources["sources"]] == ["cda-installation-canary"],
      "frontend must receive only the canary Secret")
check("cda-installation-kek" not in yaml.safe_dump(frontend), "frontend pod references the KEK Secret")
check("/installation-secrets/kek" not in yaml.safe_dump(frontend), "frontend pod references the KEK path")
fenv = {e["name"]: e.get("value") for e in fmain.get("env", [])}
check(fenv == {"INSTALLATION_CANARY_CAPABILITY_FILE": "/installation-secrets/canary-capability"}, f"frontend env {fenv}")
check("INSTALLATION_KEK_FILE" not in yaml.safe_dump(frontend), "frontend must not name the KEK variable")
fmain_mounts = {m["name"]: m for m in fmain["volumeMounts"]}
check(fmain_mounts == {"installation-secrets": {"name": "installation-secrets", "mountPath": "/installation-secrets",
                                               "readOnly": True}}, f"frontend main mounts {fmain_mounts}")
check("for name in canary-capability; do" in finit["command"][-1] and "kek" not in finit["command"][-1],
      "frontend copy script must copy only the canary")
PY
}

existing_secret_contracts() {
  local manifest="$scratch/existing.yaml"
  render "$manifest" "$chart" \
    --set installation.kek.existingSecret=operator-kek \
    --set installation.kek.key=kek-value \
    --set installation.canary.existingSecret=operator-canary \
    --set installation.canary.key=canary-value
  assert_render "$manifest" existing-secret <<'PY'
check(find("Secret", "cda-installation-kek") is None, "KEK Secret rendered despite existingSecret")
check(find("Secret", "cda-installation-canary") is None, "canary Secret rendered despite existingSecret")
backend = pod("backend")
check(not any(k.startswith("checksum/installation-") for k in backend["metadata"]["annotations"]),
      "operator-managed values cannot be checksummed by the chart")
check(backend["metadata"]["annotations"]["noves.fi/installation-kek-secret"] == "operator-kek", "KEK marker")
sources = {v["name"]: v for v in backend["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check({s["secret"]["name"]: s["secret"]["items"] for s in sources} == {
    "operator-kek": [{"key": "kek-value", "path": "kek"}],
    "operator-canary": [{"key": "canary-value", "path": "canary-capability"}],
}, "backend projection with existingSecret")
check(all(s["secret"].get("optional") is not True for s in sources), "operator Secrets must not be optional")
fsources = {v["name"]: v for v in pod("frontend")["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check([(s["secret"]["name"], s["secret"]["items"]) for s in fsources] ==
      [("operator-canary", [{"key": "canary-value", "path": "canary-capability"}])], "frontend projection")
PY

  render "$manifest" "$chart" --set installation.kek.existingSecret=operator-kek
  assert_render "$manifest" existing-kek-only <<'PY'
check(find("Secret", "cda-installation-kek") is None, "KEK Secret rendered despite existingSecret")
check(find("Secret", "cda-installation-canary") is not None, "canary Secret must still be generated")
PY
}

replica_and_schema_contracts() {
  local manifest="$scratch/replicas.yaml"
  render "$manifest" "$chart" --set frontend.replicaCount=3
  assert_render "$manifest" multi-replica <<'PY'
check(pod("frontend") and find("Deployment", "cda-frontend")["spec"]["replicas"] == 3, "frontend replicas")
check(len([d for d in docs if d.get("kind") == "Secret" and "installation-canary" in d["metadata"]["name"]]) == 1,
      "every frontend replica must share one canary Secret")
PY
  expect_render_failure shared-secret-key 'must not share' "$chart" \
    --set installation.kek.existingSecret=shared --set installation.kek.key=value \
    --set installation.canary.existingSecret=shared --set installation.canary.key=value
  expect_render_failure kek-names-canary-secret 'must not share' "$chart" \
    --set installation.kek.existingSecret=cda-installation-canary --set installation.kek.key=installation-canary-capability
  expect_render_failure canary-names-kek-secret 'must not share' "$chart" \
    --set installation.canary.existingSecret=cda-installation-kek --set installation.canary.key=installation-kek
  expect_render_failure kek-aliases-generated-canary 'must not share' "$chart" \
    --set installation.kek.existingSecret=cda-installation-canary
  expect_render_failure canary-aliases-generated-kek 'must not share' "$chart" \
    --set installation.canary.existingSecret=cda-installation-kek
  render "$scratch/distinct-keys.yaml" "$chart" \
    --set installation.kek.existingSecret=shared --set installation.canary.existingSecret=shared
  # Canonical generated names stay reserved to their role across transitions: once the KEK moves to an
  # operator Secret, the retained generated KEK Secret must not become the canary source.
  expect_render_failure canary-references-retained-kek 'reserves' "$chart" \
    --set installation.kek.existingSecret=operator-kek \
    --set installation.canary.existingSecret=cda-installation-kek --set installation.canary.key=installation-kek
  expect_render_failure canary-references-retained-kek-other-key 'reserves' "$chart" \
    --set installation.kek.existingSecret=operator-kek \
    --set installation.canary.existingSecret=cda-installation-kek --set installation.canary.key=other
  expect_render_failure kek-references-generated-canary 'reserves' "$chart" \
    --set installation.canary.existingSecret=operator-canary \
    --set installation.kek.existingSecret=cda-installation-canary --set installation.kek.key=installation-canary-capability
  # Naming a role's own generated Secret would drop it from the release, and Helm would delete it.
  expect_render_failure kek-own-generated-name 'own generated Secret' "$chart" \
    --set installation.kek.existingSecret=cda-installation-kek
  expect_render_failure canary-own-generated-name 'own generated Secret' "$chart" \
    --set installation.canary.existingSecret=cda-installation-canary
  # Secret names and keys must be Kubernetes names: a comment, whitespace or newline must not let a
  # value parse as another Secret.
  local field bad
  for field in installation.kek.existingSecret installation.canary.existingSecret installation.kek.key installation.canary.key; do
    local bad_values=('cda-installation-kek #' 'cda-installation-kek # x' ' operator' 'operator ' 'a b' 'a/b' 'a:b')
    [[ "$field" == *existingSecret ]] && bad_values+=('Upper' 'a_b' '-a')
    for bad in "${bad_values[@]}"; do
      expect_render_failure "invalid-$field" "/${field//.//}" "$chart" --set-string "$field=$bad"
    done
  done
  cat >"$scratch/newline-values.yaml" <<'YAML'
installation:
  canary:
    existingSecret: "cda-installation-kek\nother"
    key: installation-kek
YAML
  expect_render_failure invalid-newline-name '/installation/canary/existingSecret' "$chart" --values "$scratch/newline-values.yaml"
  cat >"$scratch/newline-key.yaml" <<'YAML'
installation:
  kek:
    key: "installation-kek\nother"
YAML
  expect_render_failure invalid-newline-key '/installation/kek/key' "$chart" --values "$scratch/newline-key.yaml"
  # Each dot-separated label of a Secret name is at most 63 characters.
  local label63 label64
  label63="$(printf 'a%.0s' $(seq 1 63))"
  label64="${label63}a"
  render "$scratch/label63.yaml" "$chart" --set-string "installation.kek.existingSecret=$label63"
  render "$scratch/label63-dotted.yaml" "$chart" --set-string "installation.kek.existingSecret=$label63.$label63"
  expect_render_failure label64 '/installation/kek/existingSecret' "$chart" \
    --set-string "installation.kek.existingSecret=$label64"
  expect_render_failure label64-dotted '/installation/canary/existingSecret' "$chart" \
    --set-string "installation.canary.existingSecret=$label63.$label64"
  expect_render_failure label64-without-schema 'must be a Kubernetes Secret name' "$chart" \
    --skip-schema-validation --set-string "installation.canary.existingSecret=ok.$label64"
  render "$scratch/label63-without-schema.yaml" "$chart" \
    --skip-schema-validation --set-string "installation.canary.existingSecret=ok.$label63"

  # The template validation holds on its own, without the schema.
  expect_render_failure invalid-name-without-schema 'must be a Kubernetes Secret name' "$chart" \
    --skip-schema-validation --set-string 'installation.canary.existingSecret=cda-installation-kek #'
  expect_render_failure invalid-key-without-schema 'must be a Kubernetes Secret key' "$chart" \
    --skip-schema-validation --set-string 'installation.kek.key=a b'
  # 4.1.3 values without a numeric fsGroup still render, because the source projection is 0444.
  render "$scratch/no-fsgroup.yaml" "$chart" --set backend.podSecurityContext.fsGroup=null
  # The installation file variables are fixed: extraEnv cannot point the backend at another file.
  expect_render_failure extra-env-kek 'backend.extraEnv must not set INSTALLATION_KEK_FILE' "$chart" \
    --set 'backend.extraEnv[0].name=INSTALLATION_KEK_FILE' \
    --set 'backend.extraEnv[0].value=/installation-secrets/canary-capability'
  expect_render_failure extra-env-canary 'backend.extraEnv must not set INSTALLATION_CANARY_CAPABILITY_FILE' "$chart" \
    --set 'backend.extraEnv[0].name=OTHER' --set 'backend.extraEnv[0].value=x' \
    --set 'backend.extraEnv[1].name=INSTALLATION_CANARY_CAPABILITY_FILE' \
    --set 'backend.extraEnv[1].value=/installation-secrets/kek'
  render "$scratch/extra-env.yaml" "$chart" --set 'backend.extraEnv[0].name=OTHER' --set 'backend.extraEnv[0].value=x'
  local reserved
  for reserved in noves.fi/installation-kek-secret checksum/installation-kek checksum/installation-canary; do
    expect_render_failure "reserved-$reserved" 'the chart reserves it' "$chart" \
      --set-string "podAnnotations.$(printf '%s' "$reserved" | sed 's/[.]/\\./g')=x"
  done
  expect_render_failure backend-replicas '/backend/replicaCount' "$chart" --set backend.replicaCount=2
  expect_render_failure schema-unknown 'installation' "$chart" --set installation.kek.extra=1
  expect_render_failure schema-empty-key 'installation' "$chart" --set installation.kek.key=
  expect_render_failure schema-empty-canary-key 'installation' "$chart" --set installation.canary.key=
  local resolved_chart
  online_chart "$chart"
  helm lint "$resolved_chart" --values "$values" >"$scratch/lint.out" 2>&1 || { cat "$scratch/lint.out" >&2; fail "helm lint"; }
}

# Generated installation Secret names are single DNS labels: at most 63 characters for every release
# name Helm accepts and every fullname the 4.1.3 objects fit, stable across renders, distinct per role,
# and used identically by the Secrets, the projections, the marker and the reserved-name validation.
long_name_contracts() {
  local resolved_chart online_chart
  online_chart "$chart"
  online_chart="$resolved_chart"
  local release44 fullname54 fullname63 manifest="$scratch/long.yaml" names
  release44="$(printf 'r%.0s' $(seq 1 44))"
  fullname54="$(printf 'f%.0s' $(seq 1 54))"
  fullname63="$(printf 'g%.0s' $(seq 1 63))"
  check_long_render() {
    local label="$1" expected_base="$2"
    EXPECTED_BASE="$expected_base" assert_render "$manifest" "$label" <<'PY'
secrets = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "Secret"}
kek = [n for n, d in secrets.items() if "installation-kek" in d.get("data", {})]
canary = [n for n, d in secrets.items() if "installation-canary-capability" in d.get("data", {})]
check(len(kek) == 1 and len(canary) == 1, f"installation Secrets {list(secrets)}")
kek, canary = kek[0], canary[0]
for name in (kek, canary):
    check(len(name) <= 63, f"{name} is {len(name)} characters")
check(kek.endswith("-installation-kek") and canary.endswith("-installation-canary"), "role suffixes kept")
check(kek != canary, "distinct names")
base = os.environ["EXPECTED_BASE"]
import re
for name, suffix in ((kek, "installation-kek"), (canary, "installation-canary")):
    if len(base) + 1 + len(suffix) <= 63:
        check(name == f"{base}-{suffix}", f"{name}: a name that fits is not shortened")
    else:
        kept = re.sub(r"[-.]+$", "", base[:63 - len(suffix) - 10])
        check(re.fullmatch(re.escape(kept) + r"-[0-9a-f]{8}-" + re.escape(suffix), name) is not None and kept,
              f"{name}: a shortened name keeps the fullname prefix {kept!r} and an 8-character hash")
deployments = {d["metadata"]["name"].rsplit("-", 1)[1]: d for d in docs if d.get("kind") == "Deployment"}
backend = deployments["backend"]["spec"]["template"]
check(backend["metadata"]["annotations"]["noves.fi/installation-kek-secret"] == kek, "marker uses the generated name")
sources = {v["name"]: v for v in backend["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check([s["secret"]["name"] for s in sources] == [kek, canary], "backend projection uses the generated names")
fsources = {v["name"]: v for v in deployments["frontend"]["spec"]["template"]["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check([s["secret"]["name"] for s in fsources] == [canary], "frontend projection uses the generated name")
print(kek, canary)
PY
  }
  helm template "$release44" "$online_chart" --namespace cda-test --values "$values" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting >"$manifest"
  names="$(check_long_render release-44 "$release44")"
  helm template "$release44" "$online_chart" --namespace cda-test --values "$values" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting >"$manifest"
  [[ "$(check_long_render release-44-again "$release44")" == "$names" ]] || fail "[long-names] generated names are not stable"
  # The reserved-name rules see the same shortened names.
  if helm template "$release44" "$online_chart" --namespace cda-test --values "$values" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting \
    --set installation.kek.existingSecret=operator-kek \
    --set "installation.canary.existingSecret=${names%% *}" >"$scratch/long-reserved.out" 2>&1; then
    fail "[long-names] the canary could name the shortened generated KEK Secret"
  fi
  grep -Fq 'reserves that Secret for the installation KEK' "$scratch/long-reserved.out" || { cat "$scratch/long-reserved.out" >&2; fail "[long-names] reserved-name message"; }
  if helm template "$release44" "$online_chart" --namespace cda-test --values "$values" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting \
    --set "installation.kek.existingSecret=${names%% *}" >"$scratch/long-own.out" 2>&1; then
    fail "[long-names] the KEK could name its own shortened generated Secret"
  fi
  grep -Fq 'own generated Secret' "$scratch/long-own.out" || fail "[long-names] own-name message"

  # The truncation point falls on a hyphen, which is trimmed before the hash.
  local hyphen_at_cut
  hyphen_at_cut="$(printf 'a%.0s' $(seq 1 33))-$(printf 'b%.0s' $(seq 1 29))"
  for fullname in "$fullname54" "$fullname63" "$hyphen_at_cut"; do
    helm template cda "$online_chart" --namespace cda-test --values "$values" \
      --set accounting.tokenEncryption.existingSecret=operator-accounting \
      --set "fullnameOverride=$fullname" >"$manifest"
    check_long_render "fullname-${#fullname}" "$fullname" >/dev/null
  done
  # Two fullnames sharing a long prefix still get different shortened names.
  helm template cda "$online_chart" --namespace cda-test --values "$values" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting --set "fullnameOverride=${fullname63%?}x" >"$manifest"
  [[ "$(check_long_render fullname-63-other "${fullname63%?}x")" != "$(
    helm template cda "$online_chart" --namespace cda-test --values "$values" \
      --set accounting.tokenEncryption.existingSecret=operator-accounting --set "fullnameOverride=$fullname63" >"$manifest"
    check_long_render fullname-63-again "$fullname63")" ]] || fail "[long-names] shortened names collide"
}

# helm upgrade --reuse-values from 4.1.3 hands the templates the 4.1.3 release values, which have no
# installation block, instead of this chart's values.yaml. A chart copy whose values.yaml is 4.1.3's
# reproduces exactly that, and must render the same installation wiring as the defaults. A partial
# block falls back field by field.
reuse_values_contracts() {
  local reuse="$scratch/reuse/noves-canton-data-app"
  rm -rf "$scratch/reuse"
  mkdir -p "$scratch/reuse"
  cp -R "$chart" "$reuse"
  git -C "$root" cat-file -e v4.1.3^{commit} 2>/dev/null || git -C "$root" fetch origin tag v4.1.3
  git -C "$root" show v4.1.3:chart/noves-canton-data-app/values.yaml >"$reuse/values.yaml" ||
    fail "[reuse-values] could not read the 4.1.3 values.yaml"
  ! grep -q '^installation:' "$reuse/values.yaml" || fail "[reuse-values] the 4.1.3 values unexpectedly have an installation block"
  render "$scratch/reuse-default.yaml" "$chart"
  render "$scratch/reuse-413.yaml" "$reuse"
  cat >"$scratch/partial-values.yaml" <<'YAML'
installation:
  kek:
    existingSecret: ""
YAML
  render "$scratch/reuse-partial.yaml" "$chart" --values "$scratch/partial-values.yaml"
  render "$scratch/reuse-partial-413.yaml" "$reuse" --values "$scratch/partial-values.yaml"
  python3 - "$scratch/reuse-default.yaml" "$scratch/reuse-413.yaml" "$scratch/reuse-partial.yaml" "$scratch/reuse-partial-413.yaml" <<'PY'
import sys, yaml
def shape(path):
    docs = [d for d in yaml.safe_load_all(open(path)) if d]
    out = []
    for d in docs:
        if d["kind"] == "Secret":
            out.append(("Secret", d["metadata"]["name"], sorted(d["data"]), d.get("immutable")))
        elif d["kind"] == "Deployment":
            spec = d["spec"]["template"]["spec"]
            ann = d["spec"]["template"]["metadata"]["annotations"]
            out.append(("Deployment", d["metadata"]["name"],
                        sorted(k for k in ann if "installation" in k),
                        ann.get("noves.fi/installation-kek-secret"),
                        [v for v in spec["volumes"] if v["name"].startswith("installation")],
                        [c["name"] for c in spec["initContainers"]],
                        [e for c in spec["containers"] for e in c.get("env", [])]))
    return sorted(out, key=repr)
reference = shape(sys.argv[1])
if not any(s[0] == "Secret" and s[1] == "cda-installation-kek" for s in reference):
    raise SystemExit("FAIL [reuse-values]: reference render has no KEK Secret")
for path in sys.argv[2:]:
    if shape(path) != reference:
        raise SystemExit(f"FAIL [reuse-values]: {path} differs from the default installation wiring")
PY
}

# A future bundle must take its new digest pins after removing old image overrides, even when every
# other deployed value is carried forward from the real released chart.
future_digest_upgrade_contracts() {
  local future="$scratch/future/noves-canton-data-app"
  mkdir -p "$scratch/future"
  cp -R "$chart" "$future"
  git -C "$root" show v4.1.3:chart/noves-canton-data-app/values.yaml >"$scratch/released-values.yaml"
  python3 - "$future/values.yaml" "$scratch/released-values.yaml" "$scratch/upgrade-overrides.yaml" <<'PY'
import pathlib, sys, yaml
path = pathlib.Path(sys.argv[1])
future = yaml.safe_load(path.read_text())
old = yaml.safe_load(pathlib.Path(sys.argv[2]).read_text())
for component, byte in [('backend', 'a'), ('frontend', 'b'), ('database', 'c')]:
    future[component]['image']['tag'] = '4.1.4'
    future[component]['image']['digest'] = 'sha256:' + byte * 64
    del old[component]['image']
path.write_text(yaml.safe_dump(future))
pathlib.Path(sys.argv[3]).write_text(yaml.safe_dump(old))
PY
  render "$scratch/future.yaml" "$future" --values "$scratch/upgrade-overrides.yaml" --values "$values"
  assert_render "$scratch/future.yaml" future-digest-upgrade <<'PY'
for component, byte in [('backend', 'a'), ('frontend', 'b'), ('database', 'c')]:
    spec = (find('StatefulSet', 'cda-database') if component == 'database' else find('Deployment', 'cda-' + component))['spec']['template']['spec']
    images = [c['image'] for c in spec['containers'] if c['name'] == component]
    check(len(images) == 1 and images[0].endswith(':4.1.4@sha256:' + byte * 64), component + ' kept its old image')
    if component != 'database':
        check(next(c['image'] for c in spec['initContainers'] if c['name'] == 'installation-secrets') == images[0], component + ' init differs from runtime')
PY
}

# Builds a chart copy whose lookups read the fake cluster state in lookup-state.yaml (keyed
# "<Kind>/<name>") instead of a live API server. Each substitution is counted, and no other lookup may
# remain anywhere in the templates, so a template change that renames or adds a lookup makes the harness
# fail instead of silently testing nothing.
lookup_harness() {
  local source="${1:-$chart}" harness
  harness="$(mktemp -d "$scratch/harness.XXXXXX")/noves-canton-data-app"
  cp -R "$source" "$harness"
  # helm template never renders NOTES.txt, so the KEK notice it includes is rendered through this file.
  cat >"$harness/templates/notice-under-test.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: notice-under-test
data:
  notice: {{ include "cda.installationKekNotice" . | quote }}
YAML
  python3 - "$harness" <<'PY'
import pathlib, re, sys
harness = pathlib.Path(sys.argv[1])
replacements = {
    'lookup "v1" "Secret" .Release.Namespace $kekName':
        '(index (.Files.Get "lookup-state.yaml" | fromYaml) (printf "Secret/%s" $kekName) | default dict)',
    'lookup "v1" "Secret" .Release.Namespace $canaryName':
        '(index (.Files.Get "lookup-state.yaml" | fromYaml) (printf "Secret/%s" $canaryName) | default dict)',
    'lookup "v1" "Secret" .Release.Namespace $accountingName':
        '(index (.Files.Get "lookup-state.yaml" | fromYaml) (printf "Secret/%s" $accountingName) | default dict)',
    # The probe: a namespaced list of Secrets. The state holds the whole response object under
    # "SecretList", so a test decides what the API answered, and an absent entry is the empty map an
    # offline lookup returns.
    'lookup "v1" "Secret" .Release.Namespace ""':
        '(index (.Files.Get "lookup-state.yaml" | fromYaml) "SecretList" | default dict)',
    'lookup "apps/v1" "Deployment" .Release.Namespace $backendName':
        '(index (.Files.Get "lookup-state.yaml" | fromYaml) (printf "Deployment/%s" $backendName) | default dict)',
}
counts = {key: 0 for key in replacements}
path = harness / "templates" / "_helpers.tpl"
text = path.read_text()
for old, new in replacements.items():
    counts[old] += text.count(old)
    text = text.replace(old, new)
path.write_text(text)
expected = {key: 1 for key in replacements}
if counts != expected:
    raise SystemExit(f"FAIL [lookup-harness]: substitutions {counts}, expected {expected}")
# A lookup call is the function followed by its quoted apiVersion; comments only mention the word.
remaining = [str(file.relative_to(harness)) for file in sorted((harness / "templates").rglob("*"))
             if file.is_file() and re.search(r'\blookup\s+"', file.read_text())]
if remaining:
    raise SystemExit(f"FAIL [lookup-harness]: lookups the harness does not substitute remain in {remaining}")
PY
  [[ $? -eq 0 ]] || exit 1
  printf '%s\n' "$harness"
}

# What the API server answers a namespaced Secret list with when the namespace holds no Secret, or does
# not exist yet: a valid response object whose items are empty. The probe must call this readable.
empty_secret_list='SecretList: {apiVersion: v1, kind: SecretList, metadata: {resourceVersion: "1"}, items: []}'
# What a lookup without cluster access answers the same list with: an empty map.
offline_secret_list='SecretList: {}'

# Arguments: harness directory, cluster state, and "unreadable" when the Secret list probe gets the
# empty map of an offline lookup (the default is the valid, empty SecretList of a readable cluster).
write_lookup_state() {
  if [[ "${3:-readable}" == readable ]]; then
    printf '%s\n' "$empty_secret_list" >"$1/lookup-state.yaml"
  else
    printf '%s\n' "$offline_secret_list" >"$1/lookup-state.yaml"
  fi
  [[ "$2" == '{}' ]] || printf '%s\n' "$2" >>"$1/lookup-state.yaml"
}

# Writes the live state the next upgrade finds once a render has been applied: every Secret exactly as
# rendered (data and the immutable field included) and the backend pod template annotations.
# Arguments: rendered manifest, state file.
state_from_render() {
  STATE_OUT="$2" assert_render "$1" state-from-render <<'PY'
import json
lines = [f"Secret/{d['metadata']['name']}: {json.dumps(d)}" for d in docs if d.get("kind") == "Secret"]
annotations = pod("backend")["metadata"]["annotations"]
lines.append("Deployment/cda-backend: " + json.dumps({"spec": {"template": {"metadata": {"annotations": annotations}}}}))
with open(os.environ["STATE_OUT"], "w") as handle:
    handle.write("\n".join(lines) + "\n")
PY
}

readable_harness() {
  local harness
  harness="$(lookup_harness "$1")" || return 1
  write_lookup_state "$harness" '{}'
  printf '%s\n' "$harness"
}

# Ties the lost-KEK render contract above to the operator procedure: the Helm guide must delete the
# failed backend Deployment and recreate it through Helm or Argo CD, and neither it nor the release
# notes may show a scale command, which would leave the stale KEK checksum in place.
lost_kek_doc_contract() {
  python3 - "$root/docs/helm.md" "$root/docs/release-notes-helm-secret-safety.md" <<'PY'
import pathlib, re, sys

guide, notes = (pathlib.Path(path).read_text() for path in sys.argv[1:3])
match = re.search(r"^### Recover when the original KEK is lost\n(.*?)^### ", guide, flags=re.S | re.M)
if not match:
    raise SystemExit("FAIL [lost-kek-doc]: the Helm guide has no lost-KEK section")
section = match.group(1)
commands = "\n".join(re.findall(r"^[ \t]*```bash\n(.*?)^[ \t]*```", section, flags=re.S | re.M))

def check(condition, message):
    if not condition:
        raise SystemExit(f"FAIL [lost-kek-doc]: {message}")

delete = commands.find('delete deployment "$FULLNAME-backend"')
row = commands.find("DELETE FROM installation_credentials")
check(delete != -1, "the procedure must delete the failed backend Deployment")
check(row != -1, "the procedure must remove the credential row")
check(delete < row, "the Deployment is deleted before the credential row is removed")
check("--replicas" not in section and not re.search(r"\bscale\s+\S*deployment", section),
      "the procedure must not scale the backend: scaling keeps the stale KEK checksum")
check("--replicas" not in notes and not re.search(r"\bscale\s+\S*deployment", notes),
      "the release notes must not show a scale-based recovery")
check(re.search(r"helm upgrade.{0,80}Argo CD|Argo CD.{0,80}helm upgrade", section[section.find("DELETE FROM"):], flags=re.S),
      "the backend must be recreated through helm upgrade or an Argo CD sync")
PY
}

lookup_contracts() {
  local harness manifest="$scratch/lookup.yaml"
  local kek_b64 canary_b64 accounting_b64 field
  local -a settings=(installation.kek.existingSecret installation.canary.existingSecret accounting.tokenEncryption.existingSecret)
  harness="$(lookup_harness)" || fail "lookup harness could not be built"
  # Base64 of the 44-byte text values the Secret data would hold.
  kek_b64="$(printf '%s' 'S0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0U=' | base64 | tr -d '\n')"
  canary_b64="$(printf '%s' 'Q0FOQVJZQ0FOQVJZQ0FOQVJZQ0FOQVJZQ0FOQVJZQ0E=' | base64 | tr -d '\n')"
  accounting_b64="$(printf '%s' 'QUNDT1VOVElOR0FDQ09VTlRJTkdBQ0NPVU5USU5HQUM=' | base64 | tr -d '\n')"
  local kek_state="Secret/cda-installation-kek: {data: {installation-kek: $kek_b64}}"
  local canary_state="Secret/cda-installation-canary: {data: {installation-canary-capability: $canary_b64}}"
  local accounting_state="Secret/cda-accounting-token-encryption: {data: {accounting-token-encryption-key: $accounting_b64}}"
  local marked_backend="Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek}}}}}"

  # A Secret that lookup found is reused even when the probe is unreadable: the probe only decides
  # whether a missing Secret may be generated, never whether a found one is kept.
  write_lookup_state "$harness" "$kek_state
$canary_state
$accounting_state" unreadable
  grep -Fxq "$offline_secret_list" "$harness/lookup-state.yaml" || fail "[lookup-without-probe] the state does not model an offline list"
  render "$manifest" "$harness"
  KEK_B64="$kek_b64" CANARY_B64="$canary_b64" ACCOUNTING_B64="$accounting_b64" assert_render "$manifest" lookup-without-probe <<'PY'
check(find('Secret', 'cda-installation-kek')['data'] == {'installation-kek': os.environ['KEK_B64']}, 'KEK changed without probe')
check(find('Secret', 'cda-installation-canary')['data'] == {'installation-canary-capability': os.environ['CANARY_B64']},
      'canary changed without probe')
accounting = find('Secret', 'cda-accounting-token-encryption')
check(accounting['data'] == {'accounting-token-encryption-key': os.environ['ACCOUNTING_B64']},
      'accounting key changed without probe')
check('immutable' not in accounting, 'a mutable live accounting Secret must stay mutable without the probe too')
check(find("ConfigMap", "notice-under-test")["data"]["notice"] == "", "a reused KEK must not be announced")
PY

  # The empty map of an offline list with no Secret found: one aggregate failure naming all three
  # settings, and no manifest.
  write_lookup_state "$harness" '{}' unreadable
  expect_render_failure lookup-offline-missing-all 'Refusing to generate secrets' "$harness"
  [[ "$(grep -o 'Refusing to generate secrets' "$scratch/failure.out" | wc -l | tr -d ' ')" == 1 ]] ||
    fail "[lookup-offline-missing-all] expected exactly one aggregate failure"
  for field in "${settings[@]}"; do
    grep -Fq "$field" "$scratch/failure.out" || fail "[lookup-offline-missing-all] $field is not listed"
  done
  ! grep -Eq '^(apiVersion|kind):' "$scratch/failure.out" || fail "[lookup-offline-missing-all] a failed render still emitted manifests"

  # Probe unreadable and exactly one Secret missing: the failure names that role's setting and no
  # other, and setting it is enough to render.
  local missing_role expected state
  for missing_role in kek canary accounting; do
    case "$missing_role" in
      kek) expected=installation.kek.existingSecret; state="$canary_state
$accounting_state" ;;
      canary) expected=installation.canary.existingSecret; state="$kek_state
$accounting_state" ;;
      accounting) expected=accounting.tokenEncryption.existingSecret; state="$kek_state
$canary_state" ;;
    esac
    write_lookup_state "$harness" "$state" unreadable
    expect_render_failure "lookup-offline-missing-$missing_role" 'Refusing to generate secrets' "$harness"
    for field in "${settings[@]}"; do
      if [[ "$field" == "$expected" ]]; then
        grep -Fq "$field" "$scratch/failure.out" || fail "[lookup-offline-missing-$missing_role] $field is not listed"
      else
        ! grep -Fq "$field" "$scratch/failure.out" || fail "[lookup-offline-missing-$missing_role] $field is listed but its Secret was found"
      fi
    done
    render "$manifest" "$harness" --set "$expected=operator-$missing_role"
    MISSING_ROLE="$missing_role" assert_render "$manifest" "lookup-offline-managed-$missing_role" <<'PY'
generated = {"kek": "cda-installation-kek", "canary": "cda-installation-canary", "accounting": "cda-accounting-token-encryption"}
rendered = sorted(d["metadata"]["name"] for d in docs if d.get("kind") == "Secret")
check(rendered == sorted(name for role, name in generated.items() if role != os.environ["MISSING_ROLE"]),
      f"only the Secrets found by lookup are rendered, got {rendered}")
PY
  done

  # The lost-KEK rule still wins over the aggregate failure: no existingSecret setting repairs it.
  write_lookup_state "$harness" "$canary_state
$accounting_state
$marked_backend" unreadable
  expect_render_failure lookup-lost-kek-without-probe 'already uses an installation KEK' "$harness"
  ! grep -Fq 'Refusing to generate secrets' "$scratch/failure.out" || fail "[lookup-lost-kek-without-probe] reported as a missing setting"

  # An accounting Secret without its configured key is never completed with a generated key, whether
  # the chart generated the Secret or the operator manages it, with or without the probe.
  local readable
  for readable in readable unreadable; do
    write_lookup_state "$harness" "$kek_state
$canary_state
Secret/cda-accounting-token-encryption: {data: {other-key: $accounting_b64}}" "$readable"
    expect_render_failure "lookup-accounting-missing-key-$readable" \
      'Secret cda-accounting-token-encryption exists without key accounting-token-encryption-key' "$harness"
    grep -Fq 'never regenerated' "$scratch/failure.out" || fail "[lookup-accounting-missing-key-$readable] the failure does not explain the rule"
  done
  render "$manifest" "$harness" --set accounting.tokenEncryption.key=other-key
  ACCOUNTING_B64="$accounting_b64" assert_render "$manifest" lookup-accounting-configured-key <<'PY'
check(find('Secret', 'cda-accounting-token-encryption')['data'] == {'other-key': os.environ['ACCOUNTING_B64']},
      'the configured accounting key is reused under its own name')
PY
  write_lookup_state "$harness" "$kek_state
$canary_state
Secret/cda-accounting-token-encryption: {data: {accounting-token-encryption-key: ''}}"
  expect_render_failure lookup-accounting-empty-key 'exists without key accounting-token-encryption-key' "$harness"
  write_lookup_state "$harness" "Secret/operator-accounting: {data: {wrong: $accounting_b64}}"
  expect_render_failure lookup-operator-accounting-missing-key 'Secret operator-accounting exists without key accounting-token-encryption-key' "$harness" \
    --set accounting.tokenEncryption.existingSecret=operator-accounting
  # An operator-managed accounting Secret is referenced, never rendered. Its own generated name stays
  # an accepted reference, unlike the installation Secrets' names.
  write_lookup_state "$harness" "Secret/operator-accounting: {data: {accounting-token-encryption-key: $accounting_b64}}"
  render "$manifest" "$harness" --set accounting.tokenEncryption.existingSecret=operator-accounting
  assert_render "$manifest" lookup-operator-accounting <<'PY'
check(not [d for d in docs if d.get("kind") == "Secret" and "accounting" in d["metadata"]["name"]],
      "an operator-managed accounting Secret is never rendered")
PY
  write_lookup_state "$harness" "$kek_state
$canary_state
$accounting_state" unreadable
  render "$manifest" "$harness" --set accounting.tokenEncryption.existingSecret=cda-accounting-token-encryption
  assert_render "$manifest" accounting-own-reference <<'PY'
check(find('Secret', 'cda-accounting-token-encryption') is None, 'operator-managed accounting Secret must not be rendered')
main = [c for c in pod("backend")["spec"]["containers"] if c["name"] == "backend"][0]
refs = [e["valueFrom"]["secretKeyRef"]["name"] for e in main["env"] if e["name"] == "ACCOUNTING_TOKEN_ENCRYPTION_KEY"]
check(refs == ["cda-accounting-token-encryption"], f"backend reads {refs}")
PY

  # Upgrade of a live generated accounting Secret. The data is carried over byte for byte in every
  # case, and the Secret keeps the mutability it has. Up to 4.2.7 the chart created it mutable (no
  # immutable field); an explicit false is the same state. Neither may gain the flag, or a rollback to
  # such a chart would have to unset it, which Kubernetes refuses. A Secret that is immutable stays
  # immutable, and the field is never rendered as false. Nothing in the render is random, so repeated
  # renders are identical, and so is the next upgrade against the state this render leaves behind.
  local live_immutable live_flag
  for live_immutable in absent false true; do
    live_flag=""
    [[ "$live_immutable" == absent ]] || live_flag="immutable: $live_immutable, "
    write_lookup_state "$harness" "$kek_state
$canary_state
Secret/cda-accounting-token-encryption: {metadata: {annotations: {helm.sh/resource-policy: keep}}, type: Opaque, ${live_flag}data: {accounting-token-encryption-key: $accounting_b64}}
$marked_backend"
    render "$manifest" "$harness"
    render "$scratch/lookup-again.yaml" "$harness"
    cmp "$manifest" "$scratch/lookup-again.yaml" || fail "[lookup-upgrade-accounting-$live_immutable] an upgrade render is not stable"
    ACCOUNTING_B64="$accounting_b64" LIVE_IMMUTABLE="$live_immutable" \
      assert_render "$manifest" "lookup-upgrade-accounting-$live_immutable" <<'PY'
accounting = find('Secret', 'cda-accounting-token-encryption')
check(accounting['data'] == {'accounting-token-encryption-key': os.environ['ACCOUNTING_B64']}, 'accounting data changed on upgrade')
if os.environ['LIVE_IMMUTABLE'] == 'true':
    check(accounting.get('immutable') is True, 'an immutable accounting Secret must stay immutable')
else:
    check('immutable' not in accounting,
          f"a mutable accounting Secret must be rendered without the immutable field, got {accounting.get('immutable')!r}")
check(accounting['type'] == 'Opaque', 'accounting Secret type')
check(accounting['metadata']['annotations'] == {'helm.sh/resource-policy': 'keep'}, 'accounting Secret must stay kept on uninstall')
check(find('Secret', 'cda-installation-kek').get('immutable') is True, 'the KEK Secret stays immutable')
PY
    state_from_render "$manifest" "$scratch/accounting-next-state.yaml"
    write_lookup_state "$harness" "$(cat "$scratch/accounting-next-state.yaml")"
    render "$scratch/lookup-again.yaml" "$harness"
    cmp "$manifest" "$scratch/lookup-again.yaml" ||
      fail "[lookup-upgrade-accounting-$live_immutable] the next upgrade changes the accounting Secret or the rest of the render"
  done

  # The accounting key has no lost-Secret detection: on a readable namespace a missing generated
  # Secret gets a new key even next to a live backend. Integrations then need reconnecting. A new
  # generation is immutable.
  write_lookup_state "$harness" "$kek_state
$canary_state
$marked_backend"
  render "$manifest" "$harness"
  ACCOUNTING_B64="$accounting_b64" assert_render "$manifest" lookup-accounting-regenerated <<'PY'
accounting = find('Secret', 'cda-accounting-token-encryption')
check(secret_value(accounting, 'accounting-token-encryption-key') != base64.b64decode(os.environ['ACCOUNTING_B64']), 'expected a new key')
check(accounting.get('immutable') is True, 'a newly generated accounting Secret must be immutable')
check(find("ConfigMap", "notice-under-test")["data"]["notice"] == "", "a new accounting key is not a KEK notice")
PY

  # Readability is the truthiness of the list response object, not of its items. A Secret list that
  # holds other Secrets, but none of the chart's, is a readable cluster as well.
  printf '%s\n' 'SecretList: {apiVersion: v1, kind: SecretList, metadata: {resourceVersion: "7"}, items: [{metadata: {name: unrelated}}]}' \
    >"$harness/lookup-state.yaml"
  render "$manifest" "$harness"
  assert_render "$manifest" lookup-nonempty-secret-list <<'PY'
for name in ("installation-kek", "installation-canary", "accounting-token-encryption"):
    check(find("Secret", f"cda-{name}") is not None, f"{name} is not generated next to unrelated Secrets")
PY

  # First install. The state is exactly the valid, empty SecretList the API server answers with for a
  # namespace without Secrets and for one that helm install --create-namespace has yet to create: all
  # three values are generated, independent of each other, and the new KEK is announced.
  printf '%s\n' "$empty_secret_list" >"$harness/lookup-state.yaml"
  python3 - "$harness/lookup-state.yaml" <<'PY' || fail "[lookup-first-install] the state is not a valid empty SecretList alone"
import sys, yaml
state = yaml.safe_load(open(sys.argv[1]))
response = state.pop("SecretList")
sys.exit(0 if not state and response["kind"] == "SecretList" and response["apiVersion"] == "v1"
         and "metadata" in response and response["items"] == [] else 1)
PY
  render "$manifest" "$harness"
  assert_render "$manifest" lookup-first-install <<'PY'
notice = find("ConfigMap", "notice-under-test")["data"]["notice"]
check("generated a new installation KEK" in notice, "a newly generated KEK must be announced")
for step in ("installation.kek.existingSecret",
             'kubectl --context "${KUBE_CONTEXT:?set KUBE_CONTEXT to the exact context the helm command used}" '
             '--namespace "${NAMESPACE:?set NAMESPACE to the exact namespace the helm command used (cda-test)}" '
             'delete deployment cda-backend',
             "same kubectl context and namespace as the helm command", "Recover from a KEK generated by mistake"):
    check(step in notice, f"the notice must give the complete recovery: {step}")
kek, canary, accounting = (find("Secret", f"cda-{name}") for name in
                           ("installation-kek", "installation-canary", "accounting-token-encryption"))
check(kek is not None, "first install generates the KEK")
check(canary is not None, "first install generates the canary")
check(accounting is not None, "first install generates the accounting key")
values = {secret_value(kek, "installation-kek"), secret_value(canary, "installation-canary-capability"),
          secret_value(accounting, "accounting-token-encryption-key")}
check(len(values) == 3, "the three generated values must be independent")
check(kek.get("immutable") is True and accounting.get("immutable") is True and "immutable" not in canary,
      "the KEK and the accounting key are immutable, the canary is replaceable")
PY

  # Two upgrades after that first install, each against the state the previous render left behind. The
  # accounting Secret generated immutable stays immutable with the same value, and so do the KEK and
  # the canary values; the second upgrade is byte for byte the first.
  cp "$manifest" "$scratch/fresh-install.yaml"
  state_from_render "$scratch/fresh-install.yaml" "$scratch/fresh-state.yaml"
  write_lookup_state "$harness" "$(cat "$scratch/fresh-state.yaml")"
  render "$scratch/fresh-upgrade-1.yaml" "$harness"
  state_from_render "$scratch/fresh-upgrade-1.yaml" "$scratch/fresh-state.yaml"
  write_lookup_state "$harness" "$(cat "$scratch/fresh-state.yaml")"
  render "$scratch/fresh-upgrade-2.yaml" "$harness"
  cmp "$scratch/fresh-upgrade-1.yaml" "$scratch/fresh-upgrade-2.yaml" || fail "[lookup-fresh-upgrades] the second upgrade differs from the first"
  python3 - "$scratch/fresh-install.yaml" "$scratch/fresh-upgrade-1.yaml" "$scratch/fresh-upgrade-2.yaml" <<'PY'
import sys, yaml

def secrets(path):
    docs = [d for d in yaml.safe_load_all(open(path)) if d]
    found = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "Secret"}
    notice = [d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "notice-under-test"][0]
    return found, notice["data"]["notice"]

names = ["cda-accounting-token-encryption", "cda-installation-canary", "cda-installation-kek"]
installed, _ = secrets(sys.argv[1])
if sorted(installed) != names:
    raise SystemExit(f"FAIL [lookup-fresh-upgrades]: the install rendered {sorted(installed)}")
for step, path in enumerate(sys.argv[2:], start=1):
    upgraded, notice = secrets(path)
    label = f"FAIL [lookup-fresh-upgrades]: upgrade {step}"
    if sorted(upgraded) != names:
        raise SystemExit(f"{label} rendered {sorted(upgraded)}")
    for name in names:
        if upgraded[name]["data"] != installed[name]["data"] or not upgraded[name]["data"]:
            raise SystemExit(f"{label} changed the value of {name}")
    if upgraded["cda-accounting-token-encryption"].get("immutable") is not True:
        raise SystemExit(f"{label} did not keep the generated accounting Secret immutable")
    if upgraded["cda-installation-kek"].get("immutable") is not True:
        raise SystemExit(f"{label} did not keep the KEK Secret immutable")
    if "immutable" in upgraded["cda-installation-canary"]:
        raise SystemExit(f"{label} made the canary Secret immutable")
    if notice != "":
        raise SystemExit(f"{label} announced a new KEK")
PY


  # Upgrade (or reinstall after uninstall, where the kept KEK Secret is adopted): both values reused.
  write_lookup_state "$harness" "
Secret/cda-installation-kek: {data: {installation-kek: $kek_b64}}
Secret/cda-installation-canary: {data: {installation-canary-capability: $canary_b64}}
Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek}}}}}"
  render "$manifest" "$harness"
  KEK_B64="$kek_b64" CANARY_B64="$canary_b64" assert_render "$manifest" lookup-upgrade <<'PY'
check(find("ConfigMap", "notice-under-test")["data"]["notice"] == "", "a reused KEK must not be announced")
check(find("Secret", "cda-installation-kek")["data"]["installation-kek"] == os.environ["KEK_B64"], "KEK not reused")
check(find("Secret", "cda-installation-canary")["data"]["installation-canary-capability"] == os.environ["CANARY_B64"],
      "canary not reused on upgrade")
import hashlib
for component in ("backend", "frontend"):
    check(pod(component)["metadata"]["annotations"]["checksum/installation-canary"] ==
          hashlib.sha256(base64.b64decode(os.environ["CANARY_B64"])).hexdigest(), f"{component} canary checksum on upgrade")
check(pod("backend")["metadata"]["annotations"]["checksum/installation-kek"] ==
      hashlib.sha256(base64.b64decode(os.environ["KEK_B64"])).hexdigest(), "backend KEK checksum on upgrade")
PY

  # Reinstall after uninstall: the kept KEK is adopted, the deleted canary is regenerated.
  write_lookup_state "$harness" "Secret/cda-installation-kek: {data: {installation-kek: $kek_b64}}"
  render "$manifest" "$harness"
  KEK_B64="$kek_b64" CANARY_B64="$canary_b64" assert_render "$manifest" lookup-reinstall <<'PY'
check(find("Secret", "cda-installation-kek")["data"]["installation-kek"] == os.environ["KEK_B64"], "KEK not adopted")
check(find("Secret", "cda-installation-canary")["data"]["installation-canary-capability"] != os.environ["CANARY_B64"],
      "canary must rotate on reinstall")
secret_value(find("Secret", "cda-installation-canary"), "installation-canary-capability")
PY

  # Upgrade from 4.1.3: the live backend predates the KEK, so a missing Secret is a first provision.
  write_lookup_state "$harness" "Deployment/cda-backend: {spec: {template: {metadata: {annotations: {checksum/config: abc}}}}}"
  render "$manifest" "$harness"
  assert_render "$manifest" lookup-upgrade-from-4.1.3 <<'PY'
secret_value(find("Secret", "cda-installation-kek"), "installation-kek")
PY

  # Lost Secret with a retained database: the live backend already depends on the KEK.
  write_lookup_state "$harness" "Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek}}}}}"
  expect_render_failure lookup-lost-kek 'cda-installation-kek' "$harness"
  grep -Fq 'restore' "$scratch/failure.out" || fail "[lookup-lost-kek] failure does not explain the restore"

  # A KEK Secret that lost its key is never silently replaced.
  write_lookup_state "$harness" "Secret/cda-installation-kek: {data: {other-key: $kek_b64}}"
  expect_render_failure lookup-kek-without-key 'installation-kek' "$harness"

  # A canary Secret without its key is replaced: the capability carries no stored state.
  write_lookup_state "$harness" "Secret/cda-installation-canary: {data: {other-key: $canary_b64}}"
  render "$manifest" "$harness"
  assert_render "$manifest" lookup-canary-without-key <<'PY'
secret_value(find("Secret", "cda-installation-canary"), "installation-canary-capability")
PY

  # Restored Secret: the operator re-applied the backed-up KEK; the chart reuses it.
  write_lookup_state "$harness" "
Secret/cda-installation-kek: {data: {installation-kek: $kek_b64}}
Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek}}}}}"
  render "$manifest" "$harness"
  KEK_B64="$kek_b64" assert_render "$manifest" lookup-restored <<'PY'
check(find("Secret", "cda-installation-kek")["data"]["installation-kek"] == os.environ["KEK_B64"], "restored KEK reused")
PY

  # A KEK Secret recreated with a different value than the live backend copied is refused.
  local kek_digest
  kek_digest="$(printf '%s' 'S0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0VLS0U=' | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
  write_lookup_state "$harness" "
Secret/cda-installation-kek: {data: {installation-kek: $canary_b64}}
Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek, checksum/installation-kek: $kek_digest}}}}}"
  expect_render_failure lookup-wrong-restore 'does not match' "$harness"
  write_lookup_state "$harness" "
Secret/cda-installation-kek: {data: {installation-kek: $kek_b64}}
Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek, checksum/installation-kek: $kek_digest}}}}}"
  render "$manifest" "$harness"

  # Moving to an operator-managed KEK, or between operator Secrets or keys, must keep the value.
  local live_backend="Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek, checksum/installation-kek: $kek_digest}}}}}"
  write_lookup_state "$harness" "
Secret/operator-kek: {data: {installation-kek: $canary_b64}}
$live_backend"
  expect_render_failure lookup-generated-to-wrong-existing 'does not match' "$harness" --set installation.kek.existingSecret=operator-kek
  write_lookup_state "$harness" "
Secret/operator-kek: {data: {installation-kek: $kek_b64, other: $canary_b64}}
$live_backend"
  render "$manifest" "$harness" --set installation.kek.existingSecret=operator-kek
  KEK_DIGEST="$kek_digest" assert_render "$manifest" lookup-generated-to-matching-existing <<'PY'
check(pod("backend")["metadata"]["annotations"].get("checksum/installation-kek") == os.environ["KEK_DIGEST"],
      "an operator-managed KEK keeps the checksum so later changes are detected")
PY
  expect_render_failure lookup-existing-key-change 'does not match' "$harness" \
    --set installation.kek.existingSecret=operator-kek --set installation.kek.key=other
  expect_render_failure lookup-existing-missing-key 'exists without key' "$harness" \
    --set installation.kek.existingSecret=operator-kek --set installation.kek.key=absent

  # A selected operator-managed KEK Secret that is absent while the live backend depends on a KEK fails
  # rendering, so the checksum survives and a later wrong restore is still detected.
  write_lookup_state "$harness" "$live_backend"
  expect_render_failure lookup-missing-operator-kek 'operator-kek is missing' "$harness" --set installation.kek.existingSecret=operator-kek
  write_lookup_state "$harness" "Deployment/cda-backend: {spec: {template: {metadata: {annotations: {checksum/installation-kek: $kek_digest}}}}}"
  expect_render_failure lookup-missing-operator-kek-checksum-only 'operator-kek is missing' "$harness" \
    --set installation.kek.existingSecret=operator-kek
  write_lookup_state "$harness" "Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: operator-kek}}}}}"
  expect_render_failure lookup-missing-operator-kek-marker-only 'operator-kek is missing' "$harness" \
    --set installation.kek.existingSecret=operator-kek
  write_lookup_state "$harness" "
Secret/operator-kek: {data: {installation-kek: $canary_b64}}
$live_backend"
  expect_render_failure lookup-missing-then-wrong-operator-restore 'does not match' "$harness" \
    --set installation.kek.existingSecret=operator-kek
  # An operator-managed canary is checksummed into both Deployments, so changing it rolls both.
  write_lookup_state "$harness" "Secret/operator-canary: {data: {installation-canary-capability: $canary_b64}}"
  render "$manifest" "$harness" --set installation.canary.existingSecret=operator-canary
  CANARY_B64="$canary_b64" assert_render "$manifest" lookup-operator-canary-checksum <<'PY'
import hashlib
expected = hashlib.sha256(base64.b64decode(os.environ["CANARY_B64"])).hexdigest()
for component in ("backend", "frontend"):
    check(pod(component)["metadata"]["annotations"].get("checksum/installation-canary") == expected,
          f"{component} must carry the operator canary checksum")
check(find("Secret", "operator-canary") is None and find("Secret", "cda-installation-canary") is None,
      "an operator-managed canary is never rendered")
PY

  # Recovery after a new KEK was generated by mistake (release renamed, fullnameOverride changed, or the
  # backend Deployment lost): KEK A is retained as old-release-installation-kek, the release generated KEK
  # B and rolled a backend carrying B's checksum. Selecting A alone is refused because the live backend
  # copied B; after the failed backend Deployment is deleted, the upgrade renders with A.
  local b_b64 b_digest a_digest
  b_b64="$canary_b64"
  b_digest="$(printf '%s' 'Q0FOQVJZQ0FOQVJZQ0FOQVJZQ0FOQVJZQ0FOQVJZQ0E=' | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')"
  a_digest="$kek_digest"
  write_lookup_state "$harness" "
Secret/old-release-installation-kek: {data: {installation-kek: $kek_b64}}
Secret/cda-installation-kek: {data: {installation-kek: $b_b64}}
Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek, checksum/installation-kek: $b_digest}}}}}"
  expect_render_failure recovery-before-deleting-backend 'does not match' "$harness" \
    --set installation.kek.existingSecret=old-release-installation-kek
  write_lookup_state "$harness" "
Secret/old-release-installation-kek: {data: {installation-kek: $kek_b64}}
Secret/cda-installation-kek: {data: {installation-kek: $b_b64}}"
  render "$manifest" "$harness" --set installation.kek.existingSecret=old-release-installation-kek
  A_DIGEST="$a_digest" assert_render "$manifest" recovery-after-deleting-backend <<'PY'
annotations = pod("backend")["metadata"]["annotations"]
check(annotations["noves.fi/installation-kek-secret"] == "old-release-installation-kek", "recovered backend names the retained KEK")
check(annotations["checksum/installation-kek"] == os.environ["A_DIGEST"], "recovered backend carries the retained KEK checksum")
check(find("Secret", "cda-installation-kek") is None, "the mistaken generated KEK is no longer rendered")
check(find("ConfigMap", "notice-under-test")["data"]["notice"] == "", "recovery must not announce a new KEK")
sources = {v["name"]: v for v in pod("backend")["spec"]["volumes"]}["installation-secret-sources"]["projected"]["sources"]
check(sources[0]["secret"]["name"] == "old-release-installation-kek", "recovered backend copies the retained KEK")
PY

  # Replacement after the original KEK is lost for good. The operator recreated the immutable KEK Secret
  # under the same name with a new value B, while the failed backend Deployment still records A. This
  # pins the render side only: a template fixture has no backend, database or enrollment, so it does not
  # prove that the node receives a working new installation identity.
  # The canary and accounting Secrets are present throughout, so that only the KEK state varies.
  local kek_b_state="Secret/cda-installation-kek: {data: {installation-kek: $b_b64}}
$canary_state
$accounting_state"
  local stale_backend="Deployment/cda-backend: {spec: {template: {metadata: {annotations: {noves.fi/installation-kek-secret: cda-installation-kek, checksum/installation-kek: $a_digest}}}}}"
  # Scaling the failed Deployment to zero and back leaves this state, whatever the database holds: every
  # later upgrade is refused. The guard is not loosened for it.
  write_lookup_state "$harness" "$kek_b_state
$stale_backend"
  expect_render_failure lost-kek-replacement-stale-deployment 'does not match' "$harness"
  # The documented reset deletes the failed Deployment: the chart keeps the selected KEK B untouched and
  # the Deployment it renders records B.
  write_lookup_state "$harness" "$kek_b_state"
  render "$manifest" "$harness"
  B_B64="$b_b64" B_DIGEST="$b_digest" STATE_OUT="$scratch/recreated-backend-state.yaml" \
    assert_render "$manifest" lost-kek-replacement-after-deleting-backend <<'PY'
import json
annotations = pod("backend")["metadata"]["annotations"]
check(find("Secret", "cda-installation-kek")["data"]["installation-kek"] == os.environ["B_B64"],
      "the selected current KEK must be kept, not regenerated")
check(annotations["noves.fi/installation-kek-secret"] == "cda-installation-kek", "recreated backend names the current KEK Secret")
check(annotations["checksum/installation-kek"] == os.environ["B_DIGEST"], "recreated backend records the current KEK checksum")
check(find("ConfigMap", "notice-under-test")["data"]["notice"] == "", "a kept KEK must not be announced as new")
# The live state the next upgrade finds: the pod template annotations exactly as this render wrote them.
with open(os.environ["STATE_OUT"], "w") as handle:
    handle.write("Deployment/cda-backend: " + json.dumps({"spec": {"template": {"metadata": {"annotations": annotations}}}}) + "\n")
PY
  # The next upgrade, against the Deployment that render created, accepts the same KEK B and is stable.
  write_lookup_state "$harness" "$kek_b_state
$(cat "$scratch/recreated-backend-state.yaml")"
  render "$scratch/lookup-again.yaml" "$harness"
  cmp "$manifest" "$scratch/lookup-again.yaml" || fail "[lost-kek-replacement-next-upgrade] the upgrade after the reset is not stable"
  # From then on B is the protected value: a different KEK, the lost one included, is refused, and so is
  # losing the Secret.
  write_lookup_state "$harness" "$kek_state
$(cat "$scratch/recreated-backend-state.yaml")"
  expect_render_failure lost-kek-replacement-then-other-kek 'does not match' "$harness"
  write_lookup_state "$harness" "$(cat "$scratch/recreated-backend-state.yaml")"
  expect_render_failure lost-kek-replacement-then-lost-secret 'cda-installation-kek' "$harness"
  lost_kek_doc_contract

  # No live backend (first install with an operator-managed KEK): kubelet enforces the Secret's presence.
  write_lookup_state "$harness" '{}'
  render "$manifest" "$harness" --set installation.kek.existingSecret=operator-kek
}

# Runs the rendered init-container scripts in a local Linux container that reproduces the pod's file
# ownership: projected files owned by root (group 1654 through fsGroup for the backend), the emptyDir
# world-writable, and the script running as the runtime uid. Needs local Docker and an image that has
# setpriv; nothing is pulled.
init_permission_contracts() {
  local image="${CDA_TEST_LINUX_IMAGE:-mcr.microsoft.com/dotnet/sdk:10.0}"
  local manifest="$scratch/init.yaml" valid other
  command -v docker >/dev/null 2>&1 || fail "docker is required for init-permissions"
  docker image inspect "$image" >/dev/null 2>&1 || fail "local image $image is required (set CDA_TEST_LINUX_IMAGE)"
  render "$manifest" "$chart"
  python3 - "$manifest" "$scratch" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
for component in ("backend", "frontend"):
    deployment = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == f"cda-{component}"][0]
    init = [c for c in deployment["spec"]["template"]["spec"]["initContainers"] if c["name"] == "installation-secrets"][0]
    open(f"{sys.argv[2]}/{component}-init.sh", "w").write(init["command"][-1])
PY
  valid="$(openssl rand -base64 32 | tr -d '\n')"
  other="$(openssl rand -base64 32 | tr -d '\n')"

  # Arguments: uid, supplementary group (fsGroup or "none"), source group, source mode, script,
  # then name=value pairs for the projected files. Prints the container output.
  run_init() {
    local uid="$1" groups="$2" source_group="$3" source_mode="$4" script="$5"
    shift 5
    docker run --rm --network none --pull never --user 0:0 \
      --volume "$scratch/$script:/init.sh:ro" \
      --env UID_UNDER_TEST="$uid" --env GROUPS_UNDER_TEST="$groups" \
      --env SOURCE_GROUP="$source_group" --env SOURCE_MODE="$source_mode" \
      --entrypoint /bin/sh "$image" -ec '
        mkdir -p /installation-secret-sources /installation-secrets
        chmod 0777 /installation-secrets
        for pair in "$@"; do
          name="${pair%%=*}"
          printf "%s" "${pair#*=}" >"/installation-secret-sources/$name"
          chown "0:$SOURCE_GROUP" "/installation-secret-sources/$name"
          chmod "$SOURCE_MODE" "/installation-secret-sources/$name"
        done
        if [ "$GROUPS_UNDER_TEST" = none ]; then group_args="--clear-groups"; else group_args="--groups $GROUPS_UNDER_TEST"; fi
        setpriv --reuid "$UID_UNDER_TEST" --regid "$UID_UNDER_TEST" $group_args sh -ec "$(cat /init.sh)"
        for file in /installation-secrets/*; do
          [ -e "$file" ] || continue
          printf "%s %s %s\n" "$file" "$(stat -c "%u %a" "$file")" "$(cat "$file")"
        done
        if [ -e /installation-secrets/kek ] &&
          setpriv --reuid 1000 --regid 1000 --clear-groups cat /installation-secrets/kek >/dev/null 2>&1; then
          echo "uid 1000 read the backend KEK copy"
          exit 1
        fi
      ' sh "$@"
  }

  run_init 1654 none 0 0444 backend-init.sh "kek=$valid" "canary-capability=$other" >"$scratch/backend-init.out" ||
    { cat "$scratch/backend-init.out" >&2; fail "[init-permissions] backend copy failed"; }
  grep -Fxq "/installation-secrets/kek 1654 600 $valid" "$scratch/backend-init.out" ||
    fail "[init-permissions] backend KEK copy: $(cat "$scratch/backend-init.out")"
  grep -Fxq "/installation-secrets/canary-capability 1654 600 $other" "$scratch/backend-init.out" ||
    fail "[init-permissions] backend canary copy: $(cat "$scratch/backend-init.out")"

  run_init 1000 none 0 0444 frontend-init.sh "canary-capability=$other" >"$scratch/frontend-init.out" ||
    { cat "$scratch/frontend-init.out" >&2; fail "[init-permissions] frontend copy failed"; }
  [[ "$(cat "$scratch/frontend-init.out")" == "/installation-secrets/canary-capability 1000 600 $other" ]] ||
    fail "[init-permissions] frontend copy: $(cat "$scratch/frontend-init.out")"

  if run_init 1654 none 0 0444 backend-init.sh "kek=${valid%?}" "canary-capability=$other" >"$scratch/short.out" 2>&1; then
    fail "[init-permissions] a 43-byte KEK was accepted"
  fi
  grep -Fq 'must be the base64 encoding of 32 bytes' "$scratch/short.out" || fail "[init-permissions] short KEK message"
  if run_init 1654 none 0 0444 backend-init.sh "kek=$valid"$'\n' "canary-capability=$other" >"$scratch/newline.out" 2>&1; then
    fail "[init-permissions] a KEK with a trailing newline was accepted"
  fi
  if run_init 1654 none 0 0444 backend-init.sh "canary-capability=$other" >"$scratch/missing.out" 2>&1; then
    fail "[init-permissions] a missing KEK was accepted"
  fi
  grep -Fq 'Installation secret kek is missing' "$scratch/missing.out" || fail "[init-permissions] missing KEK message"
  # The 0444 projection does not depend on fsGroup; the copies stay owner-only either way.
  run_init 1654 1654 0 0444 backend-init.sh "kek=$valid" "canary-capability=$other" >"$scratch/fsgroup.out" ||
    { cat "$scratch/fsgroup.out" >&2; fail "[init-permissions] backend copy with fsGroup failed"; }
  grep -Fxq "/installation-secrets/kek 1654 600 $valid" "$scratch/fsgroup.out" || fail "[init-permissions] backend copy with fsGroup"
}

case "${1:-all}" in
  all) offline_secret_contracts; database_tuning_contracts; default_render_contracts; existing_secret_contracts; replica_and_schema_contracts; long_name_contracts; reuse_values_contracts; future_digest_upgrade_contracts; lookup_contracts; init_permission_contracts ;;
  render) offline_secret_contracts; database_tuning_contracts; default_render_contracts; existing_secret_contracts; replica_and_schema_contracts; long_name_contracts; reuse_values_contracts; future_digest_upgrade_contracts; lookup_contracts ;;
  reuse-values) reuse_values_contracts ;;
  long-names) long_name_contracts ;;
  database) database_tuning_contracts ;;
  default) default_render_contracts ;;
  existing) existing_secret_contracts ;;
  replicas) replica_and_schema_contracts ;;
  lookup) lookup_contracts ;;
  offline) offline_secret_contracts ;;
  init-permissions) init_permission_contracts ;;
  *) fail "Usage: $0 [all|render|offline|database|default|existing|replicas|long-names|reuse-values|lookup|init-permissions]" ;;
esac

echo "chart contracts passed"
