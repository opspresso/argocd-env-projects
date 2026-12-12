# AGENTS.md

Working rules for coding agents in this repository (`CLAUDE.md` is a symlink to this file).

This repository is the GitOps home of the apps that Agent Runway deploys. The contract is
`agent-platform/docs/APP_DELIVERY.md` and `agent-platform/docs/DELIVERY_RESOURCES.md`; [README.md](README.md) explains the layout and the Delivery steps.

## Ownership

- `projects/<slug>/<env>/app.yaml` is written only by the `deploy` step of the `app-deploy` workflow and removed only by
  the `remove` step of the `app-remove` workflow, and
  `projects/<slug>/<env>/resources.yaml` and `projects/<slug>/<env>/resources/<name>.yaml` only by the `write` step of the `resource-sync` workflow. Never edit, add or
  rename these files by hand; change the app's `application.yaml` or its resources in Agent Runway instead.
- `charts/app`, `charts/delivery` and `charts/ci` change through reviewed pull requests.
- The Argo CD AppProjects `projects`, `delivery` and `ci` live in `argocd-env-addons` (`charts/argo-cd`). The
  `app-delivery` Application and the `projects` ApplicationSet live in `argocd-env-apps` (`charts/agent-runway`, `env/`).
  Change them there. No repository lists the environments: Agent Runway owns them, and every `projects/<slug>/<env>`
  directory it writes is one.

## Invariants

- `charts/app` wraps the opspresso `app` chart (helm-charts), like argocd-env-apps sample-node and the agent-* services.
  Keep it free of its own templates. Declare tenant objects with `app` chart settings (`namespace`, `externalSecrets`,
  `networkPolicy`, `resourceQuota`). The environment namespace is one of them, so Argo CD deletes it with the
  Application; the ApplicationSet must not use `CreateNamespace`, whose namespaces Argo CD never deletes. The guard lives in `app.raw.parentTemplates`. The fixed renderer adds a separate Nexus pull ExternalSecret through `app.raw.resources`: the app chart has only one envFrom ExternalSecret and no dockerconfigjson target template.
- The ApplicationSet creates one Application per `projects/<slug>/<env>` directory. It sets
  `app.tenant.*` (project, environment, domain, cluster, region, tenantSecretsRoleArn) and the project
  and environment labels of `app.namespace` as Helm parameters from the directory path and the cluster. Agent Runway
  chooses the host of a Project environment; the `deploy` step checks its form and writes it to `app.routing.hosts`
  in `app.yaml`. The guard template refuses an environment name that is not an Agent Runway environment name (a lowercase letter, then 1 to 11 lowercase letters or digits; no hyphen, so `app-<project>-<environment>` names one Project and one environment), any other namespace, a host that is not
  `<project>.<domain>` or `<project>-<environment>.<domain>`, a workload without a host, a namespace without its tenant
  labels, and a workload image without a digest. The guard is defense in depth: a values file could set `app.raw` and turn it off. The boundary is that only
  the `deploy` step writes `app.yaml`, through the fixed `render.jq` mapping, with a deploy key that only the
  `delivery-git` steps (`deploy`, `remove`, `write`, `prune`) hold. Keep both, and never let other content reach the values files.
- `commit.sh` removes an environment directory in two commits. A content commit never removes the directory: when no
  `app.yaml` and no resource remain, it keeps an empty `resources.yaml`, so Argo CD prunes under a live Application.
  `charts/delivery/files/env-cleanup.yaml` then removes the directory (`commit.sh` `PRUNE_EMPTY=1`) only if it is
  still empty and its `live` step finds no resource object in the namespace; the ApplicationSet deletes the empty
  Application. The `cleanup` task of `app-remove` and `resource-sync` calls it right away, and CronWorkflow
  `env-cleanup` sweeps every 15 minutes under the `deploy-<slug>-<env>` mutex, because Agent Runway sends no further
  Workflow after the last removal. Lingering objects are a normal state: the Workflows succeed and the directory
  stays. Workflow results follow `remove`/`verify` and `write`. A Project leaves this repository
  when all its services and resources are removed.
