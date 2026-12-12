#!/usr/bin/env bash
# Renders both charts the way Argo CD does and checks the contract of agent-platform docs/APP_DELIVERY.md and
# docs/DELIVERY_RESOURCES.md.
set -euo pipefail
cd "$(dirname "$0")/.."

failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }

helm dependency build charts/app >/dev/null
python3 scripts/test_native_artifacts.py
python3 scripts/test_http_health.py
python3 scripts/test_eb_isolation.py
python3 scripts/test_vmss.py
python3 scripts/test_parameters.py
python3 scripts/test_deploy_render.py
# A workload values file without a host.
hostless=$(mktemp); trap 'rm -f "$hostless"' EXIT

# The parameters the projects ApplicationSet sets from the directory path and the cluster. The host comes from the
# values file (app.yaml), where the deploy step wrote the one Agent Runway chose.
app() {
  local project=$1 environment=$2 values=$3; shift 3
  helm template app charts/app --namespace "app-${project}-${environment}" -f "$values" \
    --set "app.tenant.project=${project}" --set "app.tenant.environment=${environment}" \
    --set app.tenant.domain=apps.rovr.dev --set app.tenant.cluster=eks-demo \
    --set app.tenant.tenantSecretsRoleArn=arn:aws:iam::123456789012:role/agent-runway-tenant-secrets \
    --set "app.namespace.labels.agentops\.clush\.net/delivery-project=${project}" \
    --set "app.namespace.labels.agentops\.clush\.net/delivery-env=${environment}" "$@"
}
expect() { if grep -qE -- "$2" <<<"$3"; then pass "$1"; else fail "$1"; fi; }
refuse() { if grep -qE -- "$2" <<<"$3"; then fail "$1"; else pass "$1"; fi; }
fails() { local name=$1 pattern=$2; shift 2; local out; if out=$("$@" 2>&1); then fail "$name (rendered)"; elif grep -q -- "$pattern" <<<"$out"; then pass "$name"; else fail "$name ($out)"; fi; }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 ($3)"; fi; }

# The deploy step renders the values with charts/delivery/files/render.jq; the fixtures must be its output.
render() {
  jq -n --argjson application "$1" --arg deployment 11111111-1111-4111-8111-111111111111 --arg host "$3" \
    --arg image "nexus.example/runway-images/todo@sha256:$2" -f charts/delivery/files/render.jq | yq -p json -o yaml
}
DEV_APP='{"runtime":{"port":8080,"health":"/health","build":{"context":".","dockerfile":"Dockerfile"}},"environment":{"replicas":1,"maxReplicas":1,"cpu":"100m","memory":"256Mi","architecture":"arm64","resources":[],"secrets":[],"env":{"LOG_LEVEL":"debug"}},"config":{"PGHOST":"db.app-todo-dev.svc.cluster.local","PGPORT":"5432"}}'
PROD_APP='{"runtime":{"port":3000,"health":"/healthz","build":{"context":".","dockerfile":"Dockerfile"},"command":["node"],"args":["server.js"]},"environment":{"replicas":2,"maxReplicas":4,"scaling":{"enabled":true,"desired":1,"min":2,"max":4,"cpuPercent":73},"cpu":"250m","memory":"512Mi","architecture":"amd64","resources":[],"secrets":[],"env":{}}}'
if diff -q <(render "$DEV_APP" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev) tests/app/dev.yaml >/dev/null \
  && diff -q <(render "$PROD_APP" "$(printf 'b%.0s' $(seq 64))" todo.apps.rovr.dev) tests/app/prod.yaml >/dev/null; then
  pass "fixtures are render.jq output"; else fail "fixtures are render.jq output"; fi
legacy=$(render "$(jq -c 'del(.environment.scaling)' <<<"$PROD_APP")" "$(printf 'b%.0s' $(seq 64))" todo.apps.rovr.dev)
expect "an in-flight HPA without a scaling policy keeps its CPU target" 'averageUtilization: 70' "$legacy"
# environment.architecture picks the nodes: a Deployment without it (before Agent Runway V5) has no constraint.
no_arch=$(render "$(jq -c 'del(.environment.architecture)' <<<"$DEV_APP")" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev)
refuse "a declaration without architecture has no nodeSelector" 'nodeSelector' "$no_arch"
refuse "a declaration without architecture has no tolerations" 'tolerations' "$no_arch"
fails "an unknown architecture is refused" "architecture must be amd64 or arm64" \
  render "$(jq -c '.environment.architecture = "s390x"' <<<"$DEV_APP")" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev
# environment.quota sets the namespace's CPU and memory bounds for the size tier and keeps the chart's other bounds.
quota_values=$(mktemp); trap 'rm -f "$hostless" "$quota_values"' EXIT
render "$(jq -c '.environment.quota = {cpu: "33000m", memory: "67584Mi"}' <<<"$DEV_APP")" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev > "$quota_values"
quota_hard=$(app todo dev "$quota_values" | yq -r 'select(.kind == "ResourceQuota") | .spec.hard | [."requests.cpu", ."requests.memory", ."limits.memory", .pods] | join(",")')
expect "a size tier's quota bounds the namespace's CPU and memory" '^33000m,67584Mi,67584Mi,16$' "$quota_hard"
default_hard=$(app todo dev tests/app/dev.yaml | yq -r 'select(.kind == "ResourceQuota") | .spec.hard | [."requests.cpu", ."requests.memory", ."limits.memory"] | join(",")')
expect "without a quota the chart's bounds stay" '^4,8Gi,8Gi$' "$default_hard"
fails "a quota of another form is refused" "quota must be" \
  render "$(jq -c '.environment.quota = {cpu: "4", memory: "8Gi"}' <<<"$DEV_APP")" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev

dev=$(app todo dev tests/app/dev.yaml)
split_probes=$(app todo dev <(render "$(jq -c '.runtime.health = "/ready" | .runtime.liveness = "/live"' <<<"$DEV_APP")" "$(printf 'a%.0s' $(seq 64))" todo-dev.apps.rovr.dev))
probe_paths=$(yq -r 'select(.kind == "Deployment") | .spec.template.spec.containers[0] | [.startupProbe.httpGet.path, .readinessProbe.httpGet.path, .livenessProbe.httpGet.path] | join(",")' <<<"$split_probes")
expect "dependency readiness and process liveness use separate paths" '^/ready,/ready,/live$' "$probe_paths"
legacy_paths=$(yq -r 'select(.kind == "Deployment") | .spec.template.spec.containers[0] | [.startupProbe.httpGet.path, .readinessProbe.httpGet.path, .livenessProbe.httpGet.path] | join(",")' <<<"$dev")
expect "declarations without liveness keep the shared health path" '^/health,/health,/health$' "$legacy_paths"
expect "the host is the one app.yaml carries" '"todo-dev.apps.rovr.dev"' "$dev"
expect "image is pinned by digest" 'runway-images/todo@sha256:a{64}' "$dev"
expect "PORT follows runtime.port" 'value: "8080"' "$dev"
expect "plain env is set" 'name: LOG_LEVEL' "$dev"
expect "secret Variables come from app-env" 'name: "?app-env"?$' "$dev"
expect "Variables that are not secret are a ConfigMap" 'kind: ConfigMap$' "$dev"
expect "the ConfigMap holds the plain Variables" 'PGHOST: "?db.app-todo-dev.svc.cluster.local"?' "$dev"
expect "the Pods read the ConfigMap" 'configMapRef:' "$dev"
expect "a changed plain Variable restarts the Pods" 'checksum/config:' "$dev"
expect "an app without Variables still starts" 'optional: true' "$dev"
expect "the app runs as ServiceAccount app" 'serviceAccountName: "?app"?' "$dev"
expect "the Pod gets no API token" 'automountServiceAccountToken: false' "$dev"
expect "privilege escalation is off" 'allowPrivilegeEscalation: false' "$dev"
expect "the Deployment annotation lets verify find this rollout" 'agentops.clush.net/deployment: "?11111111' "$dev"
expect "each Deployment refreshes app-env before the rollout" 'force-sync: "?11111111' "$dev"
expect "the workload has a Service" 'kind: Service$' "$dev"
expect "the workload has an HTTPRoute" 'kind: HTTPRoute$' "$dev"
expect "SecretStore tags the Project" 'key: delivery-project' "$dev"
expect "tenant store uses Secrets Manager" "service: SecretsManager" "$dev"
expect "ExternalSecret reads this environment" "path: '?/agent-runway/eks-demo/todo/dev/'?$" "$dev"
expect "app-env is deleted when the environment has no Variables" "deletionPolicy: Delete$" "$dev"
expect "apps reach the cluster DNS Service IP" 'cidr: 172.20.0.10/32' "$dev"
expect "egress excludes instance metadata" '- 169\.254\.0\.0/16' "$dev"
expect "the environment owns its namespace, so Argo CD deletes it with the Application" 'kind: Namespace$' "$dev"
expect "the namespace carries the tenant labels the secret store policy checks" 'agentops.clush.net/delivery-project: "?todo"?$' "$dev"
expect "the namespace is restricted to the baseline Pod security level" 'pod-security.kubernetes.io/enforce: "?baseline"?$' "$dev"
expect "the environment has a ResourceQuota" 'kind: ResourceQuota' "$dev"
expect "the ResourceQuota allows two RdsPostgres instances" 'count/rdspostgres.kro.run: "2"' "$dev"
expect "the ResourceQuota allows two S3Bucket instances" 'count/s3buckets.kro.run: "2"' "$dev"
expect "the ResourceQuota allows two DynamoTable instances" 'count/dynamotables.kro.run: "2"' "$dev"
expect "the ResourceQuota bounds volumes" 'persistentvolumeclaims: "4"' "$dev"
expect "arm64 Pods run on arm64 nodes" 'kubernetes.io/arch: "?arm64"?$' "$dev"
refuse "arm64 Pods do not tolerate the amd64 NodePool" 'agentops.clush.net/arch' "$dev"
refuse "one replica has no HPA" 'kind: HorizontalPodAutoscaler' "$dev"
refuse "one replica has no PDB" 'kind: PodDisruptionBudget' "$dev"

prod=$(app todo prod tests/app/prod.yaml -f tests/app/override.yaml)
expect "an environment may be served on <slug>.<domain>" '"todo.apps.rovr.dev"' "$prod"
refuse "an environment without plain Variables has no ConfigMap" 'kind: ConfigMap$' "$prod"
refuse "a values file cannot move the tenant to another domain" 'agrt.dev' "$prod"
refuse "a values file cannot move the namespace" 'namespace: app-other' "$prod"
refuse "a values file cannot rename the environment" '/agent-runway/eks-demo/[a-z-]+/dev' "$prod"
expect "maxReplicas above replicas adds an HPA" 'kind: HorizontalPodAutoscaler' "$prod"
expect "autoscaled Deployment leaves replicas to the HPA" '^true$' "$(yq -r 'select(.kind == "Deployment") | .spec | has("replicas") | not' <<<"$prod")"
expect "fixed Deployment sets its desired count" '^1$' "$(yq -r 'select(.kind == "Deployment") | .spec.replicas' <<<"$dev")"
expect "HPA uses the configured CPU target" 'averageUtilization: 73' "$prod"
expect "HPA keeps the declared minimum" 'minReplicas: 2' "$prod"
expect "two replicas add a PDB" 'kind: PodDisruptionBudget' "$prod"
expect "command is set" 'command:' "$prod"
expect "health path is probed" 'path: /healthz' "$prod"
expect "amd64 Pods run on amd64 nodes" 'kubernetes.io/arch: "?amd64"?$' "$prod"
expect "amd64 Pods tolerate the amd64 NodePool taint" 'key: "?agentops.clush.net/arch"?$' "$prod"
expect "apps reach the Pod Identity agent" 'cidr: 169.254.170.23/32' "$prod"

fails "a release outside app-<slug>-<env> is refused" "release namespace" \
  helm template app charts/app --namespace app-todo-prod -f tests/app/dev.yaml --set app.tenant.project=todo --set app.tenant.environment=dev \
  --set app.tenant.domain=apps.rovr.dev --set app.tenant.cluster=eks-demo --set app.tenant.tenantSecretsRoleArn=arn:aws:iam::1:role/r
fails "a host on another domain is refused" "routing.hosts must be exactly" app todo dev tests/app/dev.yaml --set 'app.routing.hosts[0]=studio.agrt.dev'
fails "a values file cannot claim another domain" "routing.hosts must be exactly" app todo prod tests/app/prod.yaml -f tests/app/override-host.yaml
fails "another Project's host is refused" "routing.hosts must be exactly" app todo dev tests/app/dev.yaml --set 'app.routing.hosts[0]=shop.apps.rovr.dev'
fails "another environment's host is refused" "routing.hosts must be exactly" app todo dev tests/app/dev.yaml --set 'app.routing.hosts[0]=todo-prod.apps.rovr.dev'
fails "a second host is refused" "routing.hosts must be exactly" app todo dev tests/app/dev.yaml --set 'app.routing.hosts[1]=todo.apps.rovr.dev'
yq 'del(.app.routing.hosts)' tests/app/dev.yaml > "$hostless"
fails "a workload without a host is refused" "routing.hosts must be exactly" app todo dev "$hostless"
expect "every environment may be served on <slug>.<domain>" '"todo.apps.rovr.dev"' "$(app todo dev tests/app/dev.yaml --set 'app.routing.hosts[0]=todo.apps.rovr.dev')"
expect "the last stage may carry its environment name" '"todo-prod.apps.rovr.dev"' "$(app todo prod tests/app/prod.yaml --set 'app.routing.hosts[0]=todo-prod.apps.rovr.dev')"
fails "a namespace labelled for another Project is refused" "namespace must be created with the tenant labels" app todo dev tests/app/dev.yaml --set 'app.namespace.labels.agentops\.clush\.net/delivery-project=other'
fails "an environment that does not own its namespace is refused" "namespace must be created with the tenant labels" app todo dev tests/app/dev.yaml --set app.namespace.create=false
# tests/app/override.yaml names another Project and environment; the ApplicationSet parameters replace both.
expect "a values file cannot move the app to another environment" "path: '?/agent-runway/eks-demo/todo/dev/'?$" "$(app todo dev tests/app/dev.yaml -f tests/app/override.yaml)"
fails "an environment name with a hyphen is refused" "not an Agent Runway environment name" app todo dev-2 tests/app/dev.yaml
fails "an environment name in another form is refused" "not an Agent Runway environment name" app todo Prod tests/app/prod.yaml
fails "a tag instead of a digest is refused" "pin the image by digest" app todo dev tests/app/dev.yaml --set app.image.reference=nginx:latest
fails "an invalid slug is refused" "not an Agent Runway Project slug" app Todo dev tests/app/dev.yaml

# Every environment Agent Runway has: each has its own namespace, Variables and hosts.
staging=$(app todo staging tests/app/dev.yaml --set 'app.routing.hosts[0]=todo-staging.apps.rovr.dev')
expect "another environment is served on <slug>-<env>.<domain>" '"todo-staging.apps.rovr.dev"' "$staging"
expect "another environment reads its own Variables" "path: '?/agent-runway/eks-demo/todo/staging/'?$" "$staging"

# Before the first deployment (no app.yaml) the environment has its tenant objects only, so resources.yaml can use app-env.
base=$(app todo dev /dev/null)
for kind in ServiceAccount SecretStore ExternalSecret NetworkPolicy ResourceQuota; do
  expect "an environment without app.yaml has its $kind" "kind: ${kind}$" "$base"
done
for kind in Deployment Service HTTPRoute; do
  refuse "an environment without app.yaml has no $kind" "kind: ${kind}$" "$base"
done

# Every deployed environment renders: its directory is an allowed environment and its app.yaml a valid workload with
# the host Agent Runway chose.
for values in projects/*/*/app.yaml; do
  [ -f "$values" ] || continue
  environment=$(basename "$(dirname "$values")"); project=$(basename "$(dirname "$(dirname "$values")")")
  expect "$values deploys its workload" 'kind: Deployment' "$(app "$project" "$environment" "$values" 2>&1)"
done

delivery=$(helm template delivery charts/delivery --namespace app-delivery \
  --set registry=nexus.example/runway-images --set artifactRepository=https://nexus.example/repository/runway-artifacts \
  --set 'apiServer.cidrs={172.20.0.1/32}')
for name in app-build-v2 app-deploy app-remove app-deploy-eb app-remove-eb app-deploy-vmss app-remove-vmss resource-sync env-cleanup; do
  expect "delivery renders WorkflowTemplate $name" "^  name: ${name}$" "$delivery"
done
runway_rules=$(yq 'select(.kind == "Role" and .metadata.name == "agent-runway") | .rules[] | (.resources | join(",")) + " " + (.verbs | join(","))' <<<"$delivery" | paste -sd '|' -)
if [ "$runway_rules" = "workflows create,get,list" ]; then pass "Agent Runway may only submit and read Workflows"; else fail "Agent Runway may only submit and read Workflows ($runway_rules)"; fi
expect "Agent Runway may submit Workflows" 'name: agent-runway' "$delivery"
for binding in RoleBinding/agent-runway ClusterRoleBinding/agent-runway-resources ClusterRoleBinding/agent-runway-services; do
  kind=${binding%%/*}; name=${binding#*/}
  subjects=$(yq "select(.kind == \"$kind\" and .metadata.name == \"$name\") | .subjects | map(.namespace + \"/\" + .name) | join(\",\")" <<<"$delivery")
  if [ "$subjects" = "agent-runway/agent-runway" ]; then
    pass "$binding permits the Runway identity"
  else
    fail "$binding has unexpected submitter identities ($subjects)"
  fi
