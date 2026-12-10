# charts/ci: agent* CI

`charts/ci`는 agent* 저장소의 검사를 GitHub Actions 대신 Argo Workflows에서 실행합니다. 지금은 `opspresso/agent-plugins`만 연결되어 있습니다.

## 흐름

1. GitHub가 저장소 webhook으로 `https://ci-hooks.<hostname.public>/github`에 이벤트를 보냅니다(`eks-demo`: `https://ci-hooks.demo.opsp.dev/github`).
2. EventSource `github`가 서명(`X-Hub-Signature-256`)을 webhook secret으로 확인하고, 맞지 않는 요청은 버립니다.
3. 저장소 이름의 Sensor가 이벤트를 고릅니다.
   - `pull_request`의 `opened`·`synchronize`·`reopened`: PR head commit을 검사합니다.
   - `refs/heads/main`으로의 `push`(브랜치 삭제 제외): main의 새 head를 검사합니다.
4. Sensor는 `<저장소>-verify` WorkflowTemplate을 참조하는 Workflow를 만듭니다. 전달하는 값은 `repo`·`sha`·`ref`·`event`·`pr`·`base`뿐입니다.
   `base`는 비교 기준 commit입니다. PR은 `pull_request.base.sha`(base 브랜치의 끝), main push는 `before`(이전 main head)입니다.
5. Workflow는 deploy key로 그 commit을 가져와 검사합니다. `agent-plugins-verify`는 저장소 `scripts/check.sh`의 다섯 단계를 세 step으로 실행합니다.
   - `python`: `python3 -m unittest discover -s scripts -p 'test_*.py'`, `python3 scripts/validate.py`
   - `node`: `node --test scripts/test_html_*.mjs`
   - `changes`: `base`와 `sha`의 merge base 이후 변경에 대한 `git diff --check`, plugin version 경고

`changes` step의 checkout은 `base`와 `sha`를 각각 64 commit 깊이로 가져오고, merge base가 없으면 448 commit을 더 가져옵니다.
그래도 없으면(각각 512 commit 안에 공통 조상이 없으면) 실패합니다. plugin version 경고는 `check.sh`처럼 출력만 하고 실패하지 않습니다.
main push의 `before`가 모두 0이면(push가 main을 만든 경우) 비교할 commit이 없으므로 이 두 검사를 건너뛰었다고 출력합니다.
`changes` step의 script는 agent-plugins `scripts/check.sh` 4·5단계를 따릅니다. `check.sh`의 이 단계가 바뀌면 template도 함께 바꿉니다.

webhook payload는 참고 값입니다. checkout은 template에 고정한 저장소만 가져오고, `sha`나 `base`가 40자리 commit SHA가 아니면 실패합니다.
Sensor도 두 값이 40자리 hex인 이벤트만 받습니다.
검사 단계는 저장소 코드를 실행하므로 AWS 권한, Kubernetes token, credential을 받지 않습니다. deploy key는 `checkout` init container만 mount합니다.
검사 Pod는 DNS, Kubernetes API server(Argo executor의 결과 보고), 공인 주소의 SSH(22)에만 나갈 수 있습니다.

## 결과 확인

저장소 쪽 안내(merge 기준, Workflow 찾기, 로그 위치)는 agent-plugins README의 [Validation](https://github.com/opspresso/agent-plugins#validation)에 있습니다. 이 절과 내용을 맞춥니다.

Workflow는 성공하면 7일, 실패하면 14일 남습니다. 로그는 Loki에서도 볼 수 있습니다. merge 전에 PR head commit의 Workflow가 `Succeeded`인지 확인합니다.

```bash
kubectl -n agent-ci get workflows \
  -l ci.opspresso.com/repo=agent-plugins,ci.opspresso.com/pipeline=verify,ci.opspresso.com/sha=<head sha>
```

`ci.opspresso.com/sha` label은 controller가 template의 `labelsFrom`으로 붙이고, Workflow `metadata`에 같은 label이 있어도 덮어씁니다.
다만 `templateReferencing: Strict`도 Workflow의 `spec.workflowMetadata`는 바꿀 수 있게 하므로, 이 label을 믿을 수 있는 근거는 권한입니다.
`agent-ci`에서 Workflow를 만드는 ServiceAccount는 `ci-sensor`뿐이고, Sensor는 `workflowTemplateRef`와 `arguments`만 넣습니다.

## 저장소 연결

저장소마다 다음이 필요합니다. 이 저장소의 PR은 chart만 바꿉니다. webhook과 deploy key, Secrets Manager 값은 관리자가 따로 만듭니다.

| 항목 | 값 |
| --- | --- |
| webhook Payload URL | `https://ci-hooks.<hostname.public>/github` |
| webhook Content type | `application/json` |
| webhook Secret | Secrets Manager `/k8s/common/agent-ci-github-webhook-secret`의 plaintext 값과 같은 문자열(모든 저장소 공통). [webhook secret](#webhook-secret)의 조건을 지킵니다 |
| webhook 이벤트 | `Pull requests`, `Pushes` |
| deploy key | 읽기 전용(Allow write access 끔). passphrase 없는 개인 키 파일 전체(`-----BEGIN`부터 `-----END`까지)를 Secrets Manager `/k8s/common/agent-ci-checkout/<저장소>`에 plaintext로 저장. 마지막 줄바꿈은 없어도 됩니다 |

새 저장소를 연결하려면 다음을 바꿉니다.

1. `charts/ci/values.yaml`의 `repositories`에 `owner`·`name`·`checkoutKeyKey`를 추가합니다.
2. `charts/ci/files/<name>-verify.yaml`을 `agent-plugins-verify.yaml`과 같은 계약으로 만듭니다. 파일이 없으면 chart 렌더링이 실패합니다.
3. `./scripts/test.sh`를 실행합니다.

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

- ApplicationSet `agent-ci`(`addons/eks/agent-ci.yaml`): 이 chart를 namespace `agent-ci`에 동기화합니다. 클러스터 값 `hooks.host`와
  `apiServer.cidrs`는 argocd-env-addons `env/eks-demo.yaml`에서 `helm.valuesObject`로 받습니다.
  namespace는 `CreateNamespace=true`로 만들고, label `pod-security.kubernetes.io/enforce: baseline`은 `managedNamespaceMetadata`가 붙입니다.
- AppProject `ci`(`charts/argo-cd`): cluster 범위에서는 Namespace `agent-ci` 하나만 허용합니다. namespace 안에서는 이 chart가 만드는 종류만
  허용합니다. chart에 새 종류를 추가하면 AppProject `ci`에도 추가합니다.

## 후속 작업

- SecretStore 범위 축소: 지금은 `agent-ci`가 플랫폼 ClusterSecretStore `secrets-manager`를 씁니다. 이 store는 namespace 단위로 허용하므로
  `agent-ci`는 `/k8s/common/*`의 어떤 값도 참조할 수 있습니다. 현재 경계는 검토한 `charts/ci`만 ExternalSecret을 만들고 verify Pod에는
  Kubernetes token이 없다는 점입니다. `agent-ci`의 namespaced SecretStore와 `/k8s/common/agent-ci*`만 읽는 IAM role(assume)로 좁힙니다.
  IAM role은 Terraform 변경이 필요하므로 phase 1에 포함하지 않았습니다.