- Without `app.yaml` the chart renders only the tenant objects (no Deployment, Service or HTTPRoute), so
  `resources.yaml` can use Secret `app-env` before the first deployment. `render.jq` turns the workload on.
- `charts/delivery/files/render.jq` is the only mapping from Agent Runway's declaration to `app` chart values; the deploy step
  and `scripts/test.sh` both use it. An `app.yaml` without the workload values makes Argo CD prune the workload, so the
  `render` init container writes `app.yaml` only after `render.jq` and `yq` succeed (no pipeline) and the file has
  `app.controller.enabled: true` and a non-empty `app.image.reference`. `commit.sh` refuses a file `SOURCE` that is
  missing, empty or only comments. `scripts/test_deploy_render.py` checks all three.
- `render.jq` maps `environment.architecture` (`amd64` or `arm64`, the Release image's architecture) to `nodeSelector`
  `kubernetes.io/arch`; `amd64` also tolerates the amd64 NodePool taint `agentops.clush.net/arch=amd64:NoSchedule`. Another value
  fails the deploy step. Without the value the Pods have no scheduling constraint.
- The app chart renders only the kinds that AppProject `projects` allows. Adding a kind needs a change there too.
- `charts/delivery/files/{app-build-v2,app-deploy,app-remove,app-deploy-eb,app-remove-eb,app-deploy-vmss,app-remove-vmss,resource-sync,env-cleanup}.yaml` are static. Argo's `{{...}}` parameters must not
  pass through Helm; cluster values reach the steps through ConfigMap `delivery-settings`, and the shared scripts
  (`render.jq`, `check-resources.sh`, `commit.sh`) through ConfigMap `delivery-scripts`.
- The Argo controller evaluates double-brace text in the parameter values and the task outputs that it substitutes.
  Agent Runway sends the parameters that carry user text base64-encoded (`runtime-b64`, `application-b64`,
  `artifact-b64`, `target-b64`; `resource-sync` `manifest`), and every step decodes them in its script, `target.sh` or
  `artifacts.py`. The templates take only the encoded form, as required parameters; the plain `runtime`,
  `application`, `artifact` and `target` of Agent Runway releases before 0.107.0 are gone. `check-application` refuses the outputs that a later task
  reads (`test`, `kind`, `test-image`, `build-image`) unless they match their pattern, and the `when` expressions
  compare them unquoted. Every step output is flat; `scripts/workflow_contract.py` lists each output with the lines
  that write it. Admission policies cover `app-delivery`: `app-delivery-arguments` admits a Workflow with only
  `workflowTemplateRef` (no `clusterScope`) and `arguments`, literal parameter values without `{{`, no parameter named
  `runtime`, `application`, `artifact` or `target`, and no argument artifacts; `app-delivery-task-results` admits a task result without `{{` or `}}`, with `test` and `live` true or
  false, `kind` container or artifact, and no output artifacts. AppProject `delivery` (argocd-env-addons `charts/argo-cd`) allows
  them by name. `scripts/workflow_contract.py` checks the decoding and the outputs, and `scripts/test_parameters.py`
  runs the steps with the encoded form and checks that a plain or empty one stops them.
- Keep the WorkflowTemplate names, parameters, results and DAG task names of the Workflow contract in
  agent-platform `docs/APP_DELIVERY.md#workflow` (`app-build-v2`: `checkout`, `check-application`, `test`, `build`, `build-artifact`, `publish-image`, `publish-artifact`; `app-deploy`:
  `deploy`, `verify`; `app-remove`: `remove`, `verify`; `resource-sync`: `write`). Agent Runway submits them and maps failed tasks to its steps.
- `resource-sync` holds the mutex `resources-<project>-<environment>`; `app-deploy` and `app-remove` share
  `deploy-<project>-<environment>`. Argo Workflows v4 accepts only `synchronization.mutexes`.
- `resource-sync` writes only kro instances of the kinds in `resourceKinds` and ChartReleases of the charts in
  `resourceCharts` (charts/delivery values) in the environment's namespace. A ChartRelease may set only
  `passwordSecret`, `persistence`, `maxMemoryMiB` and `peer`. AppProject `projects` must allow the same kinds and the
  kinds those charts render.
- Steps that run app code (`test`, `build`, `build-artifact`) get no Git credential, AWS identity, Kubernetes token or Nexus credential. Only publisher steps receive the publish credential and mount source read-only.
- `app-deploy-eb` and `app-remove-eb` deploy to and remove from an `aws-eb` Target (agent-platform `docs/APP_DELIVERY.md#target`).
  They keep the parameters, results and DAG task names of `app-deploy` and `app-remove` and add `target`. Only their
  steps run as `delivery-target`, which may assume only the Target deploy role `agent-runway-target-deploy`
  (`target.sh` checks it). The stack (`eb-stack.yaml`) and the source bundle (`eb-bundle.py`) take every value from
  Agent Runway and the Target. Secret values never enter the bundle, the stack or the Workflow: Elastic Beanstalk resolves their Secrets Manager ARN references through the instance role when the app starts.
  The instances get public addresses only when the Target puts them in its load balancer subnets (`target.sh` `public_ip`):
  those subnets are public and have no NAT, as in the default VPC. Instances in other (private) subnets get none.
- `app-deploy-vmss` and `app-remove-vmss` deploy to and remove from an `azure-vmss` Target with the same parameters,
  results and DAG task names as the eb pair. Their steps run as `delivery-target` and sign in to Entra as
  `target.deployClientId` with a projected service-account token of audience `api://AzureADTokenExchange`
  (`target.sh` `azure_login`); `scripts/workflow_contract.py` checks the token volume. `vmss-deploy.py` and `vmss-app.json`
  take every value from Agent Runway and the Target. The steps read only the names and metadata of Key Vault secrets
  (`ar-<sha256 of the Variable path>`); the instances read the values with their own user-assigned identity, which gets
  `Key Vault Secrets User` per declared secret and `Storage Blob Data Reader` on its bundle container only. Secret
  values never enter the bundle, the template parameters, the custom data or the Workflow. The instances accept port 80
  only from this Target's Front Door profile (`X-Azure-FDID`) and the load balancer probe. Front Door and DNS changes go
  through direct ARM requests, because the deploy identity holds no deployment permission in those resource groups.
- The VM Target steps read the instance type and counts only from `application.environment` (`instanceType`,
  `replicas`, `maxReplicas`); Agent Runway resolves the tier into the instance type and the Project environment's scaling policy into the counts. The EKS HPA and VM scaling rules use the CPU percentage from `environment.scaling.cpuPercent` (agent-platform
  `docs/APP_DELIVERY.md#크기`). The optional `application.environment.rollout` chooses the Elastic Beanstalk deployment policy: `immutable`
  (the default) or `all-at-once`, which Agent Runway sends only for a sandbox environment. The optional `target.externalId` (`docs/APP_DELIVERY.md#계정`) goes to every `aws sts assume-role` of `target.sh`. The optional
  `target.installScript` (`docs/APP_DELIVERY.md#설치-스크립트`) runs on each instance before the app, as the prebuild hook `00-install.sh` of the EB
  bundle. A non-zero exit fails the Deployment.