done
resource_verbs=$(yq 'select(.kind == "ClusterRole" and .metadata.name == "agent-runway-resources") | .rules[] | (.apiGroups | join(",")) + " " + (.verbs | join(","))' <<<"$delivery" | paste -sd '|' -)
if [ "$resource_verbs" = "kro.run get,list,watch|apps get" ]; then pass "Agent Runway may only read kro instances and StatefulSets"; else fail "Agent Runway may only read kro instances and StatefulSets ($resource_verbs)"; fi
service_rules=$(yq 'select(.kind == "ClusterRole" and .metadata.name == "agent-runway-services") | .rules[] | (.apiGroups | join(",")) + "/" + (.resources | join(",")) + " " + (.verbs | join(","))' <<<"$delivery" | paste -sd '|' -)
if [ "$service_rules" = "/pods list" ]; then pass "Agent Runway may only list app Pods"; else fail "Agent Runway may only list app Pods ($service_rules)"; fi
cron=$(yq 'select(.kind == "CronWorkflow")' <<<"$delivery")
expect "the cleanup sweep runs every 15 minutes" '^ *- "?\*/15 \* \* \* \*"?$' "$cron"
expect "the cleanup sweep runs from its WorkflowTemplate (reference mode)" 'workflowTemplateRef:' "$cron"
expect "the cleanup sweep never overlaps itself" 'concurrencyPolicy: Forbid' "$cron"
expect "the cleanup sweep is applied after its WorkflowTemplate" 'argocd.argoproj.io/sync-wave: "1"' "$cron"
refuse "Helm leaves no template of its own" '\{\{ *\.' "$delivery"
expect "the runner executor has its token Secret" 'name: delivery-runner.service-account-token' "$delivery"
expect "runner Pods reach the cluster DNS Service IP" 'cidr: 172.20.0.10/32' "$delivery"
expect "runner Pods reach the API server on 443" 'cidr: 172.20.0.1/32' "$delivery"
fails "the API server address is required" "apiServer.cidrs is required" \
  helm template delivery charts/delivery --namespace app-delivery --set registry=x/projects --set artifactRepository=https://nexus.example/repository/runway-artifacts
expect "Argo parameters reach the WorkflowTemplates" '\{\{workflow\.parameters\.project\}\}' "$delivery"
expect "resource-sync accepts the platform kro kinds" 'RESOURCE_KINDS: "RdsPostgres S3Bucket DynamoTable"' "$delivery"
expect "resource-sync accepts the resource charts" 'RESOURCE_CHARTS: "postgres valkey"' "$delivery"
expect "Agent Runway reads every platform kro kind" 'resources: \[rdspostgres, s3buckets, dynamotables\]' "$delivery"

contract=$(python3 scripts/workflow_contract.py)
line() { grep -E "^$1 $2( |$)" <<<"$contract" | cut -d' ' -f3-; }
build_yaml=$(cat charts/delivery/files/app-build-v2.yaml)
expect "app-build-v2 keeps the step names Agent Runway maps" '^checkout check-application test build build-artifact publish-image publish-artifact$' "$(line app-build-v2 tasks)"
expect "app-build-v2 takes the source archive and its commit" '^release project source revision applicationSha256 runtime-b64 platforms pipeline$' "$(line app-build-v2 parameters)"
expect "app-build-v2 returns revision and its artifact identity" '^artifact image revision$' "$(line app-build-v2 outputs)"
expect "builds from an archive are not serialized" '^$' "$(line app-build-v2 mutexes)"
expect "the archive checkout has its ServiceAccount" '^delivery-source$' "$(yq 'select(.kind == "ServiceAccount" and .metadata.name == "delivery-source") | .metadata.name' <<<"$delivery")"
expect "the archive checkout reports its result to Argo" 'delivery-source' "$(yq 'select(.kind == "RoleBinding" and .roleRef.name == "delivery-executor") | .subjects[].name' <<<"$delivery")"
expect "each pipeline and Release has an immutable image tag" 'image=.*PIPELINE.*RELEASE' "$build_yaml"
expect "app-build-v2 builds arm64 alone by default" "value: '\\[\"linux/arm64\"\\]'" "$build_yaml"
expect "each platform builds on a node of its architecture" 'inputs.parameters.arch' "$(yq ' .spec.templates[] | select(.name == "build" or .name == "build-artifact") | .nodeSelector."kubernetes.io/arch"' charts/delivery/files/app-build-v2.yaml)"
expect "steps run one at a time on the ReadWriteOnce work volume" '^1$' "$(yq '.spec.templates[] | select(.name == "release") | .parallelism' charts/delivery/files/app-build-v2.yaml)"
refuse "no platform is emulated" 'qemu|binfmt' "$build_yaml"
expect "app-deploy keeps the step names Agent Runway maps" '^deploy verify$' "$(line app-deploy tasks)"
expect "app-deploy takes Agent Runway's parameters" '^deployment project environment image application-b64 host$' "$(line app-deploy parameters)"
expect "app-deploy returns url" '^url$' "$(line app-deploy outputs)"
expect "app-remove keeps the step names Agent Runway maps, then cleans up" '^remove verify cleanup$' "$(line app-remove tasks)"
expect "app-remove takes Agent Runway's parameters" '^deployment project environment$' "$(line app-remove parameters)"
expect "app-remove returns nothing" '^$' "$(line app-remove outputs)"
expect "a removal waits for a deployment of the same environment" '^deploy-\{\{workflow\.parameters\.project\}\}-\{\{workflow\.parameters\.environment\}\}$' "$(line app-remove mutexes)"
expect "resource-sync writes, then cleans up an emptied environment" '^write cleanup$' "$(line resource-sync tasks)"
expect "env-cleanup scans, then checks each environment" '^scan environment$' "$(line env-cleanup tasks)"
expect "resource-sync takes Agent Runway's parameters" '^sync project environment manifest$' "$(line resource-sync parameters)"
expect "resource-sync returns nothing" '^$' "$(line resource-sync outputs)"
expect "one resource sync runs per environment" '^resources-\{\{workflow\.parameters\.project\}\}-\{\{workflow\.parameters\.environment\}\}$' "$(line resource-sync mutexes)"
expect "one deployment runs per environment" '^deploy-\{\{workflow\.parameters\.project\}\}-\{\{workflow\.parameters\.environment\}\}$' "$(line app-deploy mutexes)"
expect "only deploy, remove, write and prune hold the deploy key, as delivery-git" '^app-deploy:deploy:delivery-git app-remove:remove:delivery-git resource-sync:write:delivery-git env-cleanup:prune:delivery-git$' "$(line all deploy-key)"
expect "a changed declaration exits 3 for Agent Runway" 'exit 3' "$build_yaml"
expect "a missing declaration exits 4 for Agent Runway" 'exit 4' "$build_yaml"
expect "app-deploy-eb keeps app-deploy's step names" '^deploy verify$' "$(line app-deploy-eb tasks)"
expect "app-deploy-eb takes the native artifact and Target" '^deployment project environment artifact-b64 application-b64 host target-b64$' "$(line app-deploy-eb parameters)"
expect "app-deploy-eb returns url" '^url$' "$(line app-deploy-eb outputs)"
expect "app-remove-eb keeps app-remove's step names" '^remove verify$' "$(line app-remove-eb tasks)"
expect "app-remove-eb takes app-remove's parameters and the Target" '^deployment project environment target-b64$' "$(line app-remove-eb parameters)"
expect "app-deploy-vmss keeps app-deploy-eb's step names" '^deploy verify$' "$(line app-deploy-vmss tasks)"
expect "app-deploy-vmss takes app-deploy-eb's parameters" '^deployment project environment artifact-b64 application-b64 host target-b64$' "$(line app-deploy-vmss parameters)"
expect "app-deploy-vmss returns url" '^url$' "$(line app-deploy-vmss outputs)"
expect "app-remove-vmss keeps app-remove-eb's step names" '^remove verify$' "$(line app-remove-vmss tasks)"
expect "app-remove-vmss takes app-remove-eb's parameters" '^deployment project environment target-b64$' "$(line app-remove-vmss parameters)"
for name in app-deploy-eb app-remove-eb app-deploy-vmss app-remove-vmss; do
  expect "$name shares the environment mutex" '^deploy-\{\{workflow\.parameters\.project\}\}-\{\{workflow\.parameters\.environment\}\}$' "$(line $name mutexes)"
done
# The controller evaluates double-brace text that reaches its substitution. Agent Runway's encoded parameters reach
# every step that reads user text (workflow_contract.py), and two admission policies refuse what is left in
# app-delivery: a Workflow argument with an opening double brace or with a plain runtime, application, artifact or
# target, and a task result with double braces.
expect "every step that reads user text decodes the encoded parameter" \
  '^app-build-v2:check-application:RUNTIME app-build-v2:publish-artifact:RUNTIME app-deploy:deploy:APPLICATION app-deploy:verify:APPLICATION ' \
  "$(line all encoded-readers)"
policy() { yq "select(.kind == \"ValidatingAdmissionPolicy\" and .metadata.name == \"$1\") | $2" <<<"$delivery"; }
binding() { yq "select(.kind == \"ValidatingAdmissionPolicyBinding\" and .spec.policyName == \"$1\") | $2" <<<"$delivery"; }
for name in app-delivery-arguments app-delivery-task-results; do
  expect "$name covers app-delivery only and fails closed" '^app-delivery Fail$' \
    "$(policy "$name" '.spec.matchConstraints.namespaceSelector.matchLabels."kubernetes.io/metadata.name" + " " + .spec.failurePolicy')"
  expect "$name denies through one binding for every request" '^Deny none$' \
    "$(binding "$name" '(.spec.validationActions | join(",")) + " " + (.spec.matchResources // "none")')"
done
expect "app-delivery-arguments checks every Workflow creation" '^argoproj.io workflows CREATE$' \
  "$(policy app-delivery-arguments '.spec.matchConstraints.resourceRules[] | (.apiGroups | join(",")) + " " + (.resources | join(",")) + " " + (.operations | join(","))')"
