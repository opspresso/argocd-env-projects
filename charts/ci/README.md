# charts/ci: agent* CI

`charts/ci`는 agent* 저장소의 검사를 GitHub Actions 대신 Argo Workflows에서 실행합니다. 연결된 저장소는 `opspresso/agent-plugins`와 `opspresso/agent-forge`입니다.

| 저장소 | WorkflowTemplate | namespace |
| --- | --- | --- |
| `opspresso/agent-plugins` | `agent-plugins-verify` | `agent-ci` |
| `opspresso/agent-forge` | `agent-forge-verify` | `agent-ci-docker`. Kubernetes 검사의 Sandbox Job은 `agent-ci-forge` |
| `opspresso/agent-forge` 릴리즈 태그 | `agent-forge-release` | `agent-release`([릴리즈](#릴리즈)) |

## 흐름

1. GitHub가 저장소 webhook으로 `https://ci-hooks.<hostname.public>/github`에 이벤트를 보냅니다(`eks-demo`: `https://ci-hooks.demo.opsp.dev/github`).
2. EventSource `github`가 서명(`X-Hub-Signature-256`)을 webhook secret으로 확인하고, 맞지 않는 요청은 버립니다.
3. 저장소 이름의 Sensor가 이벤트를 고릅니다.
   - `pull_request`의 `opened`·`synchronize`·`reopened`: PR head commit을 검사합니다. head가 그 저장소 자신의 브랜치인 PR만 받습니다.
     fork에서 온 PR에는 CI가 돌지 않습니다.
   - `refs/heads/main`으로의 `push`(브랜치 삭제 제외): main의 새 head를 검사합니다.
4. Sensor는 `<저장소>-verify` WorkflowTemplate을 참조하는 Workflow를 그 WorkflowTemplate의 namespace에 만듭니다.
   전달하는 값은 `repo`·`sha`·`ref`·`event`·`pr`·`base`뿐입니다.
   `base`는 비교 기준 commit입니다. PR은 `pull_request.base.sha`(base 브랜치의 끝), main push는 `before`(이전 main head)입니다.
5. Workflow는 deploy key로 그 commit을 가져와 검사합니다. 검사 내용은 저장소마다 다릅니다([agent-plugins-verify](#agent-plugins-verify), [agent-forge-verify](#agent-forge-verify)).

webhook payload는 참고 값입니다. checkout은 template에 고정한 저장소만 가져오고, `sha`나 `base`가 40자리 commit SHA가 아니면 실패합니다.
Sensor는 argument가 되는 payload 값마다 filter를 둡니다. 두 commit은 40자리 hex, PR 브랜치 이름(`ref`)은 `^[A-Za-z0-9._/-]{1,255}$`, PR 번호는 0보다 큰 수만 받습니다.
문자열 filter는 모두 `{`와 `}`를 받지 않습니다. Argo controller는 global parameter 안의 `{{...}}`를 다시 평가하므로, 중괄호가 든 브랜치 이름은 controller에서 식을 실행할 수 있기 때문입니다.
저장소 코드를 실행하는 step의 container는 AWS 권한, Kubernetes token, credential을 받지 않습니다.
예외는 [agent-forge-verify](#agent-forge-verify)의 `publish`(코드를 실행하지 않음)와 `kubernetes`·`cleanup`([검사 token](#검사-token))뿐입니다.
deploy key는 이름이 `checkout`으로 시작하는 init container만 mount합니다. 다만 agent-forge의 `runtime` step은 노드 root를 얻을 수 있습니다([노드 격리](#노드-격리)).

step 출력도 controller가 다시 평가합니다. Argo는 task 출력(예: `tasks.publish.outputs.parameters.image`)을 다음 step의 입력에 넣을 때
그 값 안의 `{{...}}`를 다시 치환합니다. 출력은 각 namespace의 executor token(`ci-verify`)이 WorkflowTaskResult로 씁니다. 이 token은
만료되지 않고 노드 root로 읽을 수 있으므로, admission policy `agent-ci-task-results`가 `agent-ci`·`agent-ci-docker`에서 parameter의
이름·값·default·globalName과 `outputs.result`·`exitCode`에 `{{`나 `}}`가 있거나 output artifact가 있는 task result의 생성과 수정을 거부합니다
(`failurePolicy: Fail`). 정상 출력에는 둘 다 없습니다. `publish`는 image digest를 쓰고, `outputs.result`를 읽는 template이 없어 Argo가 step의
stdout을 모으지 않으며, output artifact를 선언한 template이 없습니다(controller에 artifact 저장소와 로그 보관 설정이 없습니다).

## agent-plugins-verify

`agent-plugins-verify`는 저장소 `scripts/check.sh`의 다섯 단계를 세 step으로 실행합니다.

- `python`: `python3 -m unittest discover -s scripts -p 'test_*.py'`, `python3 scripts/validate.py`
- `node`: `node --test scripts/test_html_*.mjs`
- `changes`: `base`와 `sha`의 merge base 이후 변경에 대한 `git diff --check`, plugin version 경고

`changes` step의 checkout은 `base`와 `sha`를 각각 64 commit 깊이로 가져오고, merge base가 없으면 448 commit을 더 가져옵니다.
그래도 없으면(각각 512 commit 안에 공통 조상이 없으면) 실패합니다. plugin version 경고는 `check.sh`처럼 출력만 하고 실패하지 않습니다.
main push의 `before`가 모두 0이면(push가 main을 만든 경우) 비교할 commit이 없으므로 이 두 검사를 건너뛰었다고 출력합니다.
`changes` step의 script는 agent-plugins `scripts/check.sh` 4·5단계를 따릅니다. `check.sh`의 이 단계가 바뀌면 template도 함께 바꿉니다.

검사 Pod는 DNS, Kubernetes API server(Argo executor의 결과 보고), 공인 주소의 SSH(22)에만 나갈 수 있습니다.

## agent-forge-verify

Docker Hub의 익명 다운로드 한도 때문에 검사가 중단되지 않도록 이 워크플로의 Docker Hub 공개 이미지는 `mirror.gcr.io`에서 다이제스트로 받습니다.
이미지를 바꿀 때는 원본과 공개 캐시에서 `docker buildx imagetools inspect`로 인덱스의 SHA-256이 같은지 확인합니다.
`runtime` Pod의 전용 Docker 데몬도 Docker Hub 조회에 이 캐시를 사용합니다. 다른 워크플로와 실행기의 설정에는 적용하지 않습니다.


`agent-forge-verify`는 agent-forge `.github/workflows/verify.yml`의 검사를 namespace `agent-ci-docker`에서 실행합니다.
`runtime` step은 Docker daemon이 필요하므로 Pod마다 privileged dind sidecar를 둡니다. Pod Security `baseline`인 `agent-ci`는 이 sidecar를 거부하므로
`agent-ci-docker`(Pod Security `privileged`)를 따로 씁니다.

| step | 실행 내용 | 받는 권한 |
| --- | --- | --- |
| `checks` | `pnpm typecheck`, `pnpm lint`, `pnpm test --maxWorkers=2`, `pnpm build` | 없음 |
| `runtime` | `pnpm build`, agent-models build, `command`·`full`·application image build, `test:identity`·`polling`·`checkpoint`·`integration`·`git`·`gitlab`·`models`·`sandbox`·`package`. 끝에 `command` image를 handoff volume에 저장 | container에는 없음. Pod 안의 privileged Docker daemon을 쓰므로 노드 root를 얻을 수 있습니다([노드 격리](#노드-격리)) |
| `publish` | handoff의 image를 `<scratchRegistry>/agent-forge-sandbox:<Workflow 이름>`에 push하고 digest를 출력 | ServiceAccount `ci-forge-publish`(EKS Pod Identity, scratch ECR push) |
| `kubernetes` | `publish`의 image digest로 `pnpm test:kubernetes`(CI mode) 실행 | ServiceAccount `ci-forge-kube`의 token(`agent-ci-forge`의 Role `ci-forge-check`). [검사 token](#검사-token)의 container에만 있습니다 |

- `checks`와 `runtime`은 동시에 시작합니다. `publish`는 `runtime` 뒤에, `kubernetes`는 `publish` 뒤에 실행합니다.

### 검사 token

`kubernetes` step과 exit handler의 `cleanup` step은 ServiceAccount `ci-forge-kube`로 실행합니다. token은 volume `kube-api`에서 받습니다.

- `kube-api`은 projected volume입니다. 내용은 token(1시간), `kube-root-ca.crt`의 CA, namespace입니다.
- kubelet이 token을 그 Pod에 묶어 발급하고 만료 전에 갱신합니다. token은 Pod가 지워지면 효력을 잃습니다.
- kubectl과 검사가 쓰는 container만 이 volume을 `/var/run/secrets/kubernetes.io/serviceaccount`에 mount합니다. 그 container는 `cleanup` init container, `kubernetes`의 main container, `cleanup` step입니다.
- checkout init container와 Argo executor container는 이 volume을 mount하지 않습니다. executor는 같은 경로에 `ci-verify.service-account-token`을 mount합니다.

template의 `automountServiceAccountToken: true`로는 token을 받을 수 없습니다. 이유는 다음과 같습니다.

- Argo 4.1.6은 이 값이 false일 때만 Pod에 씁니다(`workflow/controller/workflowpod.go` `setupServiceAccount`).
- 값을 쓰지 않은 Pod는 ServiceAccount의 `automountServiceAccountToken: false`를 따르므로 token이 없습니다.
- token이 없으면 kubectl이 `localhost:8080`에 연결하려다 실패합니다.

`scripts/ci_contract.py`가 이 규칙을 검사합니다. 검사 내용은 다음과 같습니다.

- 어떤 step도 `automountServiceAccountToken`을 쓰지 않습니다.
- Role이 묶인 ServiceAccount로 실행하는 step은 위 내용 그대로의 volume `kube-api` 하나만 token volume으로 둡니다. checkout을 뺀 모든 container가 그 volume을 그 경로에 읽기 전용으로 mount합니다.
- 그 밖의 step과 Workflow 수준 volume에는 token volume이 없습니다.
- `runtime`은 NodePool `ci-docker`(taint `opspresso.com/ci-docker`)에서 실행합니다. dind sidecar만 privileged이고, 검사 container는
  uid 65534로 socket(group 65534)에 접근합니다.
- `runtime`의 checkout init container는 `opspresso/agent-models`를 agent-forge `scripts/fixtures/agent-models.ref`의 commit으로 가져옵니다.
  이 파일이 없거나 40자리 commit SHA가 아니면 `runtime`이 실패합니다.
- `publish`는 고정한 image(`amazon/aws-cli`, `crane`)만 실행하고 저장소 코드를 실행하지 않습니다. deploy key도 mount하지 않습니다.
  Pod Identity agent(169.254.170.23:80)에는 이 step의 Pod만 나갈 수 있습니다(NetworkPolicy `ci-publish`).
- `publish`는 layer를 모두 담은 image만 게시합니다. `urls`가 있는 layer는 image를 실행하는 노드가 그 주소에서 받아 오기 때문입니다.
  archive는 `runtime`의 저장소 코드가 쓰고, crane은 그 `manifest.json`을 Go로 읽습니다(key 대소문자 무시, link 따라감). 그래서 archive를
  글자로 검사하면 crane과 다르게 읽을 수 있습니다. `publish`는 Pod 안의 registry(`crane registry serve`)에 먼저 push하고, crane이 만든
  manifest에 `urls`가 없고 media type이 `docker save`의 세 가지뿐일 때만 그 image를 scratch ECR로 복사합니다. 아니면 실패하고 ECR에는
  아무것도 올리지 않습니다. 이 registry는 upload를 메모리에 두므로 image가 크면 `publish`가 메모리 한도(2Gi)로 실패합니다.
- handoff volume(PVC)은 Workflow가 끝나면 성공·실패와 관계없이 지웁니다(`volumeClaimGC: OnWorkflowCompletion`).
- 모든 step의 Pod는 끝나면 성공·실패와 관계없이 지웁니다(`podGC: OnPodCompletion`). `kubernetes` step의 ServiceAccount token은 Pod에
  묶여 있어 Pod와 함께 효력을 잃습니다. step의 출력은 Loki에서 읽습니다.
- `runtime`의 script는 agent-forge `verify.yml`의 runtime job을 따릅니다. 그 파일이 남아 있는 동안에는 둘을 함께 바꿉니다.
- `agent-ci-docker`의 Pod는 DNS, Kubernetes API server, 공인 주소의 SSH(22)·HTTP(80)·HTTPS(443)에만 나갈 수 있습니다.

### 노드 격리

`runtime` step의 저장소 코드는 privileged dind daemon에 container를 만들 수 있으므로 노드의 root 권한을 얻을 수 있습니다. 그래서 이 step은
NodePool `ci-docker`에서만 실행합니다(terraform-env-opsp `demo/7-eks-shared`). CI step 중에는 `runtime`만 이 pool의 taint를 허용합니다.
자격 증명을 가진 step(`publish`, `kubernetes`)과 GitHub Actions runner(`gha-runners`)는 이 노드에서 실행하지 않습니다.
`scripts/ci_contract.py`가 privileged step만 이 pool에 있는지 확인합니다.

노드 root로 얻을 수 있는 것은 다음과 같습니다.

- 같은 노드에서 실행 중인 다른 `runtime` Pod(같은 저장소의 다른 PR이나 main)의 파일과 checkout deploy key(읽기 전용)
- executor token `ci-verify.service-account-token`. Argo 4.1.6은 executor token을 Secret에서만 mount하므로 만료되지 않는 token입니다.
  이 token의 권한은 `agent-ci-docker`의 `workflowtaskresults` 생성·수정뿐이고, policy `agent-ci-task-results`가 출력에 식을 넣지 못하게 합니다.
- 노드 역할. 모든 Auto Mode 노드가 같은 역할을 씁니다. 계정의 모든 ECR 저장소에서 image를 받을 수 있고(`AmazonEC2ContainerRegistryPullOnly`,
  `AmazonEKSWorkerNodeMinimalPolicy`), cluster access entry(EC2 유형)로 `AmazonEKSAutoNodePolicy`를 받습니다.
- 노드의 network namespace. Pod의 NetworkPolicy가 적용되지 않으므로 다음에 닿습니다.
  - 노드 security group이 허용하는 VPC 안의 서비스
  - Loki push API(`addon-loki/loki:3100`). 인증(`auth_enabled: false`)과 NetworkPolicy가 없으므로 아무 stream에나 로그를 쓸 수 있습니다.
  - 다른 노드의 Pod 중 ingress NetworkPolicy가 없는 것
- 모든 taint를 허용하는 DaemonSet의 Pod token. eks-demo에서는 다음 둘이고, 둘 다 Node를 수정할 수 없습니다(2026-12-11 확인).
  - `addon-alloy/alloy`: 모든 namespace의 Pod 읽기
  - `addon-prometheus/prometheus-node-exporter`: 없음

이 노드의 taint `opspresso.com/ci-docker`가 지워지면 다른 Pod가 이 노드에 배치될 수 있습니다. kubelet 자격 증명으로는 자기 노드의 taint를
바꿀 수 없습니다(NodeRestriction). 모든 Node를 수정할 수 있는 `kube-system/efs-csi-node`는 terraform-env-demo `demo/5-eks/30-eks.tf`에 적은
taint만 허용하므로 `ci-docker`·`gha-runners`·Agent Forge Sandbox pool에서 실행하지 않습니다. 모든 taint를 허용하는 DaemonSet을 새로 들일
때는 그 token에 Node 수정 권한이 없는지 확인합니다.

### PR의 Kubernetes 검사

`publish`와 `kubernetes`는 main push에서 항상 실행합니다. PR에서는 `kubernetesCheck.onPullRequest`가 `true`일 때만 실행합니다(지금 `true`).
이 값은 ConfigMap `ci-settings`의 `kubernetes-on-pull-request`로 WorkflowTemplate에 전달됩니다. `false`이면 PR Workflow에서 두 step은 `Skipped`입니다.

`onPullRequest`는 다음이 모두 운영 중인지 확인한 뒤에만 켭니다. 2026-12-11에 eks-demo에서 확인하고 켰습니다.

- admission policy `agent-ci-forge-sandboxes`와 그 binding
- NodePool `ci-sandboxes`와 `ci-docker`(terraform-env-opsp `demo/7-eks-shared`)
- `agent-ci-forge`의 ResourceQuota `ci-ceiling`, NetworkPolicy `ci-sandboxes`
- mutex `agent-ci-forge`와 Job 정리(아래)
- Sensor의 fork PR 차단(head 저장소 filter)

### Kubernetes 검사의 경계

`kubernetes` step은 저장소 코드이고 `agent-ci-forge`에 Job을 만들 수 있습니다. 다음이 그 범위를 제한합니다.

| 제한 | 내용 |
| --- | --- |
| Pod Security | `agent-ci-forge`는 `baseline`입니다 |
| admission policy `agent-ci-forge-sandboxes`: Pod | `agent-ci-forge`의 Pod(생성·수정, ephemeral container 포함)는 `hostUsers: false`, nodeSelector `karpenter.sh/nodepool: ci-sandboxes`, toleration은 `agent-forge/workspace`(와 Kubernetes 기본 not-ready·unreachable)만, ServiceAccount `sandbox`에 token 없음, volume은 `emptyDir`만, image는 `<scratchRegistry>/agent-forge-sandbox@sha256:`로 시작하는 것만 허용합니다. `image` volume은 노드가 자기 자격 증명으로 어떤 private image든 받아 오게 하므로 거부합니다 |
| admission policy: token | `agent-ci-forge`의 ServiceAccount token은 1시간 이하만 발급합니다. 검사는 `controller`의 token을 30분으로 요청합니다. token을 Pod나 Secret에 묶을 수는 없습니다. 묶을 대상은 같은 namespace에 있어야 하는데 검사는 다른 namespace에서 실행하고 Secret을 만들 수 없기 때문입니다 |
| admission policy: quota | `ci-forge-kube`가 만드는 ResourceQuota는 `sandbox-count`뿐입니다. 다른 이름은 검사가 지울 수 없어서, `pods: 0` 같은 quota가 이후 검사를 모두 막을 수 있기 때문입니다 |
| admission policy 공통 | 한 policy가 Pod·token·ResourceQuota를 모두 다룹니다(AppProject `ci`가 이 이름과 `agent-ci-task-results`만 허용). 각 규칙은 자기 resource에만 적용되므로 type checking 경고가 status에 나옵니다. 정책 평가가 실패해도 거부합니다(`failurePolicy: Fail`) |
| RBAC | `ci-forge-kube`는 `agent-ci-forge`의 Role `ci-forge-check`만 받습니다: ServiceAccount `controller`의 token 발급, ResourceQuota 생성과 `sandbox-count`의 수정·삭제, `ci-ceiling` 읽기, Pod·Job 읽기·삭제, Event 읽기. Secret 읽기, RBAC 변경, Pod 직접 생성은 없습니다. `controller`(검사가 Forge의 Kubernetes provider에 주는 계정)는 Job 읽기·생성·삭제와 Pod 읽기·exec만 받습니다 |
| ResourceQuota `ci-ceiling` | Pod·Job 수와 `requests.cpu`는 `maxPods`, `requests.memory`는 `maxPods`Gi, `limits.memory`는 `2 × maxPods`Gi, PVC·Service는 0입니다. CI는 이 quota를 수정할 수 없습니다. agent-forge `scripts/kubernetes-check.ts`의 CI mode는 label `ci.opspresso.com/forge-check=true`인 이 quota가 없으면 실행하지 않습니다 |
| NetworkPolicy `ci-sandboxes` | Sandbox Pod는 연결을 받지 않고, DNS와 API server(443)에만 나갈 수 있습니다 |
| 동시 실행 | `kubernetes` step은 mutex `agent-ci-forge`를 잡습니다. 한 번에 한 검사만 실행합니다 |
| 정리 | `kubernetes` step은 시작 전에, exit handler는 Workflow가 끝날 때 같은 mutex 아래에서 `app.kubernetes.io/name=agent-forge-sandbox` Job을 지웁니다 |

`kubernetesCheck.maxPods`는 terraform-env-opsp `ci_sandbox_max_pods`와 같게 유지합니다. NodePool `ci-sandboxes`의 node 한도가 이 값에서 나옵니다.
scratch ECR 저장소 `agent-ci/agent-forge-sandbox`의 image는 push 후 3일이 지나면 지워집니다.

## 릴리즈

agent-forge의 새 릴리즈 태그 `vX.Y.Z`는 Workflow `agent-forge-release`를 시작합니다. 지금은 `release.mode: dry`입니다.
gate와 build만 실행하고, image를 게시하거나 배포하지 않습니다. 게시는 GitHub Actions `release.yml`이 계속 합니다.

**시작 조건:** Sensor `agent-forge-release`는 다음 조건을 모두 만족하는 `push` 이벤트만 받습니다.
- `ref`가 `refs/tags/vMAJOR.MINOR.PATCH`입니다. 앞자리 0과 접미사는 받지 않습니다.
- `created: true`이고 `deleted: false`입니다. 옮긴 태그와 지운 태그는 받지 않습니다.
- 전달하는 값은 `repo`·`ref`·`hint`(push 이벤트의 `after`, 태그가 가리킨 객체)뿐입니다.
- GitHub는 태그를 한 번에 3개보다 많이 push하면 push 이벤트를 보내지 않습니다. 릴리즈 태그는 하나씩 push합니다.

**step과 권한:**

| step | 실행하는 코드 | 자격 증명 | 노드 |
| --- | --- | --- | --- |
| `gate` | 없음(git, jq, kubectl) | `checkout` init container만 deploy key. 나머지 container는 `ci-release-gate` token(`agent-ci-docker`의 Workflow 읽기만) | `core-2c` |
| `build` | 태그 commit의 Dockerfile(`RUN` 포함) | 없음. ServiceAccount `ci-release-build`(Role 없음). deploy key·AWS 권한·Kubernetes token 없음 | `ci-release`(taint `opspresso.com/ci-release`), Pod마다 새 노드 |

gate는 commit이 통과하면 그 commit의 파일(`git archive`)과 SHA를 handoff claim에 씁니다. build는 GitHub에 접근하지 않고 이 claim에서 소스를 읽습니다.

**gate가 확인하는 것:** 하나라도 맞지 않으면 Workflow가 실패합니다.
1. 태그가 push 이벤트의 `hint`와 같은 객체를 가리킵니다. 그 사이에 옮긴 태그는 거부합니다.
2. 태그의 commit이 main의 조상입니다.
3. 그 commit의 `package.json` `version`이 태그(`v` 제외)와 같습니다.
4. 검증 근거가 있습니다. `agent-ci-docker`의 verify Workflow 중 하나가 `Succeeded`이고 `checks`·`runtime`·`publish`·`kubernetes`가 모두 `Succeeded`입니다. `Skipped`는 통과가 아닙니다.
   - 그 Workflow의 commit은 태그 commit이거나, 같은 tree를 가진 commit(main에 그대로 들어간 PR head)입니다.
   - 태그 commit의 verify가 아직 없거나 실행 중이면 최대 70분 기다립니다.
   - 태그 commit의 verify가 모두 끝났는데 통과한 것이 없으면 바로 실패합니다. verify Workflow를 `argo retry`로 다시 실행한 뒤 이 Workflow를 다시 실행합니다.
     릴리즈 Workflow는 `argo resubmit -n agent-release <Workflow>`로 다시 실행합니다. `-p`(parameter)나 `--entrypoint` 없이 실행합니다. 같은 template과 arguments로 새 Workflow를 만듭니다.
     policy `agent-release-workflows`는 끝난 Workflow를 다시 실행하는 `argo retry`를 거부합니다. retry는 실패한 Pod를 같은 이름으로 다시 만들므로, 저장소 코드 Pod가 실패한 시도의 노드를 고르게 됩니다.
     `--entrypoint`도 거부합니다. `argo resubmit -p`는 거부되지 않지만 다른 태그의 릴리즈가 되므로 쓰지 않습니다.

**build:** gate가 넘긴 소스로 두 image를 `linux/arm64`로 build하고 `org.opencontainers.image.revision` label에 commit을 넣습니다.
- application image(`.`)와 full Sandbox image(`sandbox`, `--target full`)를 만듭니다.
- 공통 서비스 릴리즈(agent-platform `service-release.yml`)와 같은 검사를 실행합니다. 검사는 application의 `process.arch`, 두 image의 revision label, Sandbox의 `node`·`git`·`codex`·`claude`·`opencode` 버전과 `/opt/workspace` 파일입니다.
- 마지막에 두 image의 작업 디렉터리와 `/opt`의 파일 목록(경로, 권한, 크기) SHA-256을 출력합니다.

**dry 실행 비교:** GitHub가 같은 태그로 게시한 `v<x>`·`sandbox-v<x>`와 비교합니다.
build는 재현되지 않으므로 digest는 비교하지 않습니다. 로컬에서 같은 명령을 실행해 파일 목록 값이 같은지 확인합니다.

```bash
image=<ECR>/agent-forge:v<x>   # Sandbox는 :sandbox-v<x>
docker run --platform linux/arm64 --rm --network none --entrypoint sh "$image" -c \
  'find "$PWD" /opt -xdev \( -type f -o -type l \) -print0 | xargs -0 stat -c "%n %a %s" | LC_ALL=C sort | sha256sum'
```

**격리:**
- namespace `agent-release`에서는 PR 코드를 실행하지 않습니다. Workflow는 `ci-sensor`만 만들고, Sensor는 `workflowTemplateRef`와 `arguments`만 넣습니다.
  admission policy `agent-release-workflows`는 이 namespace의 Workflow가 `spec.workflowTemplateRef`(이름만)와 `spec.arguments`만 갖게 합니다.
  arguments는 parameter(`name`·`value`·`default`)만 받고, 값과 기본값에 `{{`·`}}`가 있으면 거부합니다. controller가 arguments도 template으로 치환하기 때문입니다.
  `entrypoint`로 gate를 건너뛸 수 없습니다. 변경은 `shutdown`·`suspend`만 허용하고, template과 arguments는 바꿀 수 없습니다.
- `build`는 privileged dind로 노드 root를 얻을 수 있습니다. 노드 root는 그 노드에 있는 Pod의 volume과 노드 자격 증명을 읽을 수 있습니다.
  PR 코드가 노드 root를 얻을 수 있는 `ci-docker`에서는 release image를 build하지 않습니다.
- admission policy `agent-release-pods`가 이 namespace의 Pod를 다음과 같이 제한합니다. k3s v1.37.3에서 Argo v4.1.6이 만든 gate·build Pod가 허용되고, 규칙을 하나씩 어긴 Pod가 거부되는 것을 확인했습니다.
  - CI 노드에서 실행될 수 있는 Pod는 자격 증명이 없어야 합니다. 이런 Pod는 NodePool `ci-release`·`ci-docker`·`ci-sandboxes`의 taint(`opspresso.com/ci-release`, `opspresso.com/ci-docker`, `agent-forge/workspace`)나 모든 taint를 허용하거나, `ci-release`를 고른 Pod입니다.
    자격 증명이 없는 Pod는 `ci-release-build`로 실행하고, ServiceAccount token과 image pull Secret이 없으며, volume은 emptyDir·claim·image와 executor token뿐입니다.
  - 자격 증명이 없는 Pod는 반드시 `ci-release`를 고릅니다. 그래서 저장소 코드는 다른 pool의 노드에서 실행되지 않습니다.
  - 자격 증명이 없는 Pod는 node label `node-restriction.kubernetes.io/ci-release-run`을 자기 Pod 이름으로 고릅니다(nodeSelector `{{pod.name}}`).
    NodePool `ci-release`는 이 label을 `Exists`로 요구하므로 Karpenter는 그 값을 가진 새 노드를 만듭니다. 그 노드에 맞는 Pod는 그 Pod 하나뿐입니다.
    kubelet은 `node-restriction.kubernetes.io/` label을 쓸 수 없으므로(NodeRestriction), 저장소 코드가 root를 얻어도 다음 Pod를 자기 노드로 부르지 못합니다.
    그래서 노드 하나는 평생 저장소 코드 Pod 하나만 실행합니다. 동시 실행, 순차 실행, step의 `retryStrategy` 재시도(새 Pod 이름) 모두 새 노드를 씁니다.
    `argo retry`는 실패한 Pod를 같은 이름으로 다시 만들므로 policy `agent-release-workflows`가 거부합니다. `argo resubmit`은 새 이름을 씁니다.
    예외: Argo는 시작 전에 사라진 `Pending` Pod를 같은 이름으로 다시 만듭니다. 같은 시도이고 입력이 같으므로 같은 노드를 써도 됩니다.
    kubelet은 자기 노드에 `karpenter.sh/do-not-disrupt` annotation을 달 수 있습니다. 쓴 노드가 남아도 다른 이름의 Pod는 그 노드에 맞지 않습니다.
  - 순서: terraform-env-opsp의 NodePool `ci-release` 변경(이 label의 `Exists` 요구, `consolidateAfter: 0s`)을 이 chart보다 먼저 적용합니다.
    반대 순서이면 Karpenter가 노드를 만들지 못해 build·update·propose가 `Pending`으로 남습니다(실행되지 않는 쪽으로 실패합니다).
  - 비용: 저장소 코드 Pod마다 새 노드를 기다리고 image를 새로 받습니다. 쓴 노드는 다시 쓸 수 없으므로 `consolidateAfter: 0s`로 바로 지웁니다.
    `limits.cpu: 16`은 노드 2개이므로, 쓴 노드가 지워지는 동안 재시도와 다른 실행이 겹치면 한쪽이 기다립니다.
    pin 실행은 `update`와 `propose`에 노드를 하나씩, 차례로 씁니다(아래 [Sandbox pin 갱신](#sandbox-pin-갱신)).
  - 예외 하나: pin 갱신의 `propose`(ServiceAccount `ci-release-propose`, GitHub App 키)는 자격 증명을 가지고 `ci-release`에서 실행합니다.
    조건은 위와 같은 새 노드(`ci-release` 선택, run label이 자기 Pod 이름)이고, toleration은 `ci-release` taint와 NoExecute 기본값뿐입니다.
    privileged·host network·PID·IPC·hostPath를 쓰지 못하고, Secret 규칙도 그대로 적용됩니다. 다른 ServiceAccount에는 이 예외가 없습니다.
    자격 증명이 없는 Pod처럼 ServiceAccount token을 mount하지 않고(`automountServiceAccountToken: false`) image pull Secret도 없어야 합니다.
    `ci-release-propose` Pod는 이 조건에서만 허용합니다. `core-2c`를 포함한 다른 곳의 `ci-release-propose` Pod는 거부합니다.
    이유와 남은 위험은 [Sandbox pin 갱신](#sandbox-pin-갱신)에 있습니다.
  - privileged container와 host network·PID·IPC는 자격 증명이 없는 Pod만 씁니다. hostPath는 어떤 Pod도 쓰지 않습니다.
  - 그 밖의 Pod(위 `propose` 예외 제외)는 required node affinity `karpenter.sh/nodepool In [core-2c]`로 NodePool `core-2c`에서만 실행합니다.
    `core-2c`는 플랫폼 서비스만 실행합니다(on-demand). 허용 목록(`In`)이므로 CI NodePool과 Runway tenant 앱의 `general`, 새로 생기는 NodePool은 모두 제외됩니다.
  - 그 밖의 Pod는 toleration도 `core-2c`의 taint(`opspresso.com/tier=core`)와 admission이 붙이는 NoExecute 기본값(`node.kubernetes.io/not-ready`, `unreachable`)만 가집니다.
    kubelet은 자기 노드의 pool label은 바꿀 수 있지만 taint는 바꿀 수 없습니다. 그래서 taint가 있는 NodePool의 노드는 label을 바꿔도 자격 증명을 가진 Pod를 받지 못합니다.
  - 남은 위험: `general`에는 taint가 없습니다. `general` 노드의 root는 자기 노드의 label을 `karpenter.sh/nodepool=core-2c`로 바꿔 자격 증명을 가진 Pod를 받을 수 있습니다.
    막으려면 kubelet이 쓸 수 없는 label(`node-restriction.kubernetes.io/` 접두사)을 `core-2c`에 두고 그 label을 고르게 해야 합니다. 이 변경은 `core-2c` 노드를 교체합니다.
  - `core-2c`의 자격 증명 step은 request를 작게 둡니다. Pod 실효 request(Argo `wait` container 10m/64Mi 포함)는 `gate` 60m/192Mi, `fetch` 60m/128Mi, `post` 50m/96Mi입니다.
    `post`는 init container에서 실행하므로, Pod 실효 request는 init container의 request와 main(10m/32Mi)·`wait` container의 합 중 큰 값입니다.
    `gate`의 memory request는 128Mi(limit 1Gi)이며 첫 dry 실행에서 실제 사용량을 잽니다.
    `core-2c`는 m7g.large이고, 작성 시점의 여유는 약 850m CPU와 1.4Gi memory입니다. NodePool `limits.nodes: 2`이므로 노드가 가득 차면 Karpenter가 두 번째 노드를 만듭니다.
    그 노드는 on-demand이고 `consolidateAfter: Never`이므로 남습니다. 두 노드가 모두 차면 Pod는 자리가 날 때까지 `Pending`으로 기다립니다.
  - `core-2c`는 zone `ap-northeast-2c`뿐입니다. 그래서 `gate`·`fetch`가 먼저 쓰는 claim이 2c에 묶이고, 그 claim을 쓰는 `ci-release` step(`build`, `update`, `propose`)도 2c에서만 실행합니다.
  - executor token 외의 Secret volume은 그것이 필요한 ServiceAccount만 mount합니다. `release-checkout-agent-forge`는 `ci-release-gate`·`ci-release-fetch`, `release-github-app`은 `ci-status`·`ci-release-propose`만 mount합니다.
  - projected volume과 env로 Secret을 읽지 않습니다. 노드 이름으로 Pod를 배치하지 않고, ephemeral container를 붙이지 않습니다.
  - 이 namespace의 Role은 Secret을 읽지 않고, ClusterRole을 binding하지 않습니다(`scripts/ci_contract.py`).
- executor token(`ci-release.service-account-token`)은 Argo 4.1.6이 build Pod의 init·wait container에도 mount합니다. 이 token의 권한은 이 namespace의 WorkflowTaskResult create·patch뿐입니다.
  - `ci-release` 노드의 root는 이 token으로 어떤 릴리즈 Workflow의 step 결과든 바꿔 보고할 수 있습니다. policy `agent-ci-task-results`는 그 결과의 `{{`·`}}`와 output artifact를 거부합니다.
  - 그래서 step 출력을 읽는 step은 없습니다. 모든 step은 태그를 Workflow parameter에서 받고, build는 gate가 claim에 쓴 소스와 commit을 씁니다. build는 자기 image를 어차피 제어합니다.
- 자격 증명은 비밀값마다 다른 SecretStore로 읽습니다. 각 store의 역할(terraform-env-opsp)은 그 비밀값 하나만 읽습니다.
  - SecretStore `agent-release`: 역할 `agent-release-secrets`, Secrets Manager `/agent-release/checkout-agent-forge`
  - SecretStore `agent-release-github-app`(commit status와 함께 렌더링): 역할 `agent-release-github-app`, `/agent-release/github-app-key`
  ClusterSecretStore `secrets-manager`는 이 namespace를 허용하지 않습니다. 이 경로는 그 store의 `/k8s/*` 밖에 있습니다.
- **trust의 한계:** 역할 `agent-release-secrets`의 trust는 External Secrets controller의 역할(`pod-role--external-secrets`)입니다. 그래서 trust는 SecretStore를 구분하지 못합니다.
  controller가 처리하는 어느 namespace의 SecretStore든 이 역할을 지정할 수 있습니다.
  - SecretStore·ClusterSecretStore를 만들 수 있는 주체는 AppProject `ci` 밖에도 있습니다(argocd-env-addons `charts/argo-cd`).
    - AppProject `apps`·`addons`: 모든 namespace와 cluster 범위의 모든 종류
    - AppProject `projects`: `app-*` namespace의 모든 namespaced 종류
    - Argo CD local account `mcp`: 모든 project에서 application을 만들고 sync합니다.
    - cluster admin
  - admission policy `agent-release-secret-stores`는 위 주체 모두에 적용됩니다. 표 `storeOf`가 역할마다 그 역할을 쓸 수 있는 SecretStore 하나(namespace/이름)를 정합니다.
    `agent-release-secrets`는 `agent-release/agent-release`, `agent-release-github-app`은 `agent-release/agent-release-github-app`이고, 그 store도 다른 역할 없이 그 역할 하나만 가져야 합니다.
    새 역할은 표에 한 줄만 더합니다.
    - 확인하는 필드는 External Secrets 2.15 CRD의 AWS 역할 필드 전부입니다: store의 `provider.aws.role`·`additionalRoles`, generator `ECRAuthorizationToken`·`STSSessionToken`의 `role`, `ClusterGenerator`의 같은 두 spec.
    - ClusterSecretStore, 표에 없는 store, 이 역할을 쓰는 generator는 거부합니다.
    - 역할 문자열에 역할 이름이 들어 있으면(대소문자, partition, path, 앞뒤 공백·줄바꿈과 무관) 이 역할로 봅니다. `release.secretsRoleArn`이나 `githubApp.secretsRoleArn`이 다른 역할을 가리키면 chart 렌더링이 실패합니다.
    - 이 policy는 릴리즈 mode와 관계없이 항상 렌더링합니다. 릴리즈를 꺼도 IAM 역할과 그 trust는 남기 때문입니다.
  - `scripts/ci_contract.py`도 이 chart가 SecretStore를 `agent-release`에만 두는지 검사합니다.
- 이 namespace의 checkout key는 `agent-ci-docker`의 key와 다른 읽기 전용 deploy key입니다(`/agent-release/checkout-agent-forge`).

**배포 조건:** 릴리즈는 `release.registry`가 있을 때만 렌더링됩니다. argocd-env-addons가 AppProject `ci`의 `agent-release` 허용과 함께 이 값을 넘깁니다.
그 전에는 이 chart가 `agent-release`의 리소스를 만들지 않습니다. AppProject `ci`는 policy `agent-release-pods`·`agent-release-workflows`·`agent-release-secret-stores`와 그 binding도 이름으로 허용해야 합니다. 허용하지 않으면 동기화가 실패합니다.
dry 실행 전에 terraform-env-opsp `demo/7-eks-shared`(역할 `agent-release-secrets`, NodePool `ci-release`)와 terraform-env-demo `demo/4-role`(External Secrets의 assume 허용)을 apply하고, checkout key를 Secrets Manager에 저장합니다.

**자격 증명 만들기:** 관리자가 `scripts/agent-release-keys.sh`를 한 번 실행합니다.
- 필요 조건: 계정 396608815058의 AWS 자격 증명, opspresso/agent-forge의 admin 권한이 있는 `gh`.
- 만드는 것: Secrets Manager `/agent-release/checkout-agent-forge`(agent-forge 읽기 전용 deploy key). 공개 키는 agent-forge의 deploy key로 등록합니다.
- dry 실행에 필요한 것은 이 key뿐입니다. 역할 `agent-release-secrets`도 이 secret 하나만 읽습니다.
  GitHub App 키와 argocd-env-apps 키는 그것을 쓰는 step과 함께, secret마다 다른 역할로 추가합니다.
- 개인 키는 출력하지 않고 명령줄 인자로도 넘기지 않습니다. 같은 이름의 secret이나 deploy key가 이미 있으면 아무것도 만들지 않고 멈춥니다.
- 값은 기본 key `aws/secretsmanager`로 암호화합니다. 역할 `agent-release-secrets`에는 다른 KMS key 권한이 없습니다.

### Sandbox pin 갱신

GitHub App이 설정되면(아래 [commit status](#commit-status-argoverify)의 조건) CronWorkflow `agent-forge-sandbox-pins`가 매일 00:17 UTC에
agent-forge Sandbox의 version pin을 각 계열의 최신 릴리즈로 올리는 bump PR을 만듭니다. GitHub Actions `sandbox-pins.yml`을 대신합니다.
새 major·언어 계열·0.x minor는 `held:`로 보고만 하고 적용하지 않습니다. 실행은 한 번에 하나입니다.

| step | 실행하는 코드 | 자격 증명 | 노드 |
| --- | --- | --- | --- |
| `fetch` | 없음(git) | `checkout` init container만 읽기 전용 deploy key(`ci-release-fetch`) | `core-2c` |
| `update` | main의 `pnpm install`, `pnpm update-sandbox` | 없음(`ci-release-build`) | `ci-release`, Pod마다 새 노드 |
| `propose` | 없음(python, git) | GitHub App 키(`ci-release-propose`), init container `propose`만 | `ci-release`, Pod마다 새 노드 |

- `fetch`는 main을 claim `source`에 archive로 쓰고, `update`는 그 파일로 pin 파일(`sandbox/Dockerfile`, `docs/VALIDATION.md`)과 보고를 claim `pins`에 씁니다.
- App이 있으면 namespace quota는 claim 4개, 6Gi입니다. 릴리즈의 handoff(2Gi)와 pin의 두 claim(1Gi씩)에, 지워지는 중인 이전 실행의 claim 하나를 더한 값입니다.
  여유가 없으면 Argo 4.1.6은 quota가 거부한 두 번째 claim을 첫 claim으로 잘못 기록하고 pin 실행을 `volume 'pins' not found`로 실패시킵니다(k3s에서 확인).
- 두 claim은 `update` 노드에 붙었던 적이 있습니다. 그 노드에서는 저장소 코드가 노드 root를 얻을 수 있습니다.
  - 파일 시스템: 노드 root는 claim에 조작한 ext4 image를 쓸 수 있습니다. claim을 mount하는 노드의 kernel과 EBS CSI driver가 그 image를 해석합니다.
    아래의 내용 검사는 이 계층을 다루지 않습니다. 그래서 `propose`는 공유 플랫폼 서비스가 실행되는 `core-2c`가 아니라,
    `update`처럼 자기만 쓰는 새 `ci-release` 노드에서 claim을 mount합니다. policy `agent-release-pods`는 이 ServiceAccount에만 이 예외를 허용합니다.
    policy는 `ci-release-propose` Pod를 이 조건에서만 허용하고, `core-2c`를 포함한 다른 곳에서는 거부합니다.
  - 남은 위험: 조작한 image로 `propose` 노드의 kernel을 장악하면 그 노드의 App 개인 키를 얻습니다.
    App 키로는 App이 설치된 모든 저장소에 대해 App 권한(Contents·Pull requests·Commit statuses)의 token을 만들 수 있습니다. `propose`가 받는 한 저장소 token보다 넓습니다.
  - 내용: `propose`는 claim의 내용을 그대로 믿지 않습니다.
    - base commit은 40자리 SHA이고 GitHub에서 main이거나 main의 조상이어야 합니다.
    - 각 파일은 symlink가 아닌 일반 파일, 1 MiB 이하, UTF-8이어야 합니다. 없으면 실패합니다(PR을 닫지 않습니다).
      FIFO와 directory도 거부합니다. 파일은 `O_NONBLOCK`으로 열므로 FIFO는 writer를 기다리지 않고 바로 거부합니다.
    - 보고는 PR 본문의 code block에 넣고, backtick과 `@` mention을 무력화합니다.
- `propose`는 agent-forge 하나에 `contents: write`, `pull_requests: write`만 가진 token을 받고, 끝나면 폐기합니다.
  - pin이 main과 같으면 열린 bump PR에 댓글을 달고 닫은 뒤 branch를 지웁니다.
  - bump branch `chore/bump-sandbox-pins`에 bot이 아닌 사람의 commit이 있으면(merge commit 포함) branch와 PR을 건드리지 않고 실패합니다.
    bot은 App bot과 이전 GitHub Actions bot(`github-actions[bot]`)입니다.
    사람이 PR을 merge하거나 branch를 지울 때까지 매일 실행이 실패로 남습니다. 그 뒤 실행은 다시 pin을 제안합니다.
    실패 이유는 step message에 있습니다. `propose`는 로그의 마지막 줄을 종료 message로 남깁니다(`FallbackToLogsOnError`). Pod는 끝나면 바로 지워집니다.
  - 그 밖에는 base에 pin을 적용한 commit을 App bot 이름으로 만들고 `git push --force-with-lease`로 branch를 바꾼 뒤 PR을 열거나 본문을 갱신합니다.
    branch가 이미 같은 pin을 가지고 있으면 push하지 않습니다.
- bump PR의 검사는 Argo verify입니다. push가 webhook으로 Argo verify를 시작하고, 그 결과는 commit status `argo/verify`([아래](#commit-status-argoverify))로 PR에 보고됩니다.
  bump PR은 GitHub Actions Verify에 의존하지 않습니다. App 권한은 Contents·Pull requests·Commit statuses뿐이고 `actions` 권한이 없으므로 `verify.yml`을 dispatch하지 않습니다.
- 필요한 것: GitHub App ID 두 개, Secrets Manager `/agent-release/github-app-key`, AppProject `ci`의 CronWorkflow 허용(argocd-env-addons).
- 전환: agent-forge의 GitHub Actions `sandbox-pins.yml`은 같은 일정(`17 0 * * *` UTC)으로 실행합니다. 이 Workflow가 처음 성공하면 바로 `sandbox-pins.yml`을 PR로 지웁니다.
  Dependabot 설정은 그대로 둡니다. 그때까지 두 workflow는 같은 시각에 실행되고, 첫날 같은 branch를 두고 겹칠 수 있습니다. 어느 경우에도 commit은 사라지지 않습니다.
  - `propose`는 `github-actions[bot]`의 commit을 bot의 commit으로 보고 branch를 바꿉니다.
  - `sandbox-pins.yml`은 App bot의 commit을 사람의 commit으로 보고 branch와 PR을 건드리지 않습니다.
  - 두 쪽 모두 `git push --force-with-lease`로 push합니다. 한쪽이 branch를 읽은 뒤 push하기 전에 다른 쪽이 push하면, 늦은 쪽의 push가 거부되고 그 실행은 실패합니다.
    다음 날 실행이 다시 제안합니다.
- 수동 실행: 다음 명령은 CronWorkflow와 같은 template으로 Workflow를 만듭니다. `-p`(parameter)나 `--entrypoint` 없이 실행합니다.
  실행 중인 pin Workflow가 있으면 mutex가 풀릴 때까지 기다립니다.

  ```bash
  argo submit -n agent-release --from cronwf/agent-forge-sandbox-pins
  ```
- CronWorkflow가 만드는 Workflow는 `workflowTemplateRef`와 `arguments`만 가지므로 policy `agent-release-workflows`가 허용합니다(k3s에서 확인).
- Pod 이름 길이: run label 값은 Pod 이름이고, label 값은 63자 이하여야 합니다.
  CronWorkflow가 만드는 Workflow 이름은 `agent-forge-sandbox-pins-<Unix 시각 10자리>`(35자)이고, `argo resubmit`은 `-`와 5자를 더합니다(41자).
  Argo 4.1.6은 Pod 이름을 `<Workflow>-<template>-<FNV-32a hash, 10자리 이하>`로 만듭니다. 그래서 `update`는 최대 59자, `propose`는 최대 60자입니다.
  `scripts/ci_contract.py`가 이 길이를 검사합니다. 한 Workflow의 두 node 이름이 같은 32-bit hash를 가질 때만 Argo가 64-bit hash(20자리)를 씁니다.
  그때는 API server가 Pod를 거부하고 실행이 실패합니다.
- 비용과 용량: pin 실행 하나가 `ci-release` 노드 두 개(`update`, `propose`)를 차례로 새로 만들고, 노드마다 시작과 image pull을 기다립니다.
  - 두 claim은 zone 2c에 있으므로 `propose` 노드도 2c에 생깁니다. `ci-release`는 Spot을 먼저 쓰고, Spot이 없으면 on-demand를 씁니다.
  - NodePool `limits.cpu: 16`은 8 CPU 노드 2개입니다. `update` 노드가 지워지는 동안 릴리즈 `build`가 다른 노드를 쓰고 있으면, `propose`는 `update` 노드가 지워질 때까지 `Pending`으로 기다립니다.
  - Spot 회수는 `propose`를 다시 실행하게 합니다. 아래 실패 처리를 봅니다.
- 실패 처리: `propose`는 init container이므로, 실행 중인 Pod와 Argo node는 `Pending`입니다. `ci-status`의 `post`도 같습니다.
  - `propose`가 0이 아닌 값으로 끝나면 step은 `Failed`이고, message는 로그의 마지막 줄입니다.
  - Spot 회수나 eviction으로 Pod가 지워지면 Argo 4.1.6은 `Pending` node의 Pod를 같은 이름으로 다시 만듭니다(`operator.go`의 Pod 누락 처리).
    run label도 같으므로 Karpenter가 새 노드를 만들고, `propose`는 처음부터 다시 실행합니다. 같은 시도의 같은 입력이므로 같은 run label을 다시 써도 됩니다.
    `propose`는 다시 실행해도 결과가 같습니다. push는 `--force-with-lease`로 보호되고, branch가 이미 같은 pin을 가지면 push하지 않습니다.
  - `activeDeadlineSeconds`를 넘기면 kubelet이 Pod를 멈추고 Pod 객체는 남습니다. step은 Pod의 message("Pod was active on the node longer than the specified deadline")로 `Failed`가 됩니다.
    SIGTERM(143)으로 끝난 init container 자체는 Argo가 실패 이유로 쓰지 않습니다. Pod message가 없으면 step은 `Error`("Pod failed before main container starts")입니다.
  - 지워지거나 멈추는 container는 SIGTERM을 받고, `github_app.py`는 `finally`에서 token을 폐기합니다. `argo stop`도 `Pending` Pod를 지웁니다.

**남은 단계:** `publish`(prod ECR), `deploy`(argocd-env-apps), `verify-prod`, GitHub Release는 다음 변경에서 추가합니다.
`release.mode: publish`는 그 변경과 dry 실행 한 번이 더 성공한 뒤 켭니다.

## 결과 확인

저장소 쪽 안내(merge 기준, Workflow 찾기, 로그 위치)는 각 저장소 README의 Validation 절에 있습니다(예: agent-plugins
[Validation](https://github.com/opspresso/agent-plugins#validation)). 이 절과 내용을 맞춥니다.

verify Workflow는 성공하면 7일, 실패하면 14일 남습니다. 릴리즈 Workflow `agent-forge-release`는 태그의 기록이므로 결과와 관계없이 30일 남습니다. 로그는 Loki에서도 볼 수 있습니다. `agent-forge-verify`는 끝난 Pod를 바로 지우므로
그 출력은 Loki에서만 읽을 수 있습니다. merge 전에 PR head commit의 Workflow가 `Succeeded`인지 확인합니다.
Workflow의 namespace는 이 문서 처음의 표에 있습니다.

```bash
kubectl -n agent-ci get workflows \
  -l ci.opspresso.com/repo=agent-plugins,ci.opspresso.com/pipeline=verify,ci.opspresso.com/sha=<head sha>
kubectl -n agent-ci-docker get workflows \
  -l ci.opspresso.com/repo=agent-forge,ci.opspresso.com/pipeline=verify,ci.opspresso.com/sha=<head sha>
```

`ci.opspresso.com/sha` label은 controller가 template의 `labelsFrom`으로 붙이고, Workflow `metadata`에 같은 label이 있어도 덮어씁니다.
다만 `templateReferencing: Strict`도 Workflow의 `spec.workflowMetadata`는 바꿀 수 있게 하므로, 이 label을 믿을 수 있는 근거는 권한입니다.
`agent-ci`와 `agent-ci-docker`에서 Workflow를 만드는 ServiceAccount는 `ci-sensor`뿐이고, Sensor는 `workflowTemplateRef`와 `arguments`만 넣습니다.

### commit status `argo/verify`

GitHub App의 ID 두 개(`githubApp.id`, `githubApp.installationId`)가 있으면 verify 결과를 PR의 commit status `argo/verify`로 보고합니다.
릴리즈가 렌더링될 때만 동작합니다. App 개인 키가 `agent-release`에만 있기 때문입니다.
App 개인 키는 SecretStore `agent-release-github-app`이 역할 `githubApp.secretsRoleArn`(`agent-release-github-app`, terraform-env-opsp)으로 읽습니다.
그 역할과 Secrets Manager `/agent-release/github-app-key`가 있어야 합니다. 키는 `scripts/agent-release-app-key.sh <PEM 파일>`로 넣습니다.

| 단계 | 위치 | 하는 일 | 권한 |
| --- | --- | --- | --- |
| EventSource `ci-workflows` | `agent-ci` | `agent-ci`·`agent-ci-docker`의 verify Workflow가 시작할 때와 끝날 때 ADD 이벤트를 하나씩 받습니다. 자기가 시작할 때는 남아 있는 완료된 verify Workflow마다 이벤트를 하나씩 다시 보냅니다. | `ci-watch`: 두 namespace의 workflows get·list·watch |
| Sensor `ci-status` | `agent-ci` | 이벤트마다 Workflow `ci-status`를 만듭니다. verify Workflow 하나에 두 개입니다. | `ci-status-sensor`: `agent-release`의 workflows create |
| Workflow `ci-status` | `agent-release` | verify Workflow를 다시 읽고 commit status를 게시합니다. | `ci-status`: 두 namespace의 workflows get·list, App 개인 키 |

- EventSource의 두 source는 label selector로 verify Workflow만 봅니다. Argo Events 1.9는 `filter.labels`를 informer의 list·watch selector로 씁니다.
  그래서 API server는 Workflow가 selector에 처음 맞을 때 ADD를 한 번 보냅니다.
  - `<namespace>-started`: controller가 첫 reconcile에서 `ci.opspresso.com/pipeline=verify` label을 붙일 때
  - `<namespace>-completed`: controller가 끝난 Workflow에 `workflows.argoproj.io/completed=true`를 붙일 때. retry한 Workflow가 다시 끝나면 한 번 더 보냅니다.
  - UPDATE는 받지 않습니다. 그래서 verify Workflow 하나가 EventBus에 남기는 것은 이벤트 두 개(각각 그때의 Workflow 객체 하나, 2026-12 기준 최대 약 57 KB)뿐입니다.
    UPDATE를 받으면 Workflow가 바뀔 때마다(agent-forge verify에서 17번 이상) 이전 객체와 새 객체를 함께 보냅니다.
- Sensor는 이벤트의 namespace, Workflow 이름, `sha` argument만 넘깁니다. 각 값은 `{`·`}`가 들어갈 수 없는 고정 패턴의 filter를 통과해야 합니다.
  `repo` argument와 `workflowTemplateRef`는 그 namespace에 설정된 저장소(`owner/name`, `<name>-verify`) 중 하나와 정확히 같아야 합니다.
- `read` init container가 다음을 확인하고 게시할 상태를 정합니다. 하나라도 맞지 않으면 아무것도 게시하지 않고 실패합니다.
  1. Workflow의 `repo` argument가 이 chart의 저장소이고, Workflow가 그 저장소의 namespace에 있습니다.
  2. `spec.workflowTemplateRef`가 정확히 `{name: <저장소>-verify}`입니다.
  3. `sha` argument가 Sensor가 넘긴 commit과 같습니다.
  4. `ci.opspresso.com/` label이 template이 붙이는 `repo`·`pipeline: verify`·`sha` 세 개와 정확히 같습니다.
- 같은 commit의 verify Workflow를 `event`·`base` 인자별로 묶고, 묶음마다 가장 나중에 만든 Workflow만 봅니다. 이전 실행의 결과가 새 실행의 결과를 덮어쓰지 않습니다.
- 그중 가장 나쁜 결과를 게시합니다. 순서는 failure, error, 끝나지 않음(pending), success입니다. 같은 commit이라도 push와 pull request,
  또는 base가 다른 pull request는 검사 범위가 다를 수 있습니다. 그래서 느슨한 실행의 success가 엄격한 실행의 failure를 가리지 않습니다.
- `base`는 branch 이름이 아니라 event 때의 base branch tip commit입니다(Sensor가 `pull_request.base.sha`를 넘깁니다). 그래서 main이
  움직인 뒤 다시 실행된 pull request는 새 묶음이 되고, 이전 묶음의 실패가 남습니다.
- 실패한 묶음은 같은 arguments로 다시 실행해 통과해야 success가 됩니다. `argo resubmit`(또는 `argo retry`)은 arguments를 그대로 씁니다.
  `argo submit --from workflowtemplate/<repo>-verify`로 `repo`·`sha`만 넘기면 `event`·`base`가 없는 별도 묶음이 되어 실패를 지우지 못합니다.
  이전 묶음의 실패가 더는 의미 없으면(예: base tip이 바뀐 pull request) 새 commit을 push합니다.

  | phase | state | description |
  | --- | --- | --- |
  | `Succeeded` | `success` | Verify passed |
  | `Failed` | `failure` | Verify failed |
  | `Error` | `error` | Verify could not finish |
  | 그 밖(`Pending`, `Running`, 없음) | `pending` | Verify has not finished |

  description은 이 고정 문구만 씁니다. Workflow의 `status.message`처럼 step이 바꿀 수 있는 글은 GitHub에 가지 않습니다.
  `target_url`은 `githubApp.workflowsUrl`(Argo Workflows UI, SSO 필요)과 확인한 namespace·Workflow 이름으로만 만듭니다.
- Workflow `ci-status`는 commit마다 mutex `ci-status-<sha>`를 잡습니다. 같은 commit의 상태는 이벤트 순서대로 하나씩 게시합니다.
- `post` container만 App 개인 키(`release-github-app`)를 mount하고, `read` container만 Kubernetes token(`kube-api`)을 mount합니다.
  `post`는 App JWT(5분)로 그 저장소 하나에 `statuses: write`만 가진 installation token을 받고, 게시한 뒤 실패해도 token을 폐기합니다.
  key와 token은 명령줄 인자와 로그에 나오지 않습니다.
- `read`와 `post`는 init container입니다. main container는 `true`만 실행하고 volume을 mount하지 않습니다.
  Argo 4.1.6은 main container의 volume mount를 Argo `wait` container에 복사하지만(`addOutputArtifactsVolumes`), init container의 mount는 복사하지 않습니다.
  그래서 App 키는 `wait` container에 가지 않습니다. 로그는 init container `read`·`post`에 있습니다.
  init container가 실행 중인 Pod는 `Pending`이므로, 그 Pod가 지워지면 Argo가 같은 이름으로 다시 만듭니다([Sandbox pin 갱신](#sandbox-pin-갱신)의 실패 처리).
- `post`(App 키)는 `core-2c`에서만 실행합니다. EventSource와 Sensor는 CI NodePool 밖에서 실행하고, EventSource `ci-workflows`는 `core-2c`에 자리가 있으면 거기서 실행합니다. `agent-ci`의 Role은 Argo 자원만 다루므로 `agent-ci`의 어떤 Pod도 다른 Pod의 token을 읽지 못합니다.
  admission policy `agent-release-pods`는 App 개인 키를 `ci-status`와 `ci-release-propose`(pin 갱신)에만 허용합니다.

- Workflow `ci-status`는 성공하면 10분, 실패하면 3일(EventBus stream의 `maxAge`와 같음) 뒤 지워집니다.
  하루 약 14개(verify 약 7개 × 2, 2026-12 기준)이므로 남는 수는 controller의 `retentionPolicy`(completed·failed 각 1000)보다 훨씬 적습니다.

**상태가 갱신되지 않는 경우:** 다음 경우 commit status가 마지막 값(`pending`)에 머물거나 아예 없습니다.
required check는 통과하지 않으므로 merge는 막힙니다(fail-closed).

- EventSource가 멈춰 있는 동안 만들어진 verify Workflow: 그 Workflow의 `pending`은 게시되지 않습니다(시작 이벤트는 `afterStart: true`).
  결과는 게시됩니다. 완료 이벤트는 `afterStart: false`라서, EventSource가 시작할 때 남아 있는 완료된 verify Workflow마다
  이벤트를 하나씩 다시 보냅니다. 끝난 지 6시간이 넘은 verify Workflow이면 Workflow `ci-status`는 그 commit에 최종 `argo/verify`
  상태(success·failure·error)가 없을 때만, 즉 상태가 없거나 `pending`일 때만 게시합니다. verify Workflow는 성공하면 7일, 실패하면
  14일 남으므로, 오래된 commit은 남은 Workflow가 마지막 게시 때와 다를 수 있습니다. 그래서 최종 상태는 바꾸지 않습니다.
  재시작마다 남아 있는 verify Workflow 수만큼(수십 개) Workflow `ci-status`가 생기고, 오래된 것은 상태만 확인하고 끝납니다.
  재시작을 줄이려고 EventSource는 `core-2c`(on-demand, consolidation 없음)를 우선 사용합니다.
- EventBus가 이벤트를 받지 못한 경우: EventSource는 게시를 다섯 번(1초 간격) 시도한 뒤 이벤트를 버립니다. JetStream은 replica 셋 중
  둘이 있어야 동작하므로, replica는 노드마다 하나씩만 둡니다(required anti-affinity). 노드 하나를 잃어도 동작합니다.
- Workflow `ci-status`가 실패한 경우: GitHub API 오류가 재시도 3번 뒤에도 계속되면 실패합니다. 실패한 Workflow는 3일 남습니다.
  `kubectl -n agent-release get workflows -l ci.opspresso.com/pipeline=status`로 확인합니다.
- retry한 verify Workflow: 다시 끝날 때 결과를 게시하지만, retry가 시작할 때 `pending`으로 바꾸지는 않습니다.

복구: verify Workflow를 같은 arguments로 다시 실행하거나, 다음 명령으로 상태를 다시 게시합니다. Workflow `ci-status`는 그 commit의
verify Workflow를 다시 읽고, `event`·`base` 묶음마다 최신 Workflow 중 가장 나쁜 결과를 게시합니다.
지정한 verify Workflow가 끝난 지 6시간이 넘었으면, 상태가 없거나 `pending`일 때만 게시합니다. 이미 success·failure·error이면 바꾸지 않고
`post` 로그에 `argo/verify stays <상태>`를 남깁니다. 오래된 commit의 최종 상태를 바꾸려면 verify Workflow를 `argo resubmit`으로 다시 실행합니다.

```bash
# verify Workflow 찾기
kubectl -n <agent-ci 또는 agent-ci-docker> get workflows -l ci.opspresso.com/sha=<commit>
# 상태 다시 게시
argo submit -n agent-release --from workflowtemplate/ci-status \
  -p namespace=<verify namespace> -p name=<verify Workflow> -p sha=<commit>
```

## 저장소 연결

저장소마다 다음이 필요합니다. 이 저장소의 PR은 chart만 바꿉니다. webhook과 deploy key, Secrets Manager 값은 관리자가 따로 만듭니다.

| 항목 | 값 |
| --- | --- |
| webhook Payload URL | `https://ci-hooks.<hostname.public>/github` |
| webhook Content type | `application/json` |
| webhook Secret | Secrets Manager `/k8s/common/agent-ci-github-webhook-secret`의 plaintext 값과 같은 문자열(모든 저장소 공통). [webhook secret](#webhook-secret)의 조건을 지킵니다 |
| webhook 이벤트 | `Pull requests`, `Pushes` |
| deploy key | 읽기 전용(Allow write access 끔). passphrase 없는 개인 키 파일 전체(`-----BEGIN`부터 `-----END`까지)를 Secrets Manager `/k8s/common/agent-ci-checkout/<저장소>`에 plaintext로 저장. 마지막 줄바꿈은 없어도 됩니다 |

`extraCheckouts`로 다른 저장소를 함께 가져오면 그 저장소에도 같은 조건의 deploy key가 필요합니다. agent-forge는 `opspresso/agent-models`의 key를
`/k8s/common/agent-ci-checkout/agent-models`에 둡니다.

새 저장소를 연결하려면 다음을 바꿉니다.

1. `charts/ci/values.yaml`의 `repositories`에 `owner`·`name`·`checkoutKeyKey`를 추가합니다. 필요하면 다음도 설정합니다.
   - `docker: true`: Workflow를 `docker.namespace`에서 실행합니다. `scratchRegistry`가 필요합니다.
   - `extraCheckouts`: 함께 가져올 저장소의 `name`과 `checkoutKeyKey`. Secret `ci-checkout-<name>`이 생깁니다.
   - `kubernetesCheck: true`: `kubernetesCheck.namespace`와 그 경계를 만듭니다. `scratchRegistry`가 필요합니다.
2. `charts/ci/files/<name>-verify.yaml`을 기존 verify template과 같은 계약으로 만듭니다. 파일이 없으면 chart 렌더링이 실패합니다.
   `docker: true`이면 `metadata.namespace`를 `docker.namespace`로 적습니다.
3. `./scripts/test.sh`를 실행합니다. `scripts/ci_contract.py`가 계약을 확인합니다.

Secret이 없으면 해당 Pod가 시작하지 않습니다. webhook secret이 없으면 EventSource가 뜨지 않아 어떤 요청도 받지 않고, deploy key가 없으면 그 저장소의 verify Pod가 시작하지 않습니다.

## webhook secret

webhook secret은 다음을 반드시 지킵니다.

- 32 byte 이상의 무작위 값입니다. 예: `openssl rand -hex 32`(64자).
- 비어 있으면 안 됩니다. EventSource는 secret이 비어 있으면 서명을 검사하지 않고 모든 요청을 받습니다(go-github `ValidatePayload`).
- 앞뒤 공백과 줄바꿈이 없어야 합니다. GitHub webhook의 Secret과 한 글자도 달라서는 안 됩니다.

보조 방어로 Sensor는 `X-Hub-Signature-256` header가 `sha256=<64자 hex>` 형식인 이벤트만 받습니다. GitHub는 webhook에 secret이 있을 때만
이 header를 보내므로 secret 없이 만든 webhook의 이벤트는 버려집니다. 이 filter는 서명 값을 검증하지 않습니다. 서명 검증은 EventSource만 합니다.

## 등록

argocd-env-addons가 이 chart를 배포합니다.

- ApplicationSet `agent-ci`(`addons/eks/agent-ci.yaml`): 이 chart를 namespace `agent-ci`에 동기화합니다. 클러스터 값 `hooks.host`,
  `apiServer.cidrs`, `scratchRegistry`는 argocd-env-addons `env/eks-demo.yaml`에서 `helm.valuesObject`로 받습니다.
  namespace `agent-ci`는 `CreateNamespace=true`로 만들고, label `pod-security.kubernetes.io/enforce: baseline`은 `managedNamespaceMetadata`가 붙입니다.
  릴리즈 값 `release.registry`, `release.secretsRoleArn`도 같은 방법으로 받습니다([릴리즈](#릴리즈)).
  commit status 값 `githubApp.id`, `githubApp.installationId`, `githubApp.secretsRoleArn`, `githubApp.workflowsUrl`도 같은 방법으로 받습니다([commit status](#commit-status-argoverify)).
- namespace `agent-ci-docker`, `agent-ci-forge`, `agent-release`는 이 chart가 만듭니다. annotation `Prune=false,Delete=false`가 있으므로 chart에서 빠져도
  Argo CD가 지우지 않습니다.
- AppProject `ci`(`charts/argo-cd`): cluster 범위에서는 Namespace `agent-ci`·`agent-ci-docker`·`agent-ci-forge`·`agent-release`와 ValidatingAdmissionPolicy·
  ValidatingAdmissionPolicyBinding `agent-ci-forge-sandboxes`·`agent-ci-task-results`만 허용합니다. namespace 안에서는 이 chart가 만드는 종류만 허용합니다.
  chart에 새 종류를 추가하면 AppProject `ci`에도 추가합니다. `agent-release`의 SecretStore 종류도 여기서 허용합니다.
- external-secrets: ClusterSecretStore `secrets-manager`가 `agent-ci`와 `agent-ci-docker`를 허용합니다. `agent-release`는 허용하지 않습니다.

terraform-env-opsp가 AWS 자원을 만듭니다.

- `demo/7-eks-shared`: Pod Identity `agent-ci-scratch-push`(`agent-ci-docker`의 `ci-forge-publish`, `agent-ci/*` ECR push만), NodePool `ci-sandboxes`·`ci-docker`·`ci-release`,
  SecretStore 역할 `agent-release-secrets`, 릴리즈 게시용 Pod Identity `agent-forge-release-push`(다음 변경의 `publish` step이 사용)
- terraform-env-demo `demo/4-role`: External Secrets 역할 `pod-role--external-secrets`가 `agent-release-secrets`를 assume하도록 허용
- `demo/8-agent-studio`: ECR 저장소 `agent-ci/agent-forge-sandbox`(IMMUTABLE, push 후 3일 지나면 삭제)

순서: terraform-env-opsp를 apply하고, argocd-env-addons의 AppProject·ApplicationSet·`scratch_registry`가 동기화된 뒤에 이 chart의
agent-forge 변경을 배포합니다. `scratchRegistry`가 비어 있으면 chart 렌더링이 실패하고, AppProject가 새 Namespace를 허용하지 않으면 동기화가 실패합니다.
두 경우 모두 agent-plugins CI의 변경도 함께 멈춥니다.

## 후속 작업

- SecretStore 범위 축소: 지금은 `agent-ci`와 `agent-ci-docker`가 플랫폼 ClusterSecretStore `secrets-manager`를 씁니다. 이 store는 namespace
  단위로 허용하므로 두 namespace는 `/k8s/common/*`의 어떤 값도 참조할 수 있습니다. 현재 경계는 검토한 `charts/ci`만 ExternalSecret을 만들고,
  저장소 코드를 실행하는 step에는 ExternalSecret을 만들 수 있는 token이 없다는 점입니다. namespaced SecretStore와 `/k8s/common/agent-ci*`만 읽는
  IAM role(assume)로 좁힙니다. IAM role은 Terraform 변경이 필요하므로 아직 포함하지 않았습니다.