- `charts/ci` runs agent* repository CI in namespace `agent-ci` (`charts/ci/README.md`). argocd-env-addons registers it:
  AppProject `ci` (`charts/argo-cd`) and ApplicationSet `agent-ci` (`addons/eks/agent-ci.yaml`), which sets `hooks.host`,
  `apiServer.cidrs` and `scratchRegistry`. AppProject `ci` allows only the kinds and the cluster-scoped names this chart
  renders; adding one needs a change there too.
  The webhook payload is a hint. A Sensor passes only `repo`, `sha`, `ref`, `event`, `pr` and `base`. Every payload field that becomes an argument
  has a filter in its own dependency: both commits are full SHAs, and no string filter can match `{` or `}`, because the controller evaluates
  double-brace text in global parameters. Its string filters are anchored, require the `X-Hub-Signature-256` header and accept a pull request only
  from a branch of the repository itself. Its Workflow sets only `workflowTemplateRef` and `arguments` (the controller's `templateReferencing: Strict`),
  in the namespace of that WorkflowTemplate. The verify steps read the parameters as env, never inside a script. Steps run as `ci-verify`, which has
  no AWS identity and no token in the step containers. Only init containers named `checkout*` mount a read-only deploy key, and they fetch the
  repository fixed in the template.
- A repository with `docker: true` runs in `docker.namespace` (`agent-ci-docker`, Pod Security privileged). Only its `dind` sidecar is privileged.
  Repository code in that step can gain root on its node, so the step runs only on NodePool `ci-docker` with taint `opspresso.com/ci-docker`, which
  no other step tolerates. Two template-level identities exist there, and no step container that runs repository code gets an AWS identity.
  Node root from that step still reaches the shared Auto Mode node role (ECR pull in the whole account, and the `AmazonEKSAutoNodePolicy`
  access entry), and the node's network, where Pod NetworkPolicies do not apply.
  `ci-forge-publish` (Pod Identity push to the scratch registry) runs pinned images without a checkout. It pushes the archive to a registry inside
  its Pod first, and copies the image to the scratch registry only if the manifest that crane made has no `urls` and only `docker save` media
  types. `ci-forge-kube` (Role `ci-forge-check` in `kubernetesCheck.namespace`) holds the mutex of that namespace. A step that runs as an
  account with a Role gets its token only from the projected volume `kube-api` (a one-hour token, the cluster CA and the namespace),
  mounted read-only at the in-cluster path in each container but `checkout*`. Never use `automountServiceAccountToken: true`: Argo 4.1.6 writes the field into the Pod only when it is false, and the
  accounts' own false then mounts no token. A WorkflowTemplate with a token step deletes every Pod when it ends (`podGC: OnPodCompletion`).
  The executor token stays a Secret (Argo 4.1.6 has no projected form) whose only grant is `workflowtaskresults` create and patch. Admission policy `agent-ci-task-results` refuses a task result with `{{` or `}}`, or
  with an output artifact, in any Workflow namespace: Argo substitutes a task output in the next step's inputs again.
  Admission policy `agent-ci-forge-sandboxes` covers `kubernetesCheck.namespace`: Pods (user namespace, the check NodePool, account `sandbox`
  without a token, emptyDir volumes only, images from `scratchRegistry` by digest), ServiceAccount tokens (one hour at most) and the
  ResourceQuotas that `ci-forge-kube` creates (`sandbox-count` only). CI cannot write its ResourceQuota `ci-ceiling`.
  Pull requests run the Kubernetes check only when `kubernetesCheck.onPullRequest` is true. `scripts/ci_contract.py` checks these rules, and
  `scripts/test.sh` changes the render to prove that the contract refuses a break of each. `scripts/test.sh` also runs the rendered publish step
  with a crane stub to prove that it refuses a layer outside the image before the copy.
- The agent-forge release runs in `release.namespace` (`agent-release`, Pod Security privileged), and only when `release.registry` is set
  (argocd-env-addons passes it with the AppProject change). Sensor `agent-forge-release` accepts only a new tag `vMAJOR.MINOR.PATCH`
  (`created` true, `deleted` false) and passes `repo`, `ref` and `hint` (a full SHA). `release.mode` is `off` or `dry`: the gate and the
  build run, and nothing is published. The `gate` step (`ci-release-gate`, read Workflows in the Docker namespace, from volume `kube-api`)
  checks the tag and the verify evidence and writes the commit's files and SHA to the handoff claim. The `build` step runs that source
  with a privileged `dind` sidecar only on NodePool `ci-release` (taint `opspresso.com/ci-release`), never on `ci-docker`, as
  `ci-release-build`, which no RoleBinding names; it has no deploy key, token or AWS identity. No step reads or declares a step output:
  the build Pod can reach the executor token. Admission policy `agent-release-pods` enforces the placement: a Pod that may run on
  a CI node (it tolerates the taint of `ci-release`, `ci-docker` or `ci-sandboxes`, or every taint, or selects `ci-release`) is
  credential-free (`ci-release-build`, no token, no image pull Secret, only `emptyDir`, claim and image volumes and the executor
  token), or is the sandbox pins' `propose` (variable `proposeOnOwnNode`: ServiceAccount `ci-release-propose` with the App key,
  selecting `ci-release` and its own run label, with no token and no image pull Secret, tolerating only the `ci-release` taint and
  the NoExecute defaults; the host access, host path and Secret rules still apply). A `ci-release-propose` Pod anywhere else,
  `core-2c` included, is refused. A credential-free Pod selects `ci-release` and the node label
  `node-restriction.kubernetes.io/ci-release-run` equal to its own Pod name
  (`{{pod.name}}`; NodePool `ci-release` in terraform-env-opsp requires that label with `Exists`, so Karpenter starts a new
  node per Pod, and a kubelet cannot write the label: each node runs one repository code Pod in its life); only a
  credential-free Pod is privileged or uses the host network, PID or IPC; no Pod mounts a
  host path; every other Pod but `propose` has the required node affinity `karpenter.sh/nodepool In [core-2c]` (an allowlist: core-2c runs
  platform services only, while `general` runs Runway tenant apps) and tolerates only the core taint `opspresso.com/tier=core`
  and the NoExecute defaults (a kubelet cannot change its taints, but can change its Pool label: node root on the untainted
  `general` can relabel its node into the allowlist);
  a Secret volume goes only to the account in `secretReaders`; and no Pod reads a Secret through env or a projected volume, is
  placed by `nodeName`, or gets an ephemeral container. Policy `agent-release-workflows` keeps each Workflow there to
  `workflowTemplateRef` (name only) and `arguments` (parameters with `name`, `value` and `default` only and no double brace;
  a Sensor account creates only its own template: `ci-sensor` `agent-forge-release`, `ci-status-sensor` `ci-status`;
  an update may add only `shutdown` or `suspend`, and a finished Workflow stays finished: `argo retry` would create the failed
  Pods again under their names, on the node of the failed attempt, so use `argo resubmit`). Policy
  `agent-release-secret-stores` has a table of each release secrets role and its one SecretStore (`agent-release-secrets`:
  `agent-release/agent-release`; `agent-release-github-app`: `agent-release/agent-release-github-app`) and admits a store or
  generator that names a role of the table (every AWS role field of the External Secrets 2.15 CRDs; any role string that
  contains the name) only as that store, with that role alone; it renders whatever the release mode. AppProject `ci` must admit the three policies and their bindings by name. The namespace reads its credentials through its own SecretStore `agent-release`
  (role `agent-release-secrets`, Secrets Manager `/agent-release/checkout-agent-forge` only), never through ClusterSecretStore `secrets-manager`, and no other
  namespace names that store or those paths. `scripts/ci_contract.py` checks these rules, and `scripts/test.sh` runs the gate script
  against `tests/ci/verify-workflows.json` with a kubectl stub.