# One validation per rule, each with its own message: the expression of each message, exactly.
rules() {
  local name=$1; shift
  same "$name has one validation per rule" "$(($# / 2))" "$(policy "$name" '.spec.validations | length')"
  while [ $# -gt 0 ]; do
    same "$name: $1" "$2" "$(policy "$name" ".spec.validations[] | select(.message == \"$1\") | .expression")"
    shift 2
  done
}
rules app-delivery-arguments \
  "Workflow arguments in app-delivery contain no double braces. Agent Runway sends user text base64-encoded." \
  "!has(object.spec.arguments) || !has(object.spec.arguments.parameters) || object.spec.arguments.parameters.all(p, ([p.name, has(p.value) ? p.value : '', has(p.default) ? p.default : ''] + (has(p.enum) ? p.enum : [])) .all(s, !s.contains('{{')))" \
  "Workflows in app-delivery set only workflowTemplateRef and arguments." \
  "object.spec.all(field, field in ['workflowTemplateRef', 'arguments'])" \
  "Workflows in app-delivery run a WorkflowTemplate of app-delivery, not a ClusterWorkflowTemplate." \
  "!has(object.spec.workflowTemplateRef) || !has(object.spec.workflowTemplateRef.clusterScope) || !object.spec.workflowTemplateRef.clusterScope" \
  "Workflow parameters in app-delivery give their values, not valueFrom." \
  "!has(object.spec.arguments) || !has(object.spec.arguments.parameters) || object.spec.arguments.parameters.all(p, !has(p.valueFrom))" \
  "Workflows in app-delivery pass no artifacts." \
  "!has(object.spec.arguments) || !has(object.spec.arguments.artifacts) || size(object.spec.arguments.artifacts) == 0" \
  "Workflows in app-delivery pass runtime, application, artifact and target base64-encoded as <name>-b64. Agent Runway 0.107.0 and later send that form." \
  "!has(object.spec.arguments) || !has(object.spec.arguments.parameters) || object.spec.arguments.parameters.all(p, !(p.name in ['runtime', 'application', 'artifact', 'target']))"
expect "app-delivery-task-results checks every task result write" '^argoproj.io workflowtaskresults CREATE,UPDATE$' \
  "$(policy app-delivery-task-results '.spec.matchConstraints.resourceRules[] | (.apiGroups | join(",")) + " " + (.resources | join(",")) + " " + (.operations | join(","))')"
rules app-delivery-task-results \
  "Task result parameters in app-delivery contain no double braces." \
  "!has(object.outputs) || !has(object.outputs.parameters) || object.outputs.parameters.all(p, [p.name, has(p.value) ? p.value : '', has(p.default) ? p.default : '', has(p.globalName) ? p.globalName : ''] .all(s, !s.contains('{{') && !s.contains('}}')))" \
  "Task result output and exit code in app-delivery contain no double braces." \
  "!has(object.outputs) || [has(object.outputs.result) ? object.outputs.result : '', has(object.outputs.exitCode) ? object.outputs.exitCode : ''] .all(s, !s.contains('{{') && !s.contains('}}'))" \
  "Task result outputs test and live in app-delivery are true or false." \
  "!has(object.outputs) || !has(object.outputs.parameters) || object.outputs.parameters.all(p, !(p.name in ['test', 'live']) || !has(p.value) || p.value in ['true', 'false'])" \
  "Task result output kind in app-delivery is container or artifact." \
  "!has(object.outputs) || !has(object.outputs.parameters) || object.outputs.parameters.all(p, p.name != 'kind' || !has(p.value) || p.value in ['container', 'artifact'])" \
  "Task results in app-delivery carry no output artifacts." \
  "!has(object.outputs) || !has(object.outputs.artifacts) || size(object.outputs.artifacts) == 0"
# The env-cleanup CronWorkflow creates its Workflows with the spec shape that app-delivery-arguments admits: another
# field there would make the policy refuse every run, and no one would see it.
same "the env-cleanup CronWorkflow creates the Workflow shape that app-delivery-arguments admits" workflowTemplateRef \
  "$(yq 'select(.kind == "CronWorkflow") | .spec.workflowSpec | keys | join(",")' <<<"$delivery")"
expect "every output of the delivery steps is listed with its writers" \
  '^app-build-v2:checkout:revision app-build-v2:check-application:test-image app-build-v2:check-application:test app-build-v2:check-application:kind app-build-v2:check-application:build-image app-build-v2:check-application:arch app-build-v2:publish-image:image app-build-v2:publish-artifact:artifact app-deploy:verify:url app-deploy-eb:verify:url app-deploy-vmss:verify:url resource-sync:write:empty env-cleanup:scan:environments env-cleanup:live:live$' \
  "$(line all flat-outputs)"
# Each change below breaks one rule of the delivery output contract; workflow_contract.py must refuse it.
contract_copy=$(mktemp -d)
delivery_contract_refuses() {
  local name=$1 file=$2 old=$3 new=$4 pattern=$5
  rm -rf "$contract_copy" && mkdir -p "$contract_copy/charts/delivery" "$contract_copy/scripts"
  cp -R charts/delivery/files "$contract_copy/charts/delivery/files" && cp scripts/workflow_contract.py "$contract_copy/scripts/"
  python3 -c 'import sys
path, old, new = sys.argv[1:]
text = open(path).read()
assert text.count(old) == 1, f"{old!r} is not once in {path}"
open(path, "w").write(text.replace(old, new))' "$contract_copy/charts/delivery/files/$file" "$old" "$new" || { fail "the output contract refuses $name (no change)"; return; }
  fails "the output contract refuses $name" "$pattern" sh -c "cd '$contract_copy' && python3 scripts/workflow_contract.py"
}
delivery_contract_refuses "an output written before its check" app-build-v2.yaml \
  "printf '%s\\n' \"\$kind\" > /work/kind" "jq -r '.build.kind' /work/runtime.json > /work/kind" "writes kind"
delivery_contract_refuses "an unlisted output" env-cleanup.yaml \
  "          - name: live
            valueFrom:
              path: /tmp/live" "          - name: live
            valueFrom:
              path: /tmp/live
          - name: note
            valueFrom:
              path: /tmp/note" "differ from FLAT_OUTPUTS: \['env-cleanup:live:note'\]"
delivery_contract_refuses "an unlisted writer" env-cleanup.yaml 'echo false > /tmp/live' 'echo "$objects" > /tmp/live' \
  "differ from FLAT_OUTPUTS: \['env-cleanup:live:live'\]"
delivery_contract_refuses "an output that is not read from a file" env-cleanup.yaml \
  "            valueFrom:
              path: /tmp/live" "            valueFrom:
              expression: inputs.parameters.project" "an output not read from a file"
delivery_contract_refuses "an output artifact" env-cleanup.yaml \
  "      outputs:
        parameters:
          - name: live" "      outputs:
        artifacts:
          - {name: objects, path: /tmp/objects}
        parameters:
          - name: live" "outputs other than parameters"
delivery_contract_refuses "a step's standard output as a result" env-cleanup.yaml \
  "{{steps.live.outputs.parameters.live}} == false" "{{steps.live.outputs.result}} == false" "a reference to outputs.result"
# The same copy for the encoded parameters: a template that takes the plain form again, gives the encoded one a default,
# reads the plain one, or reads a variable before it decodes it.
delivery_contract_refuses "a template that declares the plain application again" app-deploy.yaml \
  "      - name: application-b64
" "      - name: application
      - name: application-b64
" "declares the plain application"
delivery_contract_refuses "an encoded parameter with a default" app-remove-eb.yaml \
  "      - name: target-b64
" "      - name: target-b64
        value: \"\"
" "target-b64 is required and has no default"
delivery_contract_refuses "a step that reads the plain parameter" app-deploy.yaml \
  "          - {name: HOST, value: \"{{workflow.parameters.host}}\"}
          - {name: DEPLOYMENT" "          - {name: HOST, value: \"{{workflow.parameters.host}}\"}
          - {name: PLAIN, value: \"{{workflow.parameters.application}}\"}
          - {name: DEPLOYMENT" "reads the plain application"
delivery_contract_refuses "a step that reads the runtime before it decodes it" app-build-v2.yaml \
  "            RUNTIME=\$(printf '%s' \"\$RUNTIME_B64\" | base64 -d)
" "            echo \"\$RUNTIME\" > /dev/null
            RUNTIME=\$(printf '%s' \"\$RUNTIME_B64\" | base64 -d)
" "reads RUNTIME before it decodes it"
rm -rf "$contract_copy"
expect "VM Target steps act as delivery-target" '^app-deploy-eb:deploy app-deploy-eb:verify app-remove-eb:remove app-remove-eb:verify app-deploy-vmss:deploy app-deploy-vmss:verify app-remove-vmss:remove app-remove-vmss:verify$' "$(line all delivery-target)"
expect "app-deploy-eb verifies the native artifact before bundling" 'artifacts.py download' "$(cat charts/delivery/files/app-deploy-eb.yaml)"
expect "app-deploy-vmss verifies the native artifact before uploading" 'artifacts.py download' "$(cat charts/delivery/files/app-deploy-vmss.yaml)"
scripts_cm=$(yq 'select(.kind == "ConfigMap" and .metadata.name == "delivery-scripts") | .data | keys | join(" ")' <<<"$delivery")
for file in vmss-deploy.py vmss-app.json vmss-boot.sh adoptium.asc; do
  expect "delivery-scripts carries $file" "(^| )${file//./\\.}( |$)" "$scripts_cm"
done
if jq -e '.resources | length == 4' charts/delivery/files/vmss-app.json >/dev/null; then pass "vmss-app.json is an ARM template of four resources"; else fail "vmss-app.json is an ARM template of four resources"; fi
expect "the vmss custom data parameter is secure" '^securestring$' "$(jq -r '.parameters.customData.type' charts/delivery/files/vmss-app.json)"
if command -v cfn-lint >/dev/null; then
  if cfn-lint charts/delivery/files/eb-stack.yaml; then pass "cfn-lint accepts the aws-eb stack"; else fail "cfn-lint accepts the aws-eb stack"; fi
else
  echo "skip cfn-lint (not installed)"
fi

# target.sh: the Target must be of the step's kind, name its fields and use an Agent Runway deploy role.
target_json='{"kind":"aws-eb","name":"prod-eb","region":"ap-northeast-2","instanceSubnets":["subnet-a","subnet-b"],"deployRole":"arn:aws:iam::123456789012:role/agent-runway-target-deploy"}'
# Agent Runway sends the Target base64-encoded as target-b64, which the steps pass as TARGET_B64.
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
target() { (PROJECT=todo ENVIRONMENT=prod TARGET_KIND=aws-eb TARGET_B64=$(b64 "$1"); set -eu; . charts/delivery/files/target.sh; shift; "$@"); }
expect "target.sh joins a list field" '^subnet-a,subnet-b$' "$(target "$target_json" list instanceSubnets)"
# Instances in the load balancer's subnets (a VPC without NAT, such as the default VPC) need a public address.
expect "target.sh gives instances in the load balancer subnets a public address" '^true$' \
  "$(target '{"kind":"aws-eb","instanceSubnets":["subnet-b","subnet-a"],"loadBalancerSubnets":["subnet-a","subnet-b"]}' public_ip)"
expect "target.sh keeps instances in private subnets without a public address" '^false$' \
  "$(target '{"kind":"aws-eb","instanceSubnets":["subnet-p"],"loadBalancerSubnets":["subnet-a","subnet-b"]}' public_ip)"
fails "target.sh refuses a public address decision without load balancer subnets" "Target field loadBalancerSubnets must be a non-empty list" \
  target '{"kind":"aws-eb","instanceSubnets":["subnet-a"]}' public_ip
fails "target.sh refuses another kind" "is not of kind aws-eb" target '{"kind":"aws-eks"}' true
fails "target.sh refuses a missing field" "Target field vpcId is missing" target "$target_json" require name vpcId
fails "target.sh refuses another deploy role" "is not an Agent Runway Target deploy role" \
  target "${target_json/agent-runway-target-deploy/admin}" assume_target test
# assume_target sends the Target's externalId (a Target in another AWS account) only when the Target has one.
sts_dir=$(mktemp -d)
mkdir "$sts_dir/bin"
cat > "$sts_dir/bin/aws" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$STS_DIR/args"
printf '%s' '{"Credentials":{"AccessKeyId":"a","SecretAccessKey":"s","SessionToken":"t"}}'
STUB
chmod +x "$sts_dir/bin/aws"
sts() { rm -f "$sts_dir/args"; PATH="$sts_dir/bin:$PATH" STS_DIR=$sts_dir "$@" >/dev/null 2>&1 && cat "$sts_dir/args"; }
external_json=${target_json/\"region\"/\"externalId\":\"9d1c-ab=+,.@:/x\",\"region\"}
expect "assume_target sends the Target's externalId" ' --external-id 9d1c-ab=\+,\.@:/x ' "$(sts target "$external_json" assume_target test | paste -sd ' ' -)"
expect "assume_target keeps the session tags with an externalId" '^Key=delivery-project,Value=todo$' "$(sts target "$external_json" assume_target test)"
refuse "assume_target sends no externalId when the Target has none" '^--external-id$' "$(sts target "$target_json" assume_target test)"
expect "assume_target assumes the deploy role without an externalId" '^arn:aws:iam::123456789012:role/agent-runway-target-deploy$' "$(sts target "$target_json" assume_target test)"
fails "assume_target refuses an externalId with other characters" "is not an external ID" \
  target "${target_json/\"region\"/\"externalId\":\"a b\",\"region\"}" assume_target test
fails "assume_target refuses a one-character externalId" "is not an external ID" \
  target "${target_json/\"region\"/\"externalId\":\"a\",\"region\"}" assume_target test
fails "assume_target refuses an externalId that is not a string" "is not an external ID" \
  target "${target_json/\"region\"/\"externalId\":12345,\"region\"}" assume_target test
# azure_login signs in as the Target's deploy app with the projected token, then selects the Target's subscription.
cat > "$sts_dir/bin/az" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" >> "$STS_DIR/args"
STUB
chmod +x "$sts_dir/bin/az"
printf 'projected-token' > "$sts_dir/token"
azure_json='{"kind":"azure-vmss","tenantId":"b84c843a-4ece-4ef7-8788-372e1f232c0a","subscriptionId":"ce097188-9b76-44f9-8bbd-366ae73ade04","deployClientId":"9d46ecbc-80b8-467f-8e8c-85bd727d274f"}'
azure() { (PROJECT=todo ENVIRONMENT=prod TARGET_KIND=azure-vmss TARGET_B64=$(b64 "$1") AZURE_FEDERATED_TOKEN_FILE=${2:-$sts_dir/token}; set -eu; . charts/delivery/files/target.sh; azure_login); }
login_args=$(sts azure "$azure_json" | paste -sd ' ' -)
expect "azure_login signs in with the deploy app and the projected token" '^login --service-principal --username 9d46ecbc-80b8-467f-8e8c-85bd727d274f --tenant b84c843a-4ece-4ef7-8788-372e1f232c0a --federated-token projected-token ' "$login_args"
expect "azure_login selects the Target's subscription" ' account set --subscription ce097188-9b76-44f9-8bbd-366ae73ade04$' "$login_args"
fails "azure_login refuses a client ID that is not a UUID" "deployClientId is not a UUID" azure "${azure_json/9d46ecbc-80b8-467f-8e8c-85bd727d274f/x}"
fails "azure_login refuses a missing token file" "No projected service-account token" azure "$azure_json" "$sts_dir/missing"
fails "target.sh refuses an aws-eb Target in an azure-vmss step" "is not of kind azure-vmss" azure "$target_json"
rm -rf "$sts_dir"

# The instance type comes only from application.environment.instanceType (Agent Runway resolves the Project's size).
sized() { (APPLICATION=$1; target "$target_json" instance_type); }
expect "instance_type reads application.environment.instanceType" '^t4g\.small$' "$(sized '{"environment":{"instanceType":"t4g.small"}}')"
fails "instance_type refuses an application without an instance type" "environment.instanceType is missing" sized '{"environment":{}}'
fails "instance_type refuses a value that is not an instance type" "is not an instance type" sized '{"environment":{"instanceType":"t4g.small;id"}}'
rolled() { (APPLICATION=$1; target "$target_json" rollout); }
expect "rollout replaces instances only when the new ones are healthy by default" '^Immutable$' "$(rolled '{"environment":{}}')"
expect "rollout reads application.environment.rollout" '^AllAtOnce$' "$(rolled '{"environment":{"rollout":"all-at-once"}}')"
expect "rollout takes the explicit default" '^Immutable$' "$(rolled '{"environment":{"rollout":"immutable"}}')"
fails "rollout refuses another value" "must be immutable or all-at-once" rolled '{"environment":{"rollout":"AllAtOnce; id"}}'

# install_script writes the Target's installScript; no field gives an empty file.
script_dir=$(mktemp -d)
installed() { target "$1" install_script "$script_dir/install.sh" && cat "$script_dir/install.sh"; }
with_script() { jq -c --arg script "$1" '. + {installScript: $script}' <<<"$target_json"; }
if installed "$target_json" >/dev/null && [ ! -s "$script_dir/install.sh" ]; then
  pass "install_script writes nothing without installScript"; else fail "install_script writes nothing without installScript"; fi
expect "install_script writes the script unchanged" '^touch /tmp/x$' "$(installed "$(with_script "$(printf '#!/bin/bash\ntouch /tmp/x\n')")")"
expect "install_script accepts #!/bin/sh" '^#!/bin/sh$' "$(installed "$(with_script "$(printf '#!/bin/sh\ntrue\n')")")"
fails "install_script refuses another interpreter" "must start with #!/bin/bash or #!/bin/sh" installed "$(with_script "$(printf '#!/usr/bin/python3\npass\n')")"
fails "install_script refuses a script over 16 KiB" "exceeds 16 KiB" installed "$(with_script "#!/bin/bash
$(printf '#%.0s' $(seq 16374))")"
fails "install_script refuses a value that is not a string" "must be a string" installed "${target_json/\"region\"/\"installScript\":[1],\"region\"}"
rm -rf "$script_dir"

# Native bundle, secret references and output integrity are covered by test_native_artifacts.py.

expect "deploy refuses an image of another Project" 'is not an image of \$\{REGISTRY\}/\$\{PROJECT\} pinned by digest' "$(cat charts/delivery/files/app-deploy.yaml)"

# resource-sync writes only allowed kro instances of the environment's namespace.
kinds="RdsPostgres S3Bucket DynamoTable"
declared=$(mktemp -d)
check() {
  rm -rf "$declared"
  sh charts/delivery/files/check-resources.sh app-todo-dev "$kinds" "postgres valkey" "$declared" "# header" || return
  cat "$declared/resources.yaml"
}
rds='apiVersion: kro.run/v1alpha1
kind: RdsPostgres
metadata:
  name: main
spec:
  passwordSecret: {name: app-env, key: MAIN_PGPASSWORD}'
expect "an RdsPostgres instance is written" '^kind: RdsPostgres$' "$(check <<<"$rds" 2>&1)"
table='apiVersion: kro.run/v1alpha1
kind: DynamoTable
metadata:
  name: events
spec:
  partitionKey: pk'
bucket='apiVersion: kro.run/v1alpha1
kind: S3Bucket
metadata:
  name: files
spec:
  versioning: false'
all=$(check <<<"$(printf '%s\n---\n%s\n---\n%s' "$rds" "$table" "$bucket")" 2>&1)
expect "a DynamoTable instance is written" '^kind: DynamoTable$' "$all"
expect "an S3Bucket instance is written" '^kind: S3Bucket$' "$all"
fails "two kinds with one name are refused" "uniquely named" check <<<"$(printf '%s\n---\n%s' "$rds" "${table/name: events/name: main}")"
release='apiVersion: runway.agentops.clush.net/v1alpha1
kind: ChartRelease
metadata:
  name: db
  labels: {agentops.clush.net/resource: 0123abcd-0123-4123-8123-0123456789ab}
spec:
  chart: postgres
  version: 1.0.0
  values:
    passwordSecret: {key: DB_PGPASSWORD}
    persistence: {storageGiB: 5}'
check <<<"$(printf '%s\n---\n%s' "$rds" "$release")" >/dev/null
file=$(cat "$declared/resources/db.yaml")
expect "a ChartRelease is written as its values file" '^chart: postgres$' "$file"
expect "the values file pins the chart version" '^chartVersion: 1.0.0$' "$file"
expect "the values file names the Application" '^resourceId: 0123abcd0123412381230123456789ab$' "$file"
expect "the values file keeps the chart values" 'storageGiB: 5' "$file"
if grep -q ChartRelease "$declared/resources.yaml"; then fail "resources.yaml holds no ChartRelease"; else pass "resources.yaml holds no ChartRelease"; fi
fails "a repeated resource ID is refused" "ChartReleases of charts" check <<<"$(printf '%s\n---\n%s' "$release" "${release/name: db/name: db2}")"
fails "a chart outside the list is refused" "ChartReleases of charts" check <<<"${release/chart: postgres/chart: app}"
fails "the name app is refused" "ChartReleases of charts" check <<<"${release/name: db/name: app}"
fails "an image override is refused" "ChartReleases of charts" check <<<"${release/storageGiB: 5\}/storageGiB: 5\}
    image: \{repository: evil\}}"
fails "a chart version without a fixed number is refused" "ChartReleases of charts" check <<<"${release/version: 1.0.0/version: latest}"
fails "a ChartRelease of the earlier group is refused" "ChartReleases of charts" check <<<"${release/runway.agentops.clush.net/runway.opspresso.com}"
fails "a ChartRelease with only the earlier resource label is refused" "ChartReleases of charts" check <<<"${release/agentops.clush.net\/resource/opspresso.com\/resource}"
expect "a push that loses the GitHub ref lock is retried" 'cannot lock ref' "$(grep -E 'grep -qE' charts/delivery/files/commit.sh)"
# commit.sh's commit(): an empty SOURCE removes TARGET. An emptied environment directory stays with an empty
# resources.yaml (commit 1); PRUNE_EMPTY removes it only while it is still empty (commit 2).
gitops=$(mktemp -d)
commit_fn=$(sed -n '/^empty_environment() {/,/^}/p;/^commit() {/,/^}/p' charts/delivery/files/commit.sh)
gitops_commit() { (cd "$gitops" && SOURCE=$1 TARGET=$2 PRUNE_EMPTY=${3:-} SUBJECT=test BODY=test bash -c "$commit_fn"$'\n'"commit" >/dev/null 2>&1); }
gitops_prune() { gitops_commit "" "$1" 1; }
tracked() { git -C "$gitops" ls-files "$1"; }
clean() { [ -z "$(git -C "$gitops" status --porcelain)" ]; }
git -C "$gitops" init -q && git -C "$gitops" config user.email t@t && git -C "$gitops" config user.name t
mkdir -p "$gitops/projects/todo/dev/resources" && echo app > "$gitops/projects/todo/dev/app.yaml"
echo r > "$gitops/projects/todo/dev/resources/main.yaml" && echo h > "$gitops/projects/todo/dev/resources.yaml"
mkdir -p "$gitops/projects/solo/dev" && echo app > "$gitops/projects/solo/dev/app.yaml"
git -C "$gitops" add -A && git -C "$gitops" commit -qm init
gitops_commit "" projects/todo/dev/app.yaml
if [ ! -e "$gitops/projects/todo/dev/app.yaml" ] && [ -f "$gitops/projects/todo/dev/resources/main.yaml" ]; then pass "a removal keeps the resources"; else fail "a removal keeps the resources"; fi
if ! gitops_prune projects/todo/dev && [ -n "$(tracked projects/todo/dev/resources/main.yaml)" ]; then pass "cleanup keeps a directory that still has a resource"; else fail "cleanup keeps a directory that still has a resource"; fi
empty=$(mktemp -d) && mkdir "$empty/resources" && echo '# h' > "$empty/resources.yaml"
gitops_commit "$empty" projects/todo/dev
if [ -n "$(tracked projects/todo/dev/resources.yaml)" ] && [ -z "$(tracked projects/todo/dev/resources)" ] && clean; then
  pass "removing the last resource keeps the directory with an empty declaration"; else fail "removing the last resource keeps the directory with an empty declaration"; fi
gitops_commit "" projects/solo/dev/app.yaml
if [ -n "$(tracked projects/solo/dev/resources.yaml)" ] && [ -z "$(tracked projects/solo/dev/app.yaml)" ] && clean; then
  pass "removing the only app.yaml keeps the directory with an empty declaration"; else fail "removing the only app.yaml keeps the directory with an empty declaration"; fi
if gitops_commit "" projects/todo/dev/app.yaml; then fail "a repeated removal reports no change"; else pass "a repeated removal reports no change"; fi
# A deployment that raced in before cleanup: the directory stays.
echo app > "$gitops/projects/solo/dev/app.yaml" && git -C "$gitops" add -A && git -C "$gitops" commit -qm redeploy
if ! gitops_prune projects/solo/dev && [ -n "$(tracked projects/solo/dev/app.yaml)" ]; then pass "cleanup keeps a directory with app.yaml"; else fail "cleanup keeps a directory with app.yaml"; fi
printf '# h\nkind: RdsPostgres\n' > "$gitops/projects/solo/dev/resources.yaml" && rm "$gitops/projects/solo/dev/app.yaml"
git -C "$gitops" add -A && git -C "$gitops" commit -qm instance
if ! gitops_prune projects/solo/dev && [ -n "$(tracked projects/solo/dev/resources.yaml)" ]; then pass "cleanup keeps a directory whose resources.yaml declares an instance"; else fail "cleanup keeps a directory whose resources.yaml declares an instance"; fi
if gitops_prune projects/todo/dev && [ ! -e "$gitops/projects/todo/dev" ] && clean; then pass "cleanup removes an empty environment directory and commits"; else fail "cleanup removes an empty environment directory and commits"; fi
if gitops_prune projects/todo/dev; then fail "a repeated cleanup reports no change"; else pass "a repeated cleanup reports no change"; fi
rm -rf "$gitops" "$empty"
# live: lingering objects (also while deleting) keep the directory without failing; an API error fails the step.
template_script() { python3 -c 'import sys, yaml; t = {x["name"]: x for x in yaml.safe_load(open("charts/delivery/files/env-cleanup.yaml"))["spec"]["templates"]}; print(t[sys.argv[1]]["container"]["args"][0])' "$1"; }
live_script=$(template_script live)
stub=$(mktemp -d)
live() { # live <empty> <kubectl output> <kubectl exit>: prints the live result, or "error"
  printf '#!/bin/sh\nprintf "%%s" "%s"\nexit %s\n' "$2" "$3" > "$stub/kubectl" && chmod +x "$stub/kubectl"
  rm -f "$stub/live"
  if PATH="$stub:$PATH" PROJECT=todo ENVIRONMENT=dev EMPTY=$1 RESOURCE_KINDS="RdsPostgres S3Bucket DynamoTable" \
    sh -euc "${live_script//\/tmp\/live/$stub/live}" >/dev/null 2>&1; then cat "$stub/live"; else echo error; fi
}
expect "live: a deleting S3Bucket keeps the directory and succeeds" '^true$' "$(live true 's3bucket.kro.run/assets' 0)"
expect "live: a chart PVC keeps the directory" '^true$' "$(live true 'persistentvolumeclaim/data-cache-0' 0)"
expect "live: an empty namespace lets prune run" '^false$' "$(live true '' 0)"
expect "live: an API error fails the step" '^error$' "$(live true '' 1)"
expect "live: a sync that still declares resources skips prune" '^true$' "$(live false '' 0)"
rm -rf "$stub"
# scan: only directories that declare nothing are candidates.
scan_repo=$(mktemp -d)
mkdir -p "$scan_repo/projects/live/dev/resources" "$scan_repo/projects/gone/prod" "$scan_repo/projects/app/dev" "$scan_repo/projects/rds/dev"
echo r > "$scan_repo/projects/live/dev/resources/cache.yaml" && echo '# h' > "$scan_repo/projects/live/dev/resources.yaml"
printf '# h\n---\n' > "$scan_repo/projects/gone/prod/resources.yaml"
echo app > "$scan_repo/projects/app/dev/app.yaml"
printf '# h\nkind: RdsPostgres\n' > "$scan_repo/projects/rds/dev/resources.yaml"
scan_script=$(template_script scan)
scan_script=$(sed "1s|^git clone .*|cp -R '$scan_repo' '$scan_repo.work'|" <<<"$scan_script")
scan_script=${scan_script//\/tmp\/gitops/$scan_repo.work}
scan_script=${scan_script//\/tmp\/environments.json/$scan_repo.json}
GITOPS_BRANCH=main GITOPS_REPOSITORY=x sh -euc "$scan_script" >/dev/null
expect "scan lists only an environment that declares nothing" '^\[\{"project":"gone","environment":"prod"\}\]$' "$(cat "$scan_repo.json")"
rm -rf "$scan_repo" "$scan_repo.work" "$scan_repo.json"
fails "an empty manifest is refused" "manifest is empty" check </dev/null
fails "a manifest of empty documents is refused" "no document" check <<<"$(printf -- '---\n# none\n')"
# Agent Runway's zero-resource manifest, decoded the way the write step decodes the parameter.
EMPTY_LIST='{"apiVersion":"v1","kind":"List","items":[]}'
if out=$(printf '%s' "$EMPTY_LIST" | base64 | tr -d '\n' | base64 -d | check 2>&1) && [ "$out" = "# header" ] && [ -z "$(ls "$declared/resources")" ]; then
  pass "Agent Runway's empty List removes every resource"; else fail "Agent Runway's empty List removes every resource ($out)"; fi
fails "a List with items is refused" "only be the single document" check <<<'{"apiVersion":"v1","kind":"List","items":[{"kind":"Secret"}]}'
fails "a List with other fields is refused" "only be the single document" check <<<'{"apiVersion":"v1","kind":"List","items":[],"metadata":{}}'
fails "a List of another apiVersion is refused" "only be the single document" check <<<'{"apiVersion":"v2","kind":"List","items":[]}'
fails "an empty List next to a resource is refused" "only be the single document" check <<<"$(printf '%s\n---\n%s' "$EMPTY_LIST" "$rds")"
fails "an empty JSON array is refused" "uniquely named" check <<<'[]'
long=$(printf 'a%.0s' $(seq 50))
expect "a 50-character name is written" "name: ${long}$" "$(check <<<"${rds/name: main/name: ${long}}" 2>&1)"
fails "a 51-character name is refused" "uniquely named" check <<<"${rds/name: main/name: ${long}b}"
fails "a name that ends with a hyphen is refused" "uniquely named" check <<<"${rds/name: main/name: main-}"
fails "another kind is refused" "kinds \[RdsPostgres S3Bucket DynamoTable\]" check <<<"$(printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: x\n')"
fails "another API group is refused" "kinds \[RdsPostgres S3Bucket DynamoTable\]" check <<<"${rds/kro.run/rds.services.k8s.aws}"
fails "another namespace is refused" "namespace app-todo-dev" check <<<"${rds/name: main/name: main
  namespace: app-other-dev}"
fails "a duplicate name is refused" "uniquely named" check <<<"$(printf '%s\n---\n%s' "$rds" "$rds")"
fails "a manifest that is not YAML is refused" "" check <<<"kind: [unclosed"

# charts/ci: the GitHub webhook, Sensors and verify WorkflowTemplates of agent* repository CI.
ci_set=(--namespace agent-ci --set hooks.host=ci-hooks.example.dev --set 'apiServer.cidrs={172.20.0.1/32}'
  --set scratchRegistry=123456789012.dkr.ecr.ap-northeast-2.amazonaws.com/agent-ci
  --set release.registry=123456789012.dkr.ecr.ap-northeast-2.amazonaws.com/agent-forge
  --set release.secretsRoleArn=arn:aws:iam::123456789012:role/agent-release-secrets
  --set githubApp.id=123456 --set githubApp.installationId=7654321 --set githubApp.workflowsUrl=https://workflows.example.dev
  --set githubApp.secretsRoleArn=arn:aws:iam::123456789012:role/agent-release-github-app)
ci=$(helm template ci charts/ci "${ci_set[@]}")
fails "the CI webhook host is required" "hooks.host is required" \
  helm template ci charts/ci "${ci_set[@]}" --set hooks.host=
fails "the CI API server address is required" "apiServer.cidrs is required" \
  helm template ci charts/ci "${ci_set[@]}" --set 'apiServer.cidrs=null'
fails "a Docker repository needs the scratch registry" "scratchRegistry is required" \
  helm template ci charts/ci "${ci_set[@]}" --set scratchRegistry=
fails "a repository without a verify WorkflowTemplate is refused" "files/other-verify.yaml is missing" \
  helm template ci charts/ci "${ci_set[@]}" \
  --set 'repositories[0].owner=opspresso' --set 'repositories[0].name=other' --set 'repositories[0].checkoutKeyKey=/k8s/x'
fails "the release needs its secrets role" "release.secretsRoleArn is required" \
  helm template ci charts/ci "${ci_set[@]}" --set release.secretsRoleArn=
fails "the release secrets role is the one the store policy pins" "must name role agent-release-secrets" \
  helm template ci charts/ci "${ci_set[@]}" --set release.secretsRoleArn=arn:aws:iam::123456789012:role/other
fails "the App key role is the one the store policy pins" "must name role agent-release-github-app" \
  helm template ci charts/ci "${ci_set[@]}" --set githubApp.secretsRoleArn=arn:aws:iam::123456789012:role/agent-release-secrets
# A YAML number in a values file reaches Helm as a float, as --set-json gives it.
numeric_set=(); for arg in "${ci_set[@]}"; do case $arg in githubApp.id=*|githubApp.installationId=*) unset 'numeric_set[${#numeric_set[@]}-1]' ;; *) numeric_set+=("$arg") ;; esac; done
numeric_ids=$(helm template ci charts/ci "${numeric_set[@]}" --set-json githubApp.id=6177705 --set-json githubApp.installationId=191902836 \
  | yq 'select(.metadata.name == "ci-github-app") | .data.id + " " + .data.installation-id')
same "App IDs given as YAML numbers render as decimal strings" "6177705 191902836" "$numeric_ids"
fails "an App ID that is not a positive integer is refused" "githubApp.id must be a positive integer" \
  helm template ci charts/ci "${ci_set[@]}" --set-string githubApp.id=12a
# int64 truncates a fraction and saturates past 2^63; neither may pass as another ID.
fails "an App ID with a fraction is refused, not truncated" "githubApp.id must be a positive integer" \
  helm template ci charts/ci "${numeric_set[@]}" --set-json githubApp.id=6177705.5 --set-json githubApp.installationId=191902836
fails "an App ID past int64 is refused, not saturated" "githubApp.installationId must be a positive integer" \
  helm template ci charts/ci "${numeric_set[@]}" --set-json githubApp.id=6177705 --set-json githubApp.installationId=1e20
fails "the release publishes to the ECR repository agent-forge only" "release.registry must be" \
  helm template ci charts/ci "${ci_set[@]}" --set release.registry=123456789012.dkr.ecr.ap-northeast-2.amazonaws.com/agent-ci
fails "the release has no publish mode yet" "release.mode must be off or dry" \
  helm template ci charts/ci "${ci_set[@]}" --set release.mode=publish
# $1 without policy agent-release-secret-stores, which renders whatever the release mode.
without_store_pin() { python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d and d["metadata"]["name"] != "agent-release-secret-stores"]
print(yaml.safe_dump_all(docs))' <<<"$1"; }
no_registry=$(helm template ci charts/ci "${ci_set[@]}" --set release.registry=)
mode_off=$(helm template ci charts/ci "${ci_set[@]}" --set release.mode=off)
refuse "nothing of the release renders before argocd-env-addons passes its registry" 'agent-release' "$(without_store_pin "$no_registry")"
refuse "nothing of the release renders in mode off" 'agent-release' "$(without_store_pin "$mode_off")"
expect "the SecretStore pin renders before the registry, since the role outlives the release" \
  '^  name: agent-release-secret-stores$' "$no_registry"
expect "the SecretStore pin renders in mode off" '^  name: agent-release-secret-stores$' "$mode_off"
refuse "commit status and the sandbox pins render only with both App IDs" 'ci-status|(^|[^-/])release-github-app|name: agent-release-github-app|sandbox-pins' \
  "$(helm template ci charts/ci "${ci_set[@]}" --set githubApp.installationId=)"
refuse "Helm leaves no template of its own in charts/ci" '\{\{ *\.' "$ci"
expect "the webhook is served on its host" '"ci-hooks.example.dev"' "$ci"
expect "the webhook secret comes from Secrets Manager" 'key: "/k8s/common/agent-ci-github-webhook-secret"' "$ci"
expect "the checkout key of agent-plugins comes from Secrets Manager" 'key: "/k8s/common/agent-ci-checkout/agent-plugins"' "$ci"
expect "the checkout keys of agent-forge and agent-models come from Secrets Manager" \
  'key: "/k8s/common/agent-ci-checkout/agent-models"' "$ci"
expect "verify Pods reach the API server on 443" 'cidr: 172.20.0.1/32' "$ci"
# Every line that is not "ok" fails, a Python traceback included.
while IFS= read -r line; do
  case "$line" in "ok   "*) pass "${line#ok   }" ;; *) fail "${line#FAIL }" ;; esac
done < <(python3 scripts/ci_contract.py <<<"$ci" 2>&1 || true)
# Each change below breaks one rule of the trust boundary; the contract must refuse it.
contract_refuses() { fails "the contract refuses $1" "FAIL .*$2" python3 scripts/ci_contract.py <<<"$3"; }
contract_refuses "a branch name without its filter" "cannot match a brace" "$(grep -v 'path: body.pull_request.head.ref' <<<"$ci")"
contract_refuses "a branch name filter that admits braces" "cannot match a brace" \
  "$(sed 's|"^\[A-Za-z0-9._/-\]{1,255}\$"|"^.+$"|' <<<"$ci")"
contract_refuses "a pull request number without its filter" "cannot match a brace" "$(grep -v 'path: body.number' <<<"$ci")"
contract_refuses "Sandbox Pods with other volume types" "emptyDir volumes only" \
  "$(sed 's/object.spec.volumes.all(v, has(v.emptyDir))/true/' <<<"$ci")"
contract_refuses "ServiceAccount tokens longer than an hour" "one hour at most" \
  "$(sed 's/expirationSeconds <= 3600/expirationSeconds <= 86400/' <<<"$ci")"
contract_refuses "ResourceQuotas of any name from the check" "sandbox-count only" \
  "$(sed "s/|| object.metadata.name == 'sandbox-count'/|| true/" <<<"$ci")"
contract_refuses "token Pods kept after they fail" "Pod deleted when it ends" \
  "$(sed 's/strategy: OnPodCompletion/strategy: OnPodSuccess/' <<<"$ci")"
contract_refuses "the Docker step on a shared NodePool" "on NodePool ci-docker" \
  "$(sed 's|karpenter.sh/nodepool: ci-docker|karpenter.sh/nodepool: gha-runners|' <<<"$ci")"
contract_refuses "a task result policy without the Docker namespace" "covers every Workflow namespace" \
  "$(sed '/^            - agent-ci-docker$/d' <<<"$ci")"
contract_refuses "a task result policy that admits output artifacts" "refuses double braces" \
  "$(sed 's/|| size(object.outputs.artifacts) == 0/|| true/' <<<"$ci")"
contract_refuses "a task result policy that admits braces" "refuses double braces" \
  "$(sed "s/!s.contains('{{') \&\& !s.contains('}}')/true/" <<<"$ci")"
contract_refuses "a task result policy that misses patches" "every create and update of a task result" \
  "$(sed '/resources: \[workflowtaskresults\]/{n;s/\[CREATE, UPDATE\]/[CREATE]/;}' <<<"$ci")"
contract_refuses "a status Sensor that runs as ci-sensor" "the Sensor runs as ci-status-sensor" \
  "$(sed 's/serviceAccountName: ci-status-sensor/serviceAccountName: ci-sensor/' <<<"$ci")"
contract_refuses "a status dependency without its commit filter" "with a full commit SHA" \
  "$(python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] == "Sensor" and d["metadata"]["name"] == "ci-status":
        data = d["spec"]["dependencies"][0]["filters"]["data"]
        data[:] = [f for f in data if "sha" not in f["path"]]
print(yaml.safe_dump_all(docs, sort_keys=False))' <<<"$ci")"
contract_refuses "a status EventSource that replays started Workflows" "sends one ADD when a verify Workflow starts" \
  "$(sed 's/afterStart: true/afterStart: false/' <<<"$ci")"
contract_refuses "a status EventSource that drops a result across its restart" "sends one ADD when a verify Workflow starts" \
  "$(sed 's/afterStart: false/afterStart: true/' <<<"$ci")"
contract_refuses "a status EventSource that prefers a Spot node" "sends one ADD when a verify Workflow starts" \
  "$(python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] == "EventSource" and d["metadata"]["name"] == "ci-workflows":
        d["spec"]["template"]["affinity"]["nodeAffinity"]["preferredDuringSchedulingIgnoredDuringExecution"][0]["preference"]["matchExpressions"][0]["values"] = ["general"]
print(yaml.safe_dump_all(docs, sort_keys=False))' <<<"$ci")"
contract_refuses "an EventBus that may put two replicas on one node" "one JetStream replica per node" \
  "$(python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] == "EventBus":
        term = d["spec"]["jetstream"]["affinity"]["podAntiAffinity"].pop("requiredDuringSchedulingIgnoredDuringExecution")[0]
        d["spec"]["jetstream"]["affinity"]["podAntiAffinity"]["preferredDuringSchedulingIgnoredDuringExecution"] = [{"weight": 100, "podAffinityTerm": term}]
print(yaml.safe_dump_all(docs, sort_keys=False))' <<<"$ci")"
contract_refuses "a status EventSource that sends every update" "sends one ADD when a verify Workflow starts" \
  "$(sed 's/eventTypes: \[ADD\]/eventTypes: [ADD, UPDATE]/' <<<"$ci")"
contract_refuses "a completed source without the completed label" "sends one ADD when a verify Workflow starts" \
  "$(sed '/key: workflows.argoproj.io\/completed/d' <<<"$ci")"
contract_refuses "a status dependency that takes any repository" "of exactly a repository of that namespace" \
  "$(sed 's|- "^opspresso/agent-forge\$"|- "^opspresso/[a-z-]+$"|' <<<"$ci")"
contract_refuses "a status dependency that takes any verify template" "of exactly a repository of that namespace" \
  "$(sed 's|- "^agent-plugins-verify\$"|- "^[a-z0-9-]+-verify$"|' <<<"$ci")"
contract_refuses "a Sensor account that may patch verify Workflows" "ci-sensor only creates" \
  "$(sed '/^  name: ci-sensor$/,/^---/s/verbs: \[create\]/verbs: [create, patch]/' <<<"$ci")"
contract_refuses "a step account bound to ClusterRole edit in a verify namespace" "none but the webhook Sensor's ci-sensor" \
  "$(printf '%s\n---\n%s\n' "$ci" 'apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: ci-verify-edit, namespace: agent-ci}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: edit}
subjects: [{kind: ServiceAccount, name: ci-verify, namespace: agent-ci}]')"
contract_refuses "status Workflows kept for a week" "kept 10 minutes after success" \
  "$(sed 's/secondsAfterSuccess: 600$/secondsAfterSuccess: 3600/' <<<"$ci")"
contract_refuses "the App key for the build too" "goes to the ServiceAccounts that need it" \
  "$(sed "s/'release-github-app': \['ci-status', 'ci-release-propose'\]/'release-github-app': ['ci-status', 'ci-release-propose', 'ci-release-build']/" <<<"$ci")"
contract_refuses "a watch Role that reads Pods" "ci-watch: get, list, watch on Workflows" \
  "$(sed '/^  name: ci-watch$/,/^---/s/resources: \[workflows\]/resources: [workflows, pods]/' <<<"$ci")"
contract_refuses "a Role in agent-ci outside the Argo API" "no Pod here reaches another Pod's token" \
  "$(sed '/^  name: ci-watch$/,/^---/s/apiGroups: \[argoproj.io\]/apiGroups: [""]/' <<<"$ci")"
# $ci with each WorkflowTemplate step t for which the Python expression $1 holds changed by the statements in $2.
# d is the step's WorkflowTemplate and steps lists the step's containers. JSON copies share nothing, so a change reaches no YAML alias of another step.
change_steps() {
  python3 -c '
import json, sys, yaml
docs = [json.loads(json.dumps(d)) for d in yaml.safe_load_all(sys.stdin) if d]
for d in (d for d in docs if d["kind"] == "WorkflowTemplate"):
    for t in d["spec"]["templates"]:
        if "container" in t and eval(sys.argv[1]):
            steps = t.get("initContainers", []) + [t["container"]]
            exec(sys.argv[2])
print(yaml.safe_dump_all(docs, sort_keys=False))' "$1" "$2" <<<"$ci"
}
contract_refuses "the API token in the container with the App key" "the App key reaches the post init container only" \
  "$(change_steps 'd["metadata"]["name"] == "ci-status"' 't["initContainers"][1]["volumeMounts"].append(dict(t["initContainers"][0]["volumeMounts"][1]))')"
# Argo copies the mounts of the main container into the wait container: the App key stays in an init container.
contract_refuses "the App key in the status main container, which the wait container copies" "the App key reaches the post init container only" \
  "$(change_steps 'd["metadata"]["name"] == "ci-status"' 't["container"]["volumeMounts"] = [{"name": "github-app", "mountPath": "/github-app", "readOnly": True}]')"
contract_refuses "a status main container with a volume, which the wait container copies" "and the main container, whose mounts Argo copies" \
  "$(change_steps 'd["metadata"]["name"] == "ci-status"' 't["container"]["volumeMounts"] = [{"name": "work", "mountPath": "/work", "readOnly": True}]')"
contract_refuses "a status run without its commit mutex" "one Workflow per commit at a time" \
  "$(change_steps 'd["metadata"]["name"] == "ci-status"' 'd["spec"].pop("synchronization")')"
pins_step() { change_steps "d[\"metadata\"][\"name\"] == \"agent-forge-sandbox-pins\" and t[\"name\"] == \"$1\"" "$2"; }
contract_refuses "the deploy key in the pins update" "with emptyDir and claim volumes only" \
  "$(pins_step update 't["container"]["volumeMounts"].append({"name": "checkout-key", "mountPath": "/k"})')"
contract_refuses "the App key in the pins fetch" "the App key reaches the propose init container only" \
  "$(pins_step fetch 't["volumes"].append({"name": "github-app", "secret": {"secretName": "release-github-app"}})')"
# propose mounts the claims of the update node: the kernel that parses them is that of a new ci-release node of its own.
contract_refuses "a pins propose on core-2c, whose kernel would parse the update node's claims" "on a new ci-release node of its own" \
  "$(pins_step propose 't["nodeSelector"] = {"kubernetes.io/arch": "arm64"}; t["tolerations"] = [{"key": "opspresso.com/tier", "operator": "Equal", "value": "core", "effect": "NoSchedule"}]; t["affinity"] = {"nodeAffinity": {"requiredDuringSchedulingIgnoredDuringExecution": {"nodeSelectorTerms": [{"matchExpressions": [{"key": "karpenter.sh/nodepool", "operator": "In", "values": ["core-2c"]}]}]}}}')"
contract_refuses "a pins propose on a node that other runs share" "on a new ci-release node of its own" \
  "$(pins_step propose 't["nodeSelector"]["node-restriction.kubernetes.io/ci-release-run"] = "shared"')"
contract_refuses "a pins propose that also tolerates the ci-docker taint" "on a new ci-release node of its own" \
  "$(pins_step propose 't["tolerations"].append({"key": "opspresso.com/ci-docker", "operator": "Exists"})')"
contract_refuses "the pins fetch, with its deploy key, on a ci-release node" "a step on NodePool ci-release runs as ci-release-build" \
  "$(pins_step fetch 't.pop("affinity"); t["nodeSelector"] = {"karpenter.sh/nodepool": "ci-release", "node-restriction.kubernetes.io/ci-release-run": "{{pod.name}}"}; t["tolerations"] = [{"key": "opspresso.com/ci-release", "operator": "Equal", "value": "true", "effect": "NoSchedule"}]')"
contract_refuses "a propose that leaves no failure message after podGC" "leaves its last log lines as the step message" \
  "$(pins_step propose 't["initContainers"][0].pop("terminationMessagePolicy")')"
contract_refuses "the App key in the pins update, which runs repository code" "with emptyDir and claim volumes only" \
  "$(pins_step update 't["volumes"].append({"name": "github-app", "secret": {"secretName": "release-github-app"}}); t["container"]["volumeMounts"].append({"name": "github-app", "mountPath": "/github-app"})')"
contract_refuses "a propose init container that mirrors the main container's mounts" "the App key reaches the propose init container only" \
  "$(pins_step propose 't["initContainers"][0]["mirrorVolumeMounts"] = True')"
contract_refuses "a post init container that mirrors the main container's mounts" "the App key reaches the post init container only" \
  "$(change_steps 'd["metadata"]["name"] == "ci-status"' 't["initContainers"][1]["mirrorVolumeMounts"] = True')"
# The run label value is the Pod name: a longer CronWorkflow name makes the propose Pod name longer than a label value.
contract_refuses "a CronWorkflow name that makes a Pod name longer than 63 characters" "the Pod name, the run label value, has 63 characters at most" \
  "$(sed '/^kind: CronWorkflow$/,/^spec:/s/^  name: agent-forge-sandbox-pins$/  name: agent-forge-sandbox-pins-every-day/' <<<"$ci")"
contract_refuses "the App key in the pins main container, which the wait container copies" "the App key reaches the propose init container only" \
  "$(pins_step propose 't["container"]["volumeMounts"] = [t["initContainers"][0]["volumeMounts"].pop(3)]')"
contract_refuses "a pins main container with a volume, which the wait container copies" "and the main container, whose mounts Argo copies" \
  "$(pins_step propose 't["container"]["volumeMounts"] = [{"name": "work", "mountPath": "/work"}]')"
contract_refuses "a pins update that can change the source" "update reads the source and writes the pins" \
  "$(pins_step update 't["container"]["volumeMounts"][1].pop("readOnly")')"
contract_refuses "the checkout key for the build too" "goes to the ServiceAccounts that need it" \
  "$(sed "s/\['ci-release-gate', 'ci-release-fetch'\]/['ci-release-gate', 'ci-release-fetch', 'ci-release-build']/" <<<"$ci")"
contract_refuses "a CronWorkflow that runs two at a time" "the only CronWorkflow starts the sandbox pins" \
  "$(sed 's/^  concurrencyPolicy: Forbid$/  concurrencyPolicy: Allow/' <<<"$ci")"
kube='t.get("serviceAccountName") == "ci-forge-kube"'
# The chart before the token volume: automountServiceAccountToken: true, which Argo leaves out of the Pod.
automount_only=$(change_steps "$kube" '
t["automountServiceAccountToken"] = True
t["volumes"] = [v for v in t.get("volumes", []) if v["name"] != "kube-api"]
for c in steps:
    c["volumeMounts"] = [m for m in c.get("volumeMounts", []) if m["name"] != "kube-api"]')
contract_refuses "ci-forge-kube steps that set automountServiceAccountToken: true" "which Argo never writes as true" "$automount_only"
contract_refuses "ci-forge-kube steps without a token volume" "token reaches each container but checkout" "$automount_only"
contract_refuses "a ci-forge-kube container without the token" "token reaches each container but checkout" \
  "$(change_steps "$kube" 't["container"]["volumeMounts"] = [m for m in t["container"]["volumeMounts"] if m["name"] != "kube-api"]')"
contract_refuses "the ci-forge-kube token in a checkout container" "token reaches each container but checkout" \
  "$(change_steps "$kube" '[c.setdefault("volumeMounts", []).append({"name": "kube-api", "mountPath": "/var/run/secrets/kubernetes.io/serviceaccount"}) for c in steps if c.get("name", "").startswith("checkout")]')"
contract_refuses "a ci-forge-kube token of more than an hour" "token reaches each container but checkout" \
  "$(change_steps "$kube" '[x["serviceAccountToken"].update(expirationSeconds=7200) for v in t["volumes"] for x in v.get("projected", {}).get("sources", []) if "serviceAccountToken" in x]')"
contract_refuses "a ServiceAccount token in a ci-verify step" "checks: mounts no ServiceAccount token" \
  "$(change_steps 't["name"] == "checks"' 't.setdefault("volumes", []).append({"name": "token", "projected": {"sources": [{"serviceAccountToken": {"path": "token"}}]}})')"
token_mount='{"mountPath": "/var/run/secrets/kubernetes.io/serviceaccount", "name": "token"}'
contract_refuses "a Workflow-level ServiceAccount token" "no Workflow-level volume projects a ServiceAccount token" \
  "$(change_steps 't["name"] == "checks"' 'd["spec"]["volumes"].append({"name": "token", "projected": {"sources": [{"serviceAccountToken": {"path": "token"}}]}}); t["container"]["volumeMounts"].append('"$token_mount"')')"
contract_refuses "a second, longer ci-forge-kube token in the checkout container" "token reaches each container but checkout" \
  "$(change_steps "$kube" 't["volumes"].append({"name": "token", "projected": {"sources": [{"serviceAccountToken": {"path": "token"}}]}}); [c.setdefault("volumeMounts", []).append('"$token_mount"') for c in steps if c.get("name", "").startswith("checkout")]')"
contract_refuses "a release Sensor that starts on a moved tag" "a new tag only" "$(grep -v 'path: body.created' <<<"$ci")"
contract_refuses "a release Sensor for any tag" "release tags only" \
  "$(sed '/path: body.ref, .*refs\/tags/s|value: \[.*\]|value: ["^refs/tags/[a-z0-9.]+$"]|' <<<"$ci")"
contract_refuses "the release build on the pull request NodePool" "on NodePool ci-release" \
  "$(sed 's|karpenter.sh/nodepool: ci-release|karpenter.sh/nodepool: ci-docker|' <<<"$ci")"
contract_refuses "a ServiceAccount token in the release build" "build: mounts no ServiceAccount token" \
  "$(change_steps 't["name"] == "build"' 't["volumes"].append({"name": "token", "projected": {"sources": [{"serviceAccountToken": {"path": "token"}}]}})')"
contract_refuses "a release secret through the ClusterSecretStore" "through the SecretStore of that secret" \
  "$(sed '/name: release-checkout-agent-forge$/,/name: agent-release$/{s/kind: SecretStore/kind: ClusterSecretStore/;s/name: agent-release$/name: secrets-manager/;}' <<<"$ci")"
contract_refuses "the release SecretStore in a namespace that runs pull request code" "SecretStore exists only in the release namespace" \
  "$(sed '/^kind: SecretStore$/,/^spec:/s/namespace: agent-release/namespace: agent-ci-docker/' <<<"$ci")"
contract_refuses "a release gate that may create Workflows" "reads Workflows only" \
  "$(sed '/name: ci-release-gate$/,/verbs:/s/verbs: \[get, list, watch\]/verbs: [get, list, watch, create]/' <<<"$ci")"
contract_refuses "a task result policy without the release namespace" "covers every Workflow namespace" \
  "$(sed '/^            - agent-release$/d' <<<"$ci")"
contract_refuses "releases that run at the same time" "one release at a time" \
  "$(sed '/^  name: agent-forge-release$/,/^  podGC:/{/^  synchronization:$/,/- name: agent-forge-release$/d;}' <<<"$ci")"
contract_refuses "a release hint without its full-SHA filter" "hint comes from fields filtered as full SHAs" \
  "$(grep -v 'path: body.after, type: string' <<<"$ci")"
contract_refuses "the release build as the gate's account" "the build as ci-release-build" \
  "$(change_steps 't["name"] == "build"' 't["serviceAccountName"] = "ci-release-gate"')"
contract_refuses "a release step that reads another step output" "no step reads or declares a step output" \
  "$(change_steps 't["name"] == "build"' 't["container"]["env"].append({"name": "X", "value": "{{tasks.gate.outputs.parameters.version}}"})')"
contract_refuses "the deploy key in the release build" "with emptyDir and claim volumes only" \
  "$(change_steps 't["name"] == "build"' 't["container"]["volumeMounts"].append({"name": "checkout-key", "mountPath": "/k"})')"
contract_refuses "a Secret in the env of a release step" "no container reads a Secret through env" \
  "$(change_steps 't["name"] == "gate"' 't["container"]["env"].append({"name": "K", "valueFrom": {"secretKeyRef": {"name": "release-checkout-agent-forge", "key": "key"}}})')"
contract_refuses "a release gate that may run on a CI node" "runs only on NodePool core-2c" \
  "$(change_steps 't["name"] == "gate"' 't.pop("affinity")')"
contract_refuses "a release gate on NodePool general, which runs tenant apps" "runs only on NodePool core-2c" \
  "$(change_steps 't["name"] == "gate"' 't["affinity"]["nodeAffinity"]["requiredDuringSchedulingIgnoredDuringExecution"]["nodeSelectorTerms"][0]["matchExpressions"][0]["values"] = ["core-2c", "general"]')"
contract_refuses "a release gate that also tolerates the ci-docker taint" "a step on NodePool ci-release runs as ci-release-build" \
  "$(change_steps 't["name"] == "gate"' 't["tolerations"].append({"key": "opspresso.com/ci-docker", "operator": "Exists"})')"
contract_refuses "a release Pod policy that accepts a NotIn list again" "allows NodePool core-2c only" \
  "$(sed "s/e.operator == 'In'/e.operator == 'NotIn'/" <<<"$ci")"
contract_refuses "a RoleBinding for the release build" "no RoleBinding names ci-release-build" \
  "$(sed '/^  name: ci-executor$/,/^---/s/    name: ci-release$/    name: ci-release-build/' <<<"$ci")"
contract_refuses "a Role that reads release Secrets" "no Role reads Secrets" \
  "$(sed '/^  name: ci-executor$/,/^---/s/resources: \[workflowtaskresults\]/resources: [workflowtaskresults, secrets]/' <<<"$ci")"
contract_refuses "a release Pod policy that only warns" "agent-release-pods: denies, and fails closed" \
  "$(sed '/^  policyName: agent-release-pods$/,/^---/s/validationActions: \[Deny\]/validationActions: [Warn]/' <<<"$ci")"
contract_refuses "a release Pod policy that ignores a toleration of every taint" "or every taint, or selects ci-release" \
  "$(sed "s/: (has(t.operator) \&\& t.operator == 'Exists')))/: false))/" <<<"$ci")"
contract_refuses "a release Workflow policy that lets argo retry run a finished Workflow" "a finished Workflow stays finished" \
  "$(python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] == "ValidatingAdmissionPolicy" and d["metadata"]["name"] == "agent-release-workflows":
        d["spec"]["validations"].pop()
print(yaml.safe_dump_all(docs))' <<<"$ci")"
contract_refuses "a release build without a node of its own" "on a node of its own" \
  "$(change_steps 't["name"] == "build"' 't["nodeSelector"].pop("node-restriction.kubernetes.io/ci-release-run")')"
contract_refuses "a pins update on a node that other runs share" "on a node of its own" \
  "$(pins_step update 't["nodeSelector"]["node-restriction.kubernetes.io/ci-release-run"] = "shared"')"
contract_refuses "a pins update on a run label that a kubelet can write" "on a node of its own" \
  "$(pins_step update 'v = t["nodeSelector"].pop("node-restriction.kubernetes.io/ci-release-run"); t["nodeSelector"]["opspresso.com/ci-release-run"] = v')"
contract_refuses "a release Pod policy without the node of its own" "repository code on a used node" \
  "$(sed '/variables.credentialFree || variables.ownNode/d' <<<"$ci")"
contract_refuses "a release Pod policy that accepts any run value" "the run label equal to its Pod name" \
  "$(sed "s/\['node-restriction.kubernetes.io\/ci-release-run'\] == object.metadata.name/['node-restriction.kubernetes.io\/ci-release-run'] != ''/" <<<"$ci")"