- Commit status `argo/verify` renders with the release when `githubApp.id` and `githubApp.installationId` are set; SecretStore
  `agent-release-github-app` reads the App key with role `githubApp.secretsRoleArn` (`agent-release-github-app`), and
  `scripts/agent-release-app-key.sh` stores the key. EventSource
  `ci-workflows` (`ci-watch`: get, list and watch Workflows in the verify namespaces) and Sensor `ci-status` (`ci-status-sensor`: create
  Workflows in the release namespace) run in `agent-ci`; every Role in `agent-ci` grants Argo resources only. The EventSource has two
  label-filtered ADD sources per verify namespace (`<namespace>-started` on `ci.opspresso.com/pipeline=verify`, `<namespace>-completed`
  also on `workflows.argoproj.io/completed=true`), so each verify Workflow sends one event when it starts and one
  when it completes, and no UPDATE. Only the started sources use `afterStart: true`: when the EventSource starts, the completed sources
  send one event per kept completed verify Workflow, so a result is posted across a restart. For a verify Workflow that finished over
  6 hours ago, Workflow `ci-status` posts only when the commit has no final `argo/verify` status (none, or pending): verify Workflows
  are kept 7 days after success and 14 after failure, so an old commit's kept set can differ, and a final status stays. The EventSource stays off the CI NodePools and prefers `core-2c` (it tolerates the core
  taint), so restarts are rare. The EventBus puts one JetStream replica per node (required anti-affinity), so losing a node keeps
  the quorum. The Sensor accepts only the `repo` argument and template of a repository configured for that
  namespace, starts Workflow `ci-status`, and passes only the namespace, name and `sha`, each through an anchored filter. Workflow
  `ci-status` (account `ci-status`) holds mutex `ci-status-<sha>` and stays 10 minutes after success, 3 days after failure. Its `read`
  container (token from `kube-api`) checks the repository, the namespace, the name, `workflowTemplateRef`, the `sha` argument and the
  exact `ci.opspresso.com/` labels, takes the newest verify Workflow of each `event` and `base` of the commit, posts the worst of them
  (failure, error, not finished, success), and maps its phase to a fixed state and description
  (never `status.message`); the link uses only the checked namespace and name. Its `post` container alone mounts the App key
  (`secretReaders` of policy `agent-release-pods`) and posts with a one-repository `statuses: write` token that it revokes at the end.
  A container with the App key is an init container (`post`, and `propose` below), and the main container of its Pod runs `true`
  without a volume: Argo 4.1.6 copies the volume mounts of the main container, not those of init containers, into the wait
  container (`addOutputArtifactsVolumes`). `scripts/test.sh` runs both containers with stubs. No account but `ci-sensor` may create, update or patch a Workflow in a verify
  namespace, and `ci-sensor` only creates (`scripts/ci_contract.py`).
  `files/github_app.py` (ConfigMap `ci-github-app`, mounted at `/opt/ci`) holds the App calls of both App Workflows.