contract_refuses "a release Pod policy that admits any account's credential on its own ci-release node" "the one credential Pod on a CI node is ci-release-propose" \
  "$(sed "s/object.spec.serviceAccountName == 'ci-release-propose'/object.spec.serviceAccountName != ''/" <<<"$ci")"
contract_refuses "a release Pod policy that lets propose share a node" "the one credential Pod on a CI node is ci-release-propose" \
  "$(sed 's/&& variables.onRelease && variables.ownNode$/\&\& variables.onRelease/' <<<"$ci")"
contract_refuses "a release Pod policy that lets propose off NodePool ci-release" "the one credential Pod on a CI node is ci-release-propose" \
  "$(sed 's/&& variables.onRelease && variables.ownNode$/\&\& variables.ownNode/' <<<"$ci")"
contract_refuses "a release Pod policy that lets propose tolerate any taint" "the one credential Pod on a CI node is ci-release-propose" \
  "$(sed "s/((t.key == 'opspresso.com\/ci-release' \&\& /((t.key != '' \&\& /" <<<"$ci")"
# propose is admitted only on its own ci-release node, without a token or an image pull Secret, as a credential-free Pod.
contract_refuses "a release Pod policy that admits propose on core-2c" "propose anywhere else" \
  "$(sed "/object.spec.serviceAccountName != 'ci-release-propose' || variables.proposeOnOwnNode/d" <<<"$ci")"
contract_refuses "a release Pod policy that admits propose with a ServiceAccount token" "without a token or an image pull Secret" \
  "$(sed 's/ \&\& object.spec.automountServiceAccountToken == false$//' <<<"$ci")"
contract_refuses "a release Pod policy that admits propose with an image pull Secret" "without a token or an image pull Secret" \
  "$(sed 's/ || object.spec.imagePullSecrets.size() == 0)$/ || true)/' <<<"$ci")"
contract_refuses "a release Pod policy that lets propose use the host" "host access for every credential Pod" \
  "$(sed 's/- expression: "!variables.hostAccess || variables.credentialFree"/- expression: "!variables.hostAccess || variables.credentialFree || variables.proposeOnOwnNode"/' <<<"$ci")"
contract_refuses "a release Pod policy that admits a credential Pod tolerating any tier" "tolerates only the core-2c taint" \
  "$(sed "s/t.key == 'opspresso.com\/tier' \&\& has(t.value) \&\& t.value == 'core' \&\& //" <<<"$ci")"
contract_refuses "a release Pod policy without the toleration rule" "or with another toleration" \
  "$(sed '/variables.credentialFree || variables.coreTolerationsOnly/d' <<<"$ci")"
contract_refuses "a release Pod policy that admits credentials on NodePool general" "allows NodePool core-2c only" \
  "$(sed "s/expression: \"\['core-2c'\]\"/expression: \"['core-2c', 'general']\"/" <<<"$ci")"
contract_refuses "a release Pod policy that admits ephemeral containers" "ephemeral containers" \
  "$(sed "/ephemeralcontainers'\"$/d" <<<"$ci")"
contract_refuses "a release Pod policy that lets a credential-free Pod off ci-release" "placement by name and ephemeral containers" \
  "$(sed '/- expression: "!variables.credentialFree || variables.onRelease"/,+1d' <<<"$ci")"
contract_refuses "a release Pod policy that admits image pull Secrets on a CI node" "and no image pull Secret" \
  "$(sed 's/&& (!has(object.spec.imagePullSecrets) || size(object.spec.imagePullSecrets) == 0)//' <<<"$ci")"
contract_refuses "a release Pod policy that ignores the ci-docker taint" "tolerates a CI taint" \
  "$(sed "s/\['opspresso.com\/ci-release', 'opspresso.com\/ci-docker', 'agent-forge\/workspace'\]/['opspresso.com\/ci-release']/" <<<"$ci")"
contract_refuses "a release Pod policy that admits privileged Pods with a credential" "placement by name and ephemeral containers" \
  "$(sed '/- expression: "!variables.hostAccess || variables.credentialFree"/,+1d' <<<"$ci")"
contract_refuses "a release Pod policy that admits host paths" "placement by name and ephemeral containers" \
  "$(sed '/- expression: "!has(object.spec.volumes) || object.spec.volumes.all(v, !has(v.hostPath))"/,+1d' <<<"$ci")"
contract_refuses "an image pull Secret on the build account" "has an image pull Secret" \
  "$(python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] == "ServiceAccount" and d["metadata"]["name"] == "ci-release-build":
        d["imagePullSecrets"] = [{"name": "release-checkout-agent-forge"}]
print(yaml.safe_dump_all(docs, sort_keys=False))' <<<"$ci")"
contract_refuses "a release Workflow policy that admits an entrypoint" "a Workflow sets workflowTemplateRef by name" \
  "$(sed "s/request.operation == 'CREATE' ? \['workflowTemplateRef', 'arguments'\]/request.operation == 'CREATE' ? ['workflowTemplateRef', 'arguments', 'entrypoint']/" <<<"$ci")"
contract_refuses "a release Workflow policy that lets ci-status-sensor start a release" \
  "agent-release-workflows: a Workflow sets workflowTemplateRef by name" \
  "$(sed "s/:ci-status-sensor': 'ci-status'/:ci-status-sensor': 'agent-forge-release'/" <<<"$ci")"
contract_refuses "a release Workflow policy that only warns" "agent-release-workflows: exists with the release, denies" \
  "$(sed '/^  policyName: agent-release-workflows$/,/^---/s/validationActions: \[Deny\]/validationActions: [Warn]/' <<<"$ci")"
contract_refuses "a SecretStore policy that misses additional roles" "finds the role in every AWS role field" \
  "$(sed 's/+ (has(variables.aws.additionalRoles) ? variables.aws.additionalRoles : \[\])//' <<<"$ci")"
contract_refuses "a SecretStore policy that misses the ClusterGenerator role" "finds the role in every AWS role field" \
  "$(sed '/stsSessionTokenSpec.role)$/,+1d' <<<"$ci")"
contract_refuses "a SecretStore policy that misses a role with whitespace around it" "finds the role in every AWS role field" \
  "$(sed "s/r.lowerAscii().contains(n)/r.lowerAscii().matches('^arn:[a-z-]+:iam::[0-9]{12}:role\/(.*\/)?' + n + '\$')/" <<<"$ci")"
contract_refuses "a release Workflow policy that admits braces in arguments" "parameter arguments without a double brace" \
  "$(sed "s/\&\& (!has(p.value) || (!p.value.contains('{{') \&\& !p.value.contains('}}')))//" <<<"$ci")"
contract_refuses "a release Workflow policy that admits artifact arguments" "parameter arguments without a double brace" \
  "$(sed "s/variables.spec.arguments.all(k, k == 'parameters')/true/" <<<"$ci")"
contract_refuses "the App key read through the checkout key's store" "through the SecretStore of that secret" \
  "$(sed '/^  name: release-github-app$/,/^---/s/name: agent-release-github-app$/name: agent-release/' <<<"$ci")"
contract_refuses "the App key store with the checkout key role as well" "assumes role agent-release-github-app alone" \
  "$(sed '/^  name: agent-release-github-app$/,/^---/s/^\(      role: .*\)$/\1\n      additionalRoles: [arn:aws:iam::123456789012:role\/agent-release-secrets]/' <<<"$ci")"
contract_refuses "a SecretStore policy that lets a store name two roles" "the one role of its own SecretStore" \
  "$(sed 's/ \&\& size(variables.roles) == 1//' <<<"$ci")"
contract_refuses "a SecretStore policy that swaps the stores of the roles" "finds the role in every AWS role field" \
  "$(sed "s|'agent-release-secrets': 'agent-release/agent-release', 'agent-release-github-app': 'agent-release/agent-release-github-app'|'agent-release-secrets': 'agent-release/agent-release-github-app', 'agent-release-github-app': 'agent-release/agent-release'|" <<<"$ci")"
contract_refuses "a SecretStore policy that admits a ClusterSecretStore" "the one role of its own SecretStore" \
  "$(sed "s/&& request.kind.kind == 'SecretStore'//" <<<"$ci")"

# The gate of agent-forge-release on a local repository: kubectl prints $WORKFLOWS, the live verify Workflows of
# tests/ci/verify-workflows.json with their commit labels set per case. Pod paths move into a temporary directory.
gate_dir=$(mktemp -d)
mkdir -p "$gate_dir/bin" "$gate_dir/origin"
printf '#!/bin/sh\ncat "$WORKFLOWS"\n' > "$gate_dir/bin/kubectl"
chmod +x "$gate_dir/bin/kubectl"
gate_script=$(yq '.spec.templates[] | select(.name == "gate") | .container.args[0]' charts/ci/files/agent-forge-release.yaml)
gate_passed=$(yq '.spec.templates[] | select(.name == "gate") | .container.env[] | select(.name == "PASSED") | .value' charts/ci/files/agent-forge-release.yaml)
(
  cd "$gate_dir/origin" && git init -q -b main && git config user.email t@example.invalid && git config user.name t
  printf '{"version": "1.2.3"}\n' > package.json && git add package.json && git commit -qm release
  git tag -a v1.2.3 -m v1.2.3 && git tag v9.9.9
  # A pull request head with the tree of the release commit, and a commit off main.
  git update-ref refs/pull/1/head "$(git commit-tree -p HEAD -m head "$(git rev-parse 'HEAD^{tree}')")"
  git checkout -q -b side && git commit -q --allow-empty -m side && git tag v1.2.4-side && git checkout -q main
)
release_commit=$(git -C "$gate_dir/origin" rev-parse main)
same_tree=$(git -C "$gate_dir/origin" rev-parse refs/pull/1/head)
# gate <tag> <workflows: "label-sha fixture-name [phase]" ...>: runs the gate, prints the commit it handed to the build
# when the handoff source holds that commit's package.json. GATE_HINT
# replaces the object that the push event reported.
gate() {
  local tag=$1 run="$gate_dir/run" spec; shift
  rm -rf "$run"; mkdir -p "$run/work" "$run/tmp" "$run/handoff"
  git clone -q --no-checkout "$gate_dir/origin" "$run/work/src"
  git -C "$run/work/src" update-ref refs/remotes/origin/main "$release_commit"
  git -C "$run/work/src" fetch -q origin refs/pull/1/head
  printf '%s\n' "$same_tree" > "$run/work/candidates"
  echo '[]' > "$run/items.json"
  for spec in "$@"; do
    set -- $spec
    jq --arg sha "$1" --arg name "$2" --arg phase "${3:-}" --slurpfile items "$run/items.json" \
      '$items[0] + [.items[] | select(.metadata.name == $name) | .metadata.labels["ci.opspresso.com/sha"] = $sha
        | if $phase == "" then . else .status.phase = $phase end]' tests/ci/verify-workflows.json > "$run/next.json"
    mv "$run/next.json" "$run/items.json"
  done
  jq '{items: .}' "$run/items.json" > "$run/workflows.json"
  # A placeholder first: $run itself may be under /tmp.
  sed -e 's|/work/|@run@/work/|g; s|/tmp/|@run@/tmp/|g; s|/handoff/|@run@/handoff/|g' -e "s|@run@|$run|g" <<<"$gate_script" > "$run/gate.sh"
  (cd "$run" && PATH="$gate_dir/bin:$PATH" WORKFLOWS="$run/workflows.json" PASSED=$gate_passed REF="refs/tags/$tag" \
    HINT=${GATE_HINT:-$(git -C "$gate_dir/origin" rev-parse "refs/tags/$tag")} WAIT_SECONDS=1 POLL_SECONDS=1 VERIFY_NAMESPACE=x VERIFY_SELECTOR=x \
    bash -euo pipefail gate.sh > log 2>&1) && [ "$(tar -xOf "$run/handoff/source.tar" package.json)" = '{"version": "1.2.3"}' ] \
    && cat "$run/handoff/commit"
}
gate_expect() { local name=$1 want=$2; shift 2; if [ "$(gate "$@")" = "$want" ]; then pass "$name"; else fail "$name ($(cat "$gate_dir/run/log"))"; fi; }
gate_refuses() { local name=$1 why=$2; shift 2; if gate "$@" > /dev/null || ! grep -q -- "$why" "$gate_dir/run/log"; then
  fail "the gate refuses $name ($(cat "$gate_dir/run/log"))"; else pass "the gate refuses $name"; fi; }
gate_expect "the gate accepts a passing verify Workflow of the tagged commit" "$release_commit" v1.2.3 "$release_commit agent-forge-verify-xpx6j"
gate_expect "the gate accepts a passing verify Workflow of a commit with the same tree" "$release_commit" v1.2.3 "$same_tree agent-forge-verify-xpx6j"
gate_refuses "a verify Workflow that skipped steps" "ended without passing" v1.2.3 "$release_commit agent-forge-verify-4thts"
gate_refuses "a failed verify Workflow" "ended without passing" v1.2.3 "$release_commit agent-forge-verify-2rfkg"
gate_refuses "a verify Workflow that is still running at the deadline" "within 1 seconds" v1.2.3 \
  "$release_commit agent-forge-verify-xpx6j Running"
gate_refuses "a tag whose version is not package.json's" "does not match v9.9.9" v9.9.9 "$release_commit agent-forge-verify-xpx6j"
gate_refuses "a tag off main" "is not on main" v1.2.4-side "$release_commit agent-forge-verify-xpx6j"
GATE_HINT=$release_commit gate_refuses "a tag moved since the push event" "not $release_commit of the push event" v1.2.3 \
  "$release_commit agent-forge-verify-xpx6j"
rm -rf "$gate_dir"

# Workflow ci-status. The read container with a kubectl stub that prints $WORKFLOWS (verify Workflows made from the
# fixture), and the post container against a local GitHub stub. Pod paths move into a temporary directory.
status_dir=$(mktemp -d)
mkdir -p "$status_dir/bin"
cat > "$status_dir/bin/kubectl" <<'STUB'
#!/bin/sh
case "$*" in
  *--selector=*) cat "$WORKFLOWS" ;;
  *) jq --arg name "$4" '.items[] | select(.metadata.name == $name)' "$WORKFLOWS" ;;
esac
STUB
chmod +x "$status_dir/bin/kubectl"
status_read=$(yq '.spec.templates[0].initContainers[0].args[0]' charts/ci/files/ci-status.yaml)
status_post=$(yq '.spec.templates[0].initContainers[] | select(.name == "post") | .args[0]' charts/ci/files/ci-status.yaml)
SHA_A=1111111111111111111111111111111111111111
# verify <name> <created> <phase> [jq change]: a verify Workflow of $SHA_A in agent-ci-docker, made from the fixture.
verify() {
  jq --arg name "$1" --arg created "$2" --arg phase "$3" --arg sha "$SHA_A" '.items[0]
    | .metadata.name = $name | .metadata.namespace = "agent-ci-docker" | .metadata.creationTimestamp = $created
    | .metadata.labels["ci.opspresso.com/sha"] = $sha | .status.phase = $phase
    | .spec.workflowTemplateRef = {name: "agent-forge-verify"}
    | .spec.arguments.parameters = [{name: "repo", value: "opspresso/agent-forge"}, {name: "sha", value: $sha}]
    | '"${4:-.}" tests/ci/verify-workflows.json
}
# status_read <event Workflow> <verify Workflow JSON> ...: runs the read container, prints the status it decided.
status_read() {
  local name=$1 run="$status_dir/read"; shift
  rm -rf "$run"; mkdir -p "$run/work" "$run/tmp"
  printf '%s\n' "$@" | jq -s '{items: .}' > "$run/workflows.json"
  sed -e 's|/work/|@run@/work/|g; s|/tmp/|@run@/tmp/|g' -e "s|@run@|$run|g" <<<"$status_read" > "$run/read.sh"
  (PATH="$status_dir/bin:$PATH" WORKFLOWS="$run/workflows.json" NAMESPACE=agent-ci-docker NAME=$name SHA=$SHA_A \
    REPOSITORIES="opspresso/agent-plugins=agent-ci opspresso/agent-forge=agent-ci-docker" WORKFLOWS_URL=https://workflows.example.dev \
    bash -euo pipefail "$run/read.sh" > "$run/log" 2>&1) && jq -c '[.state, .description, .target_url]' "$run/work/status.json"
}
status_expect() { local name=$1 want=$2; shift 2; local got; got=$(status_read "$@") || true
  if [ "$got" = "$want" ]; then pass "$name"; else fail "$name ($got $(cat "$status_dir/read/log"))"; fi; }