- CronWorkflow `agent-forge-sandbox-pins` (with the App, daily, `concurrencyPolicy: Forbid`) runs WorkflowTemplate
  `agent-forge-sandbox-pins`: `fetch` (`ci-release-fetch`, the read-only deploy key) archives main into claim `source`; `update`
  (`ci-release-build` on `ci-release`) runs `pnpm update-sandbox` and writes the pin files and its report to claim `pins`; `propose`
  (`ci-release-propose`, the App key) runs no repository code, on a new `ci-release` node of its own (the run label, as `update`).
  Both claims were attached to the `update` node, where node root can write a crafted file system that the kernel of the next node
  to mount the claim parses; the content checks do not cover that layer, so `propose` never mounts them on `core-2c`. Kernel
  compromise of the `propose` node gives the App key (a residual). The Pod name is the run label value, at most 63 characters:
  `scripts/ci_contract.py` checks the longest name (a resubmitted CronWorkflow child). For the content,
  `propose` checks that the base commit is on main through the API and reads only fixed files that are regular, at most 1 MiB and
  UTF-8 (opened with `O_NONBLOCK`, so a FIFO is refused at once). It never drops a person's commit on the bump branch
  (`git push --force-with-lease`); when a commit there is not a bot's, the run changes nothing and fails, so the Workflow shows
  it until a person merges the pull request or deletes the branch.
- `charts/ci/files/<repository>-verify.yaml` are static, like the delivery templates. Each repository in `repositories`
  needs that file; the chart refuses a repository without one.

## Validation

Run `./scripts/test.sh` after every chart change (Helm 4, `jq`, `yq`, Python with `pyyaml`). Review the rendered diff of both charts.
Write docs in Korean and this file in English, following ISO 24495-1 and ASD-STE100.

Native EB deploys JAR/WAR from Nexus and verifies its recorded SHA-256 and size. Its bundle contains no Docker runtime or registry credential. The selected solution stack must match the native format and Java/Tomcat version.

EB instance roles never use AWSElasticBeanstalkWebTier. New environments run only the fixed bootstrap bundle until
a separate stack update scopes S3 access to their EB environment ID and logs to their environment name.
The workflow verifies that scope before uploading or executing user code. Existing environments keep their current
version during the scope-only update. Never treat a failed stack lookup as absence.