status_refuses() { local name=$1; shift; if status_read "$@" > /dev/null || ! grep -q "is not a verify Workflow" "$status_dir/read/log"; then
  fail "ci-status refuses $name ($(cat "$status_dir/read/log"))"; else pass "ci-status refuses $name"; fi; }
older=$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed)
newer=$(verify agent-forge-verify-b 2026-01-01T00:05:00Z Running)
status_expect "ci-status reports the newest verify Workflow of the commit, not the one of the event" \
  '["pending","Verify has not finished","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-b"]' \
  agent-forge-verify-a "$older" "$newer"
# The same commit on a push (event push, no base) and in a pull request (event pull_request, base main).
on_push='.spec.arguments.parameters += [{name: "event", value: "push"}, {name: "base", value: ""}]'
on_pr='.spec.arguments.parameters += [{name: "event", value: "pull_request"}, {name: "base", value: "main"}]'
status_expect "ci-status keeps the failure of a push run that a later pull request run passes" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-b "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed "$on_push")" \
  "$(verify agent-forge-verify-b 2026-01-01T00:05:00Z Succeeded "$on_pr")"
status_expect "ci-status reports success when the newest run of each event passed" \
  '["success","Verify passed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-c"]' \
  agent-forge-verify-c "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed "$on_push")" \
  "$(verify agent-forge-verify-b 2026-01-01T00:05:00Z Succeeded "$on_pr")" \
  "$(verify agent-forge-verify-c 2026-01-01T00:10:00Z Succeeded "$on_push")"
status_expect "ci-status reports pending while one event's newest run has not finished" \
  '["pending","Verify has not finished","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-b"]' \
  agent-forge-verify-b "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded "$on_push")" \
  "$(verify agent-forge-verify-b 2026-01-01T00:05:00Z Running "$on_pr")"
status_expect "ci-status reports a passed verify Workflow as success" \
  '["success","Verify passed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded)"
status_expect "ci-status reports a failed verify Workflow as failure" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$older"
status_expect "ci-status takes the description from its own text, never from the Workflow's message" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed '.status.message = "see https://evil.example {{x}}"')"
status_expect "ci-status links only a Workflow whose name it checked" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$older" "$(verify agent-forge-verify.b 2026-01-01T00:05:00Z Running)"
status_expect "ci-status reports an errored verify Workflow as error" \
  '["error","Verify could not finish","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Error)"
status_expect "ci-status reports a new verify Workflow as pending" \
  '["pending","Verify has not finished","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z "" 'del(.status.phase)')"
status_refuses "a Workflow with a label its template does not set" agent-forge-verify-a \
  "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded '.metadata.labels["ci.opspresso.com/repo"] = "agent-plugins"')"
status_refuses "a Workflow made from another template" agent-forge-verify-a \
  "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded '.spec.workflowTemplateRef = {name: "agent-forge-release"}')"
status_refuses "a Workflow of another commit" agent-forge-verify-a \
  "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded '.spec.arguments.parameters[1].value = "2222222222222222222222222222222222222222"')"
status_refuses "a Workflow of a repository that runs in another namespace" agent-forge-verify-a \
  "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Succeeded '.spec.arguments.parameters[0].value = "opspresso/agent-plugins"
    | .metadata.labels["ci.opspresso.com/repo"] = "agent-plugins" | .spec.workflowTemplateRef.name = "agent-plugins-verify"')"
# At its start the EventSource sends every kept completed verify Workflow again: one that finished over 6 hours ago is
# marked late (post checks the commit's current status first), one that finished in that time is not.
status_expect "ci-status reads a verify Workflow that finished over 6 hours ago" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed '.status.finishedAt = "2026-01-01T00:10:00Z"')"
if [ -e "$status_dir/read/work/late" ]; then pass "ci-status marks a verify Workflow that finished over 6 hours ago as late"
else fail "ci-status marks a verify Workflow that finished over 6 hours ago as late ($(cat "$status_dir/read/log"))"; fi
recent=$(date -u -v-5H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-5 hours' +%Y-%m-%dT%H:%M:%SZ)
status_expect "ci-status reads a verify Workflow that finished in the last 6 hours" \
  '["failure","Verify failed","https://workflows.example.dev/workflows/agent-ci-docker/agent-forge-verify-a"]' \
  agent-forge-verify-a "$(verify agent-forge-verify-a 2026-01-01T00:00:00Z Failed ".status.finishedAt = \"$recent\"")"
if [ ! -e "$status_dir/read/work/late" ]; then pass "ci-status does not mark a verify Workflow that finished in the last 6 hours"
else fail "ci-status does not mark a verify Workflow that finished in the last 6 hours"; fi
# The GitHub stub: it records each request and returns a token, then the status code in $STATUS_CODE for the status.
cat > "$status_dir/github.py" <<'STUB'
import http.server, json, os, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def respond(self, code, body=None):
        self.send_response(code)
        self.end_headers()
        if body is not None:
            self.wfile.write(json.dumps(body).encode())

    def record(self):
        length = int(self.headers.get("Content-Length") or 0)
        entry = {"method": self.command, "path": self.path, "authorization": self.headers["Authorization"],
                 "body": json.loads(self.rfile.read(length)) if length else None}
        with open(os.environ["REQUESTS"], "a") as f:
            f.write(json.dumps(entry) + "\n")

    def do_POST(self):
        self.record()
        if self.path.endswith("/access_tokens"):
            self.respond(201, {"token": "ghs_stubtoken"})
        else:
            code = int(os.environ["STATUS_CODE"])
            self.respond(code, {"message": "stub"} if code >= 400 else {})

    def do_GET(self):
        self.record()
        code = int(os.environ.get("GET_CODE", "200"))
        if code >= 400:
            return self.respond(code, {"message": "stub"})
        current = os.environ.get("CURRENT_STATE", "")
        statuses = [{"context": "other/check", "state": "failure"}]
        if current:
            statuses.insert(0, {"context": "argo/verify", "state": current})
        self.respond(200, {"state": "pending", "statuses": statuses})

    def do_DELETE(self):
        self.record()
        self.respond(204)

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
STUB
openssl genrsa -out "$status_dir/key" 2048 2>/dev/null
openssl rsa -in "$status_dir/key" -pubout -out "$status_dir/key.pub" 2>/dev/null
# status_post <status code of the status request>: runs the post container, leaves the requests in $status_dir/requests.
status_post() {
  local port pid code
  rm -f "$status_dir/requests" "$status_dir/out" "$status_dir/port"
  REQUESTS="$status_dir/requests" STATUS_CODE=$1 python3 -I "$status_dir/github.py" > "$status_dir/port" & pid=$!
  until [ -s "$status_dir/port" ]; do sleep 0.1; done
  port=$(cat "$status_dir/port")
  printf '{"repository":"opspresso/agent-forge","sha":"%s","state":"success","description":"Verify passed","target_url":"https://w/x"}' \
    "$SHA_A" > "$status_dir/status.json"
  mkdir -p "$status_dir/lib"
  sed -e "s|https://api.github.com|http://127.0.0.1:$port|; s|/github-app/key|$status_dir/key|" charts/ci/files/github_app.py > "$status_dir/lib/github_app.py"
  sed -e "s|/opt/ci|$status_dir/lib|; s|/work/status.json|$status_dir/status.json|; s|/work/late|$status_dir/late|" <<<"$status_post" > "$status_dir/post.py"
  GITHUB_APP_ID=123456 GITHUB_APP_INSTALLATION_ID=7654321 python3 -I -B "$status_dir/post.py" > "$status_dir/out" 2>&1; code=$?
  kill "$pid"; wait "$pid" 2>/dev/null || true
  return $code
}
if status_post 201; then
  jwt=$(jq -rs '.[0].authorization | ltrimstr("Bearer ")' "$status_dir/requests")
  printf '%s' "${jwt%.*}" > "$status_dir/signed"
  printf '%s' "${jwt##*.}" | tr '_-' '/+' | awk '{ while (length($0) % 4) $0 = $0 "="; print }' | openssl base64 -d -A > "$status_dir/signature"
  claims=$(printf '%s' "$jwt" | cut -d. -f2 | tr '_-' '/+' | awk '{ while (length($0) % 4) $0 = $0 "="; print }' | openssl base64 -d -A)
  if openssl dgst -sha256 -verify "$status_dir/key.pub" -signature "$status_dir/signature" "$status_dir/signed" > /dev/null \
    && jq -e '.iss == "123456" and .exp - .iat <= 600' <<<"$claims" > /dev/null; then
    pass "ci-status signs a short App JWT with the App key"; else fail "ci-status signs a short App JWT with the App key"; fi
  expect "ci-status asks for a token of the one repository with statuses: write only" \
    '^\["POST","/app/installations/7654321/access_tokens",\{"repositories":\["agent-forge"\],"permissions":\{"statuses":"write"\}\}\]$' \
    "$(jq -cs '.[0] | [.method, .path, .body]' "$status_dir/requests")"
  expect "ci-status posts argo/verify on the commit with that token" \
    "^\[\"POST\",\"/repos/opspresso/agent-forge/statuses/$SHA_A\",\"Bearer ghs_stubtoken\",\{\"state\":\"success\",\"context\":\"argo/verify\",\"description\":\"Verify passed\",\"target_url\":\"https://w/x\"\}\]$" \
    "$(jq -cs '.[1] | [.method, .path, .authorization, .body]' "$status_dir/requests")"
  expect "ci-status revokes the token" '^\["DELETE","/installation/token","Bearer ghs_stubtoken"\]$' \
    "$(jq -cs '.[2] | [.method, .path, .authorization]' "$status_dir/requests")"
  refuse "ci-status prints no token" 'ghs_stubtoken|eyJ' "$(cat "$status_dir/out")"
else
  fail "ci-status posts a status ($(cat "$status_dir/out"))"
fi
# A late verify Workflow: the commit's final status stays; none or pending is set.
touch "$status_dir/late"
for current in success failure error; do
  if CURRENT_STATE=$current status_post 201; then
    expect "ci-status keeps a final $current status for a late verify Workflow" '^\["POST","GET","DELETE"\]$' \
      "$(jq -cs 'map(.method)' "$status_dir/requests")"
  else fail "ci-status keeps a final $current status for a late verify Workflow ($(cat "$status_dir/out"))"; fi
done
expect "ci-status reads the combined status of the commit for a late verify Workflow" \
  "^\\[\"GET\",\"/repos/opspresso/agent-forge/commits/$SHA_A/status\\?per_page=100\"\\]$" \
  "$(jq -cs '.[1] | [.method, .path]' "$status_dir/requests")"
if GET_CODE=500 status_post 201; then fail "ci-status fails when it cannot read the commit's status"; else
  expect "ci-status revokes the token when it cannot read the commit's status" '^\["POST","GET","DELETE"\]$' \
    "$(jq -cs 'map(.method)' "$status_dir/requests")"
fi
for current in pending ""; do
  if CURRENT_STATE=$current status_post 201; then
    expect "ci-status sets a status over '${current:-none}' for a late verify Workflow" '^\["POST","GET","POST","DELETE"\]$' \
      "$(jq -cs 'map(.method)' "$status_dir/requests")"
  else fail "ci-status sets a status over '${current:-none}' for a late verify Workflow ($(cat "$status_dir/out"))"; fi
done
rm -f "$status_dir/late"
if status_post 422; then fail "ci-status fails when GitHub refuses the status"; else
  expect "ci-status revokes the token when GitHub refuses the status" '^\["POST","POST","DELETE"\]$' \
    "$(jq -cs 'map(.method)' "$status_dir/requests")"
fi
rm -rf "$status_dir"

# The propose step of agent-forge-sandbox-pins against a GitHub stub that serves a local bare repository (REST and git).
# Each case starts from main (the pins of $PIN_OLD) with the bump branch and the open pull requests that it names.
# With RACE set to a file name, a person pushes a commit to the bump branch right after propose reads the branch, once,
# and the stub writes that commit to the file.
pins_dir=$(mktemp -d)
mkdir -p "$pins_dir/lib"
cat > "$pins_dir/github.py" <<'STUB'
import http.server, json, os, re, subprocess, urllib.parse

REPO, STATE, REQUESTS = os.environ["REPO"], os.environ["STATE"], os.environ["REQUESTS"]
PREFIX = "/repos/opspresso/agent-forge"


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], capture_output=True, text=True)


def commit(ref):
    result = git("rev-parse", "--verify", "-q", f"{ref}^{{commit}}")
    return result.stdout.strip() if result.returncode == 0 else None


class Handler(http.server.BaseHTTPRequestHandler):
    def respond(self, code, body=None, raw=None):
        self.send_response(code)
        self.end_headers()
        if raw is not None:
            self.wfile.write(raw.encode())
        elif body is not None:
            self.wfile.write(json.dumps(body).encode())

    def handle_one(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length)) if length else None
        url = urllib.parse.urlsplit(self.path)
        path = urllib.parse.unquote(url.path)
        with open(REQUESTS, "a") as f:
            f.write(json.dumps({"method": self.command, "path": path, "body": body,
                                "auth": self.headers.get("Authorization")}) + "\n")
        state = json.load(open(STATE))
        route = (self.command, path)
        if route[0] == "POST" and path.endswith("/access_tokens"):
            return self.respond(201, {"token": "ghs_stubtoken"})
        if route == ("DELETE", "/installation/token"):
            return self.respond(204)
        if route == ("GET", "/app"):
            return self.respond(200, {"slug": "agent-ci"})
        if route == ("GET", "/users/agent-ci[bot]"):
            return self.respond(200, {"id": 99})
        if not path.startswith(PREFIX):
            return self.respond(404, {"message": "Not Found"})
        path = path[len(PREFIX):]
        route = (self.command, path)
        if m := re.fullmatch(r"/compare/(.+)\.\.\.(.+)", path):
            a, b = commit(m[1]), commit(m[2])
            if not a or not b:
                return self.respond(404, {"message": "Not Found"})
            base = git("merge-base", a, b).stdout.strip()
            status = "identical" if a == b else "ahead" if base == a else "behind" if base == b else "diverged"
            log = git("log", "--reverse", "--format=%H%x00%an%x00%ae", f"{base}..{b}").stdout.splitlines()
            commits = [{"sha": h, "commit": {"author": {"name": n, "email": e}}} for h, n, e in (line.split("\0") for line in log)]
            return self.respond(200, {"status": status, "commits": commits})
        if self.command == "GET" and path.startswith("/contents/"):
            ref = urllib.parse.parse_qs(url.query)["ref"][0]
            shown = git("show", f"{ref}:{path[len('/contents/'):]}")
            return self.respond(200, raw=shown.stdout) if shown.returncode == 0 else self.respond(404, {"message": "Not Found"})
        if self.command == "GET" and path.startswith("/git/ref/heads/"):
            ref = "refs/heads/" + path[len("/git/ref/heads/"):]
            sha = commit(ref)
            if sha and os.environ.get("RACE") and not os.path.exists(os.environ["RACE"]):
                person = dict(os.environ, GIT_AUTHOR_NAME="Person", GIT_AUTHOR_EMAIL="person@example.invalid",
                              GIT_COMMITTER_NAME="Person", GIT_COMMITTER_EMAIL="person@example.invalid")
                fix = subprocess.run(["git", "-C", REPO, "commit-tree", f"{sha}^{{tree}}", "-p", sha, "-m", "fix"],
                                     env=person, capture_output=True, text=True, check=True).stdout.strip()
                git("update-ref", ref, fix, sha)
                with open(os.environ["RACE"], "w") as f:
                    f.write(fix)
            return self.respond(200, {"object": {"sha": sha}}) if sha else self.respond(404, {"message": "Not Found"})
        if self.command == "DELETE" and path.startswith("/git/refs/heads/"):
            git("update-ref", "-d", "refs/heads/" + path[len("/git/refs/heads/"):])
            return self.respond(204)
        if route == ("GET", "/pulls"):
            return self.respond(200, [p for p in state["pulls"] if p["state"] == "open"])
        if route == ("POST", "/pulls"):
            state["pulls"].append({"number": 100 + len(state["pulls"]), "state": "open", **body})
        elif self.command == "PATCH" and (m := re.fullmatch(r"/pulls/(\d+)", path)):
            for pull in state["pulls"]:
                if pull["number"] == int(m[1]):
                    pull.update(body)
        elif not (self.command == "POST" and re.fullmatch(r"/issues/\d+/comments", path)):
            return self.respond(404, {"message": "Not Found"})
        json.dump(state, open(STATE, "w"))
        return self.respond(200, {})

    do_GET = do_POST = do_PATCH = do_DELETE = handle_one

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
STUB
openssl genrsa -out "$pins_dir/key" 2048 2>/dev/null
pins_propose=$(yq 'select(.kind == "WorkflowTemplate") | .spec.templates[] | select(.name == "propose")
  | .initContainers[] | select(.name == "propose") | .args[0]' charts/ci/files/agent-forge-sandbox-pins.yaml)
PERSON="Person <person@example.invalid>"
ACTIONS="github-actions[bot] <41898283+github-actions[bot]@users.noreply.github.com>"
APP_BOT="agent-ci[bot] <99+agent-ci[bot]@users.noreply.github.com>"
# pins_repo <branch author or ""> <branch Dockerfile>: a bare repository with main and, for an author, the bump branch
# (one commit of that author on main). Prints main's commit.
pins_repo() {
  local work="$pins_dir/work" name email
  rm -rf "$work" "$pins_dir/origin.git"
  git init -q -b main "$work" && mkdir -p "$work/sandbox" "$work/docs"
  printf 'FROM node:1\n' > "$work/sandbox/Dockerfile" && printf 'node 1\n' > "$work/docs/VALIDATION.md"
  git -C "$work" add -A && git -C "$work" -c user.name=p -c user.email=p@example.invalid commit -qm main
  git -C "$work" switch -q -c side && git -C "$work" -c user.name=p -c user.email=p@example.invalid commit -q --allow-empty -m side
  git -C "$work" switch -q main
  if [ -n "$1" ]; then
    name=${1% <*} email=${1##*<}; email=${email%>}
    git -C "$work" switch -q -c chore/bump-sandbox-pins
    printf '%s\n' "$2" > "$work/sandbox/Dockerfile"
    git -C "$work" -c "user.name=$name" -c "user.email=$email" commit -qam bump
    git -C "$work" switch -q main
  fi
  git clone -q --bare "$work" "$pins_dir/origin.git"
  git -C "$pins_dir/origin.git" config uploadpack.allowAnySHA1InWant true
  git -C "$pins_dir/origin.git" rev-parse main
}
# pins_run <base commit> <open pull requests as JSON>: runs propose on the files in $pins_dir/run, which the case made.
# A run that does not end in 60 seconds (a handoff file that blocks) is stopped and fails.
pins_run() {
  local run="$pins_dir/run" port pid code
  rm -f "$pins_dir/requests" "$pins_dir/port" "$pins_dir/out"; rm -rf "$run/work"; mkdir -p "$run/work"
  printf '%s\n' "$1" > "$run/source/commit"
  printf '{"pulls": %s}' "$2" > "$pins_dir/state"
  RACE="${RACE:-}" REPO="$pins_dir/origin.git" STATE="$pins_dir/state" REQUESTS="$pins_dir/requests" \
    python3 -I "$pins_dir/github.py" > "$pins_dir/port" & pid=$!
  until [ -s "$pins_dir/port" ]; do sleep 0.1; done
  port=$(cat "$pins_dir/port")
  sed -e "s|https://api.github.com|http://127.0.0.1:$port|; s|/github-app/key|$pins_dir/key|" charts/ci/files/github_app.py > "$pins_dir/lib/github_app.py"
  # A placeholder first: $run itself may be under /tmp.
  sed -e 's|/opt/ci|@lib@|; s|/source/|@run@/source/|g; s|/pins/|@run@/pins/|g; s|/work/|@run@/work/|g' \
    -e "s|https://github.com/opspresso/agent-forge.git|file://$pins_dir/origin.git|; s|@lib@|$pins_dir/lib|; s|@run@|$run|g" \
    <<<"$pins_propose" > "$pins_dir/propose.py"
  GITHUB_APP_ID=123456 GITHUB_APP_INSTALLATION_ID=7654321 perl -e 'alarm shift; exec @ARGV' 60 \
    python3 -I -B "$pins_dir/propose.py" > "$pins_dir/out" 2>&1; code=$?
  [ "$code" -ne 142 ] || echo "propose did not end in 60 seconds" >> "$pins_dir/out"
  kill "$pid"; wait "$pid" 2>/dev/null || true
  return $code
}
# pins_files <Dockerfile> [report]: the files that update wrote.
pins_files() {
  rm -rf "$pins_dir/run"; mkdir -p "$pins_dir/run/source" "$pins_dir/run/pins"
  printf '%s\n' "$1" > "$pins_dir/run/pins/Dockerfile"; printf 'node 1\n' > "$pins_dir/run/pins/VALIDATION.md"
  printf '%s\n' "${2:-node 2 (was 1)}" > "$pins_dir/run/pins/report.txt"
}
branch() { git -C "$pins_dir/origin.git" rev-parse -q --verify refs/heads/chore/bump-sandbox-pins || echo none; }
requests() { jq -cs "${1:-map(.method + \" \" + .path)}" "$pins_dir/requests" 2>/dev/null || echo '[]'; }
pins_ok() { if [ "$2" = true ]; then pass "$1"; else fail "$1 ($(cat "$pins_dir/out"); $(requests))"; fi; }

main=$(pins_repo "" "")
pins_files 'FROM node:2' 'node 2 (was 1) `x` @someone'
if pins_run "$main" '[]'; then
  head=$(branch)
  ok=$([ "$(git -C "$pins_dir/origin.git" rev-parse "$head^")" = "$main" ] \
    && [ "$(git -C "$pins_dir/origin.git" show "$head:sandbox/Dockerfile")" = 'FROM node:2' ] \
    && [ "$(git -C "$pins_dir/origin.git" log -1 --format='%an <%ae>' "$head")" = "$APP_BOT" ] && echo true)
  pins_ok "propose pushes the bump commit on main as the App bot" "$ok"
  body=$(requests '[.[] | select(.method == "POST" and .path == "/repos/opspresso/agent-forge/pulls") | .body.body] | .[0]')
  expect "propose opens the pull request with the report fenced, without backticks or mentions" "node 2 \(was 1\) 'x' @[^s]+someone" "$body"
  refuse "propose mentions nobody" "@someone" "$body"
  expect "propose revokes its token at the end" '"DELETE /installation/token"\]$' "$(requests)"
  expect "propose asks for one token: agent-forge alone, contents and pull_requests write only" \
    '^\[\["/app/installations/7654321/access_tokens",\{"repositories":\["agent-forge"\],"permissions":\{"contents":"write","pull_requests":"write"\}\}\]\]$' \
    "$(requests '[.[] | select(.path | endswith("/access_tokens")) | [.path, .body]]')"
  expect "propose calls the repository, reads its bot and revokes with that token only" '^\["Bearer ghs_stubtoken"\]$' \
    "$(requests '[.[] | select(.path | startswith("/repos/") or . == "/installation/token" or startswith("/users/")) | .auth] | unique')"
else
  fail "propose pushes the bump commit on main as the App bot ($(cat "$pins_dir/out"))"
fi
main=$(pins_repo "$APP_BOT" 'FROM node:2')
pins_files 'FROM node:1'
pins_run "$main" '[{"number": 7, "state": "open"}]' || true
pins_ok "propose closes the pull request and deletes the branch when main is current" "$([ "$(branch)" = none ] \
  && jq -e '.pulls[0].state == "closed"' "$pins_dir/state" > /dev/null && grep -q '"/repos/opspresso/agent-forge/issues/7/comments"' "$pins_dir/requests" && echo true)"
# A person's commit on the bump branch: the run changes nothing and fails, so the Workflow shows it until the branch
# is resolved.
main=$(pins_repo "$PERSON" 'FROM node:3')
before=$(branch); pins_files 'FROM node:2'
if pins_run "$main" '[{"number": 7, "state": "open", "body": "mine"}]'; then
  fail "propose fails and leaves a bump branch with a person's commit alone (it succeeded: $(cat "$pins_dir/out"))"
else
  pins_ok "propose fails and leaves a bump branch with a person's commit alone" "$([ "$(branch)" = "$before" ] \
    && grep -q "chore/bump-sandbox-pins has commits that no bot authored: $PERSON" "$pins_dir/out" \
    && jq -e '.pulls[0] == {"number": 7, "state": "open", "body": "mine"}' "$pins_dir/state" > /dev/null \
    && ! grep -qE '"method": "(POST|PATCH|DELETE)", "path": "/repos' "$pins_dir/requests" \
    && [ "$(requests 'last | .path')" = '"/installation/token"' ] && echo true)"
fi
# A person pushes to the bump branch after propose read it: --force-with-lease refuses the push, and the commit stays.
main=$(pins_repo "$APP_BOT" 'FROM node:2'); pins_files 'FROM node:3'; rm -f "$pins_dir/race"
if RACE="$pins_dir/race" pins_run "$main" '[{"number": 7, "state": "open"}]'; then
  fail "propose keeps a person's commit pushed while it runs (it pushed: $(cat "$pins_dir/out"))"
else
  pins_ok "propose keeps a person's commit pushed while it runs" "$([ -s "$pins_dir/race" ] \
    && [ "$(branch)" = "$(cat "$pins_dir/race")" ] && grep -q 'stale info' "$pins_dir/out" \
    && ! grep -qE '"method": "(POST|PATCH|DELETE)", "path": "/repos' "$pins_dir/requests" \
    && [ "$(requests 'last | .path')" = '"/installation/token"' ] && echo true)"
fi
main=$(pins_repo "$ACTIONS" 'FROM node:3')
before=$(branch); pins_files 'FROM node:2'
pins_run "$main" '[{"number": 7, "state": "open"}]' || true
pins_ok "propose takes over the bump branch of the GitHub Actions workflow" "$([ "$(branch)" != "$before" ] \
  && [ "$(git -C "$pins_dir/origin.git" show "$(branch):sandbox/Dockerfile")" = 'FROM node:2' ] && echo true)"
main=$(pins_repo "$APP_BOT" 'FROM node:2')
before=$(branch); pins_files 'FROM node:2'
pins_run "$main" '[{"number": 7, "state": "open"}]' || true
pins_ok "propose keeps a bump branch that holds the pins and updates the pull request" "$([ "$(branch)" = "$before" ] \
  && jq -e '.pulls[0].body | test("node 2")' "$pins_dir/state" > /dev/null && echo true)"
# pins_refuses <name> <message>: propose fails with the message, changes nothing, and revokes a token it got.
pins_refuses() {
  if pins_run "$main" '[{"number": 7, "state": "open"}]' || ! grep -q -- "$2" "$pins_dir/out" || [ "$(branch)" != "$before" ] \
    || grep -qE '"method": "(PATCH|DELETE)", "path": "/repos' "$pins_dir/requests" 2>/dev/null \
    || { [ -s "$pins_dir/requests" ] && [ "$(requests 'last | .path')" != '"/installation/token"' ]; }; then
    fail "propose refuses $1 ($(cat "$pins_dir/out"); $(requests))"; else pass "propose refuses $1"; fi
}
main=$(pins_repo "$APP_BOT" 'FROM node:2'); before=$(branch)
pins_files 'FROM node:1'; ln -sf /etc/hosts "$pins_dir/run/pins/Dockerfile"
pins_refuses "a pin file that is a symlink" "Dockerfile"
pins_files 'FROM node:1'; head -c 1048577 /dev/zero | tr '\0' a > "$pins_dir/run/pins/Dockerfile"
pins_refuses "a pin file over 1 MiB" "larger than"
pins_files 'FROM node:1'; rm "$pins_dir/run/pins/VALIDATION.md"
pins_refuses "a missing pin file instead of closing the pull request" "VALIDATION.md"
# A FIFO opens at once (O_NONBLOCK) and is refused; a blocking open would wait for a writer until the deadline.
pins_files 'FROM node:1'; rm "$pins_dir/run/pins/Dockerfile"; mkfifo "$pins_dir/run/pins/Dockerfile"
pins_refuses "a pin file that is a FIFO, without waiting for a writer" "Dockerfile is not a regular file"
pins_files 'FROM node:1'; rm "$pins_dir/run/pins/VALIDATION.md"; mkdir "$pins_dir/run/pins/VALIDATION.md"
pins_refuses "a pin file that is a directory" "VALIDATION.md is not a regular file"
pins_files 'FROM node:1'
side=$(git -C "$pins_dir/origin.git" rev-parse side)
main=$side pins_refuses "a base commit that is not on main" "is not on main"
# A branch name is not a full SHA, even one that the API and git resolve: it moves.
main=main pins_refuses "a base that is a branch name, not a full commit SHA" "not a full commit SHA"
rm -rf "$pins_dir"

# The publish step of agent-forge-verify, with a crane stub that returns the manifest in $MANIFEST for the image staged
# inside the Pod, by digest only, and records each copy to the scratch registry. The Pod paths move into a temporary
# directory.
publish_dir=$(mktemp -d)
mkdir -p "$publish_dir/bin"
cat > "$publish_dir/bin/crane" <<'STUB'
#!/bin/sh
case "$1" in
  auth) cat > /dev/null ;;
  registry) exec sleep 30 ;;
  catalog | push) ;;
  manifest) case "$2" in *@sha256:*) printf '%s' "$MANIFEST" ;; *) exit 1 ;; esac ;;
  copy) echo "$2 $3" >> "$PUBLISH/copied" ;;
  digest)
    case "$2" in
      127.0.0.1:*) echo sha256:staged ;;
      *) if [ -f "$PUBLISH/copied" ]; then echo sha256:staged; else echo MANIFEST_UNKNOWN >&2; exit 1; fi ;;
    esac ;;
esac
STUB
printf '#!/bin/sh\necho 1024\n' > "$publish_dir/bin/stat"
chmod +x "$publish_dir/bin/crane" "$publish_dir/bin/stat"
publish_script=$(yq '.spec.templates[] | select(.name == "publish") | .container.args[0]' charts/ci/files/agent-forge-verify.yaml)
publish() {
  local run="$publish_dir/run"; rm -rf "$run"; mkdir -p "$run/handoff" "$run/auth" "$run/out" "$run/tmp" "$run/stage"
  printf x > "$run/handoff/command.tar"; printf x > "$run/auth/password"
  # A placeholder first: $run itself may be under /tmp.
  sed -e 's|/handoff/|@run@/handoff/|g; s|/auth/|@run@/auth/|g; s|/out/|@run@/out/|g; s|/tmp/|@run@/tmp/|g; s| /stage| @run@/stage|g' \
    -e "s|@run@|$run|g" <<<"${2:-$publish_script}" > "$run/script.sh"
  (cd "$run" && PATH="$publish_dir/bin:$PATH" PUBLISH=$run MANIFEST=$1 REGISTRY=registry.example/agent-ci TAG=run-1 \
    sh -eu script.sh > log 2>&1) && [ -f "$run/copied" ] && cat "$run/out/image"
}
manifest() {
  printf '{"schemaVersion":2,"mediaType":"%s","config":{"mediaType":"application/vnd.docker.container.image.v1+json","size":1,"digest":"sha256:c"},"layers":[%s]}' \
    "${2:-application/vnd.docker.distribution.manifest.v2+json}" "$1"
}
layer='{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":1,"digest":"sha256:a"}'
if [ "$(publish "$(manifest "$layer")")" = "registry.example/agent-ci/agent-forge-sandbox@sha256:staged" ] \
  && [ "$(cat "$publish_dir/run/copied")" = "127.0.0.1:5000/image@sha256:staged registry.example/agent-ci/agent-forge-sandbox:run-1" ]; then
  pass "publish copies the checked digest to the scratch registry"; else fail "publish copies the checked digest to the scratch registry"; fi
publish_refuses() {
  if publish "$2" > /dev/null || [ -f "$publish_dir/run/copied" ] || ! grep -q "not in the image itself" "$publish_dir/run/log"; then
    fail "publish refuses $1 before the scratch registry"; else pass "publish refuses $1 before the scratch registry"; fi
}
publish_refuses "a layer with urls" "$(manifest \
  '{"mediaType":"application/vnd.docker.image.rootfs.diff.tar.gzip","size":1,"digest":"sha256:a","urls":["http://example.invalid/l"]}')"
publish_refuses "a foreign layer" \
  "$(manifest '{"mediaType":"application/vnd.docker.image.rootfs.foreign.diff.tar.gzip","size":1,"digest":"sha256:a"}')"
publish_refuses "a non-distributable OCI layer" \
  "$(manifest '{"mediaType":"application/vnd.oci.image.layer.nondistributable.v1.tar+gzip","size":1,"digest":"sha256:a"}')"
publish_refuses "an image without layers" "$(manifest '')"
publish_refuses "an OCI image manifest" "$(manifest "$layer" application/vnd.oci.image.manifest.v1+json)"
publish_refuses "a manifest without media types" '{"schemaVersion":2}'
publish_refuses "a manifest without its own media type" \
  "$(manifest "$layer,$layer" | sed 's|"mediaType":"application/vnd.docker.distribution.manifest.v2+json",||')"
rm -rf "$publish_dir"

if command -v argo >/dev/null; then
  # One run: resource-sync and app-remove reference env-cleanup templates.
  if argo lint --offline charts/delivery/files/{app-build-v2,app-deploy,app-remove,app-deploy-eb,app-remove-eb,app-deploy-vmss,app-remove-vmss,resource-sync,env-cleanup}.yaml >/dev/null; then
    pass "argo lint accepts the WorkflowTemplates"; else fail "argo lint accepts the WorkflowTemplates"; fi
  if argo lint --offline charts/ci/files/*-verify.yaml charts/ci/files/agent-forge-release.yaml charts/ci/files/ci-status.yaml \
    charts/ci/files/agent-forge-sandbox-pins.yaml >/dev/null; then
    pass "argo lint accepts the CI WorkflowTemplates"; else fail "argo lint accepts the CI WorkflowTemplates"; fi
else
  echo "skip argo lint (argo CLI not installed)"
fi

if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed"; exit 1; fi
echo "all checks passed"
