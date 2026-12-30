## k8s infra init

### Cilium (For CNI part of load balance and network policies)
Argo CD가 배포한다(직접 설치하지 않는다). 설치 대상: `02-installs/cilium/<name>-values.yaml`, 릴리스: `02-installs/cilium/templates/`, chart 버전: `02-installs/cilium/values.yaml`의 `versions`, values: `03-components/cilium/<release>/`. 구조는 아래 "Argo CD 구조" 참고.

- `cilium` 릴리스는 `cilium/<cluster>-values.yaml`이 필수다(`k8sServiceHost`, `k8sServicePort`, `cluster.name`, `cluster.id`).
- `cilium-ca`와 hubble 인증서는 chart가 렌더하지 않고 certgen Job/CronJob(`hubble.tls.auto.method: cronJob`)이 만든다. Hubble 인증서(1년)는 4개월마다 갱신된다. `cilium-ca`는 있으면 재사용하며 자동 갱신되지 않는다. CA 남은 기간이 1년보다 짧아지면 certgen이 실패하므로 그 전에 CA를 교체한다. `cilium-ca`는 git에 없지만 사용 중이므로 지우지 않는다. Argo CD annotation이 없는, Argo CD가 관리하지 않는 Secret이다.
- `helm` 방식으로 되돌릴 때 주의:
  - Argo CD는 렌더할 때마다 CA와 인증서를 새로 만든다. sync하면 기존 `cilium-ca`와 Hubble 인증서가 덮어써지고 Application은 계속 OutOfSync가 된다.
  - certgen CronJob은 prune 없는 sync에서 남아 인증서를 계속 덮어쓰므로 직접 지운다.
  - 다시 `cronJob`으로 바꿀 계획이면 `nonIdempotentAnnotations`에 `argocd.argoproj.io/compare-options: IgnoreExtraneous`, `argocd.argoproj.io/sync-options: Prune=false`를 넣고, `helm` 방식 sync로 라이브 Secret에 붙은 것을 확인한 뒤 전환한다.

### OLM (operator lifecycle manager)

```bash
# Install operator sdk in local mac
brew install operator-sdk

# Install OLM in cluster
operator-sdk olm install
```

### Operators (operators install using olm)

```bash
# Install operators
helm upgrade --install operators ./operators -n operators
```

### karpenter (For node auto scaling)

```bash
# edit configmap
kubectl edit configmap aws-auth -n kube-system
```

```yaml
# Add section in aws-auth configmap
- groups:
  - system:bootstrappers
  - system:nodes
  rolearn: arn:${AWS_PARTITION}:iam::${AWS_ACCOUNT_ID}:role/KarpenterNodeRole-${CLUSTER_NAME}
  username: system:node:{{EC2PrivateDNSName}}
```

Argo CD가 배포한다(직접 설치하지 않는다). 설치 대상: `02-installs/karpenter/<name>-values.yaml`, ApplicationSet: `01-application-sets/karpenter.yaml`, chart와 values: `03-components/karpenter/karpenter/`. 아래 "Argo CD 구조" 참고.

- sync는 **수동**이다(NodePool, EC2NodeClass 변경은 노드 교체를 일으키므로 시점을 정해 반영한다). diff를 확인하고 sync한다. `--prune`은 NodePool, EC2NodeClass를 지울 수 있으므로 대상을 확인하기 전에는 쓰지 않는다.

```bash
argocd app diff karpenter-lomeone
argocd app sync karpenter-lomeone
```

- Application을 지울 때는 `--cascade=false`(UI는 Non-cascading)를 쓴다.
- 루트의 `karpenter/`는 이전 경로의 사본이다. 옛 Application `karpenter`를 지운 뒤 별도 PR에서 삭제한다.

### aws-load-balancer-controller

`03-components/aws-load-balancer-controller/aws-load-balancer-controller` chart 하나이다. release 이름과 namespace(`kube-system`)는 바꾸지 않는다(리소스 이름과 selector).

- upstream chart `aws-load-balancer-controller`를 dependency에 둔다(CRD 포함). values는 `aws-load-balancer-controller` 아래에 쓴다. 클러스터별 값(cluster 이름, region, VPC ID, IAM role, 이미지 경로)은 `lomeone-values.yaml`에 있다.
- IAM role과 policy는 `lomeone/IaC`의 `aws/accounts/prod/global/iam-service_accounts.tf`가 관리한다. 버전을 올릴 때 새 권한이 필요하면 `global` workspace에 먼저 apply한다.
- 설치 대상: `02-installs/aws-load-balancer-controller/<name>-values.yaml`, ApplicationSet: `01-application-sets/aws-load-balancer-controller.yaml`. Application 이름은 `aws-load-balancer-controller-<cluster>`이다.
- sync는 **수동**이고 `--prune`을 쓰지 않는다. CRD를 지우면 `TargetGroupBinding`이 지워져 load balancer target 등록이 풀린다. Application을 지울 때는 `--cascade=false`(UI는 Non-cascading)를 쓴다.
- webhook 인증서는 렌더할 때마다 새로 만들어진다. `ignoreDifferences`와 `RespectIgnoreDifferences=true`로 live의 Secret `aws-load-balancer-tls`와 `caBundle`을 유지한다. **Secret만 지우거나 webhook 설정만 지우지 않는다.** 다시 sync하면 새 인증서와 옛 `caBundle`이 어긋나, 아래 Job이 맞추고 controller가 새 인증서를 읽기 전까지 Service 생성이 실패한다.
- chart 업그레이드로 webhook이 새로 생기면 그 항목의 `caBundle`은 비게 된다(3.8.0의 `quiccidmount`). PostSync Job `aws-load-balancer-cabundle-sync`(`templates/cabundle-sync.yaml`)가 `caBundle`을 Secret의 `ca.crt`에 맞춘다. 일부 리소스만 고르는 sync(`--resource`)에서는 hook이 실행되지 않으므로 아래 명령으로 확인한다.
- **auto-sync를 켤 때 `selfHeal`은 켜지 않는다.** selfHeal sync는 Synced가 아닌 리소스만 지정하는 sync라 PostSync hook을 건너뛴다. 지워진 webhook 설정이나 Secret이 selfHeal로 되살아나면 `caBundle`이 Secret의 `ca.crt`와 어긋난 채 남고(`ignoreDifferences`라 Synced로 보인다), Service 생성 등이 실패할 수 있다. 복구는 리소스를 지정하지 않는 전체 sync(`argocd app sync aws-load-balancer-controller-<cluster>`)다.
- CRD는 chart의 `crds/`에 있고 Argo CD sync가 갱신한다. chart 3.5.0부터 `gateway.k8s.aws`의 CRD 3개는 저장 버전이 `v1`이라, 한 번 올린 뒤에는 `v1`이 없는 3.4 이하의 CRD로 되돌릴 수 없다.

```bash
argocd app diff aws-load-balancer-controller-lomeone
argocd app sync aws-load-balancer-controller-lomeone
# sync 뒤: Secret의 ca.crt와 모든 caBundle이 같아야 한다(불일치 수가 0)
ca=$(kubectl get secret -n kube-system aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}')
kubectl get mutatingwebhookconfiguration/aws-load-balancer-webhook validatingwebhookconfiguration/aws-load-balancer-webhook \
  -o jsonpath='{range .items[*].webhooks[*]}{.clientConfig.caBundle}{"\n"}{end}' | grep -cvxF "$ca"
```

### istio (For service mesh)

Gateway API CRD를 포함해 Argo CD가 배포한다(직접 설치하지 않는다). 설치 대상: `02-installs/istio/<name>-values.yaml`, 릴리스: `02-installs/istio/templates/`, chart/CRD 버전: `02-installs/istio/values.yaml`의 `versions`, values: `03-components/istio/<release>/`(`istio-gateway/<cluster>-values.yaml`은 필수). namespace의 ambient 등록은 `namespaces` 컴포넌트의 `mesh: ambient`로 한다(아래 "Namespace 관리" 참고).

### external-secrets

`03-components/external-secrets/external-secrets` chart 하나이다. release 이름과 namespace(`security-system`)는 바꾸지 않는다.

- upstream chart `external-secrets`를 dependency에 둔다(CRD 포함, `ServerSideApply` 필요). values는 `external-secrets` 아래에 쓴다.
- `ClusterSecretStore`는 `templates/`에 있다(`-addons` 릴리스를 따로 두지 않는다). sync-wave `1`이라 CRD와 webhook 다음에 적용된다.
- IRSA role `ExternalSecretsServiceAccount`는 `IaC`가 관리한다.
- 설치 대상: `02-installs/external-secrets/<name>-values.yaml`, ApplicationSet: `01-application-sets/external-secrets.yaml`. Application 이름은 `external-secrets-<cluster>`이다. 아래 "Argo CD 구조" 참고.
- sync는 **자동**(selfHeal, prune 없음)이다. `main`에 머지하면 CRD를 포함해 바로 반영되므로 chart 버전을 올리는 PR은 머지 전에 렌더링 diff(특히 CRD의 served version 제거)를 확인한다. git에서 지운 리소스는 OutOfSync로 남는다. `--prune`은 `ClusterSecretStore` 등을 지울 수 있으므로 대상을 확인하기 전에는 쓰지 않는다. 되돌릴 때는 revert PR을 머지한다(live를 직접 고치거나 Application의 sync 설정을 꺼도 다시 덮어쓴다).
- Application을 지울 때는 `--cascade=false`(UI는 Non-cascading)를 쓴다. cascade로 지우면 CRD(Argo CD가 tracking하지 않는다)와 `ExternalSecret`은 남지만 controller, webhook, RBAC, `ClusterSecretStore`가 지워져 Secret이 더 이상 갱신되지 않는다.

```bash
argocd app diff external-secrets-lomeone
argocd app sync external-secrets-lomeone   # 자동 sync가 실패해 재시도가 끝난 경우
```

```bash
helm dependency build 03-components/external-secrets/external-secrets
helm template external-secrets 03-components/external-secrets/external-secrets -n security-system --include-crds \
  -f 03-components/external-secrets/external-secrets/values.yaml -f 03-components/external-secrets/external-secrets/lomeone-values.yaml
```

### prometheus-stack

`03-components/prometheus-stack/prometheus-stack` chart 하나이다. release 이름(`prometheus-stack`)과 namespace(`observability`)는 바꾸지 않는다.

- upstream chart `kube-prometheus-stack`을 dependency에 둔다(CRD 포함, `ServerSideApply` 필요). values는 `kube-prometheus-stack` 아래에 쓴다.
- ECR 이미지 경로는 `lomeone-values.yaml`에 있다. 빼고 렌더링하면 public registry 이미지가 된다.
- Prometheus는 label 제한 없이 모든 namespace의 `ServiceMonitor`, `PodMonitor`, `PrometheusRule`을 읽는다. monitor/rule은 해당 컴포넌트가 관리한다(istio는 `istio-addons`).
- EKS control plane: controller-manager와 scheduler는 Pod가 보이지 않으므로 `metrics.eks.amazonaws.com` API를 `ScrapeConfig`(chart의 `templates/`)로 수집한다. etcd는 수집하지 않는다.
- 설치 대상: `02-installs/prometheus-stack/<name>-values.yaml`, ApplicationSet: `01-application-sets/prometheus-stack.yaml`. 아래 "Argo CD 구조" 참고.
- sync는 **자동**(prune, selfHeal)이다. `main`에 머지하면 바로 반영되고 git에서 지운 리소스는 클러스터에서도 지워진다. CRD는 Argo CD(v3.6.7)가 tracking을 붙이지 않아 prune 대상이 아니다(repo-server 코드에서 확인. Argo CD를 올릴 때 다시 확인한다). 머지 전에 렌더링 diff로 삭제되는 리소스와 pod template 변경을 확인한다.
- Prometheus에 PVC가 없으므로 Pod가 다시 만들어지는 변경(버전, 이미지, resources 등)은 머지 시점에 수집 데이터를 잃는다. 반영 시점은 머지 시점으로 정한다. revert해도 데이터는 복구되지 않는다.
- 자동 sync가 재시도까지 실패하면 원인을 고치는 커밋을 머지하거나 `argocd app sync prometheus-stack-lomeone`을 실행한다. live를 직접 고치거나 Application의 sync 설정을 꺼도 다시 덮어쓰므로 중지와 롤백도 git 변경으로 한다.
- Application을 지울 때는 `--cascade=false`(UI는 Non-cascading)를 쓴다.

```bash
helm dependency build 03-components/prometheus-stack/prometheus-stack
helm template prometheus-stack 03-components/prometheus-stack/prometheus-stack -n observability --include-crds \
  -f 03-components/prometheus-stack/prometheus-stack/values.yaml -f 03-components/prometheus-stack/prometheus-stack/lomeone-values.yaml
```

### apollo-router

`03-components/apollo-router/apollo-router` chart 하나이다. release 이름(`router`)과 namespace(`apollo`)는 바꾸지 않는다(리소스 이름과 selector).

- upstream chart `router`를 dependency에 둔다. values는 `router` 아래에 쓰고, router 설정 파일은 `router.router.configuration`이다.
- 클러스터별로 바꾸는 값은 `lomeone-values.yaml`에 있다: GraphOS `graphRef`, subgraph 주소 override, API key의 Secrets Manager 이름, `httpRoute`. supergraph schema는 git이 아니라 Apollo GraphOS에서 받는다.
- 설치 대상: `02-installs/apollo-router/<name>-values.yaml`, ApplicationSet: `01-application-sets/apollo-router.yaml`. Application 이름은 `apollo-router-<cluster>`이다.
- sync는 **자동**(prune, selfHeal)이다. `main`에 머지하면 바로 반영되고 git에서 지운 리소스는 클러스터에서도 지워진다. 머지 전에 렌더링 diff로 삭제되는 리소스를 확인한다.
- `ExternalSecret`이 지워지거나 이름이 바뀌면 그것이 소유한 Secret `apollo-studio-api-key`도 지워지고, 그 뒤에 뜨는 router Pod는 API key 없이 시작한다.
- live를 직접 고쳐도 다시 덮어쓰므로 중지와 롤백은 git 변경으로 한다. 자동 sync가 재시도까지 실패하면 원인을 고치는 커밋을 머지하거나 `argocd app sync apollo-router-lomeone`을 실행한다.
- Application을 지울 때는 `--cascade=false`(UI는 Non-cascading)를 쓴다.

```bash
helm dependency build 03-components/apollo-router/apollo-router
helm template router 03-components/apollo-router/apollo-router -n apollo \
  -f 03-components/apollo-router/apollo-router/values.yaml -f 03-components/apollo-router/apollo-router/lomeone-values.yaml
```

### external-dns

```bash
helm upgrade --install external-dns ./external-dns -f ./external-dns/overwrite-values.yaml -n external-dns --create-namespace
```

### argo cd

Argo CD는 `03-components/argo/argo-cd` chart(argo-cd chart를 dependency로 쓰는 chart)이고, 설치된 뒤에는 `root-infra` 아래의 ApplicationSet `argo`(`01-application-sets/argo.yaml`)가 만드는 Application `argocd`가 관리한다.

- sync는 **수동**이다(자기 자신을 관리하므로 잘못된 변경이 자동 반영되면 Argo CD로 되돌릴 수 없을 수 있다). `03-components/argo/argo-cd`를 바꾼 PR을 머지한 뒤 diff를 확인하고 sync한다.

```bash
argocd app diff argocd
argocd app sync argocd
```

- **빈 클러스터에 처음 설치하는 절차는 검증된 것이 없다.** Argo CD가 없으면 위 Application도 없으므로 chart를 한 번은 직접 설치해야 한다(release 이름 `argocd`, namespace `argo`). 다만 이 chart에는 다른 컴포넌트의 CRD가 필요한 리소스(`ExternalSecret`, `ECRAuthorizationToken`, `HTTPRoute`, `ServiceMonitor`)가 있고 이미지를 private ECR에서 받으므로, 그대로 설치하면 실패할 수 있다. 처음 설치할 때 확인해 이 절을 갱신한다.
- 설치 후 `kubectl apply -f ./00-root-app/`를 실행한다(아래 "Argo CD 구조").
- Keycloak 인증의 client secret은 git에 없으므로 직접 넣는다.

```bash
kubectl -n argo patch secret argocd-secret --patch='{"stringData": { "oidc.keycloak.clientSecret": "<REPLACE_WITH_CLIENT_SECRET>" }}'
```

### argo 설치 항목 (argo rollouts 등)

ApplicationSet `argo`가 `02-installs/argo/<name>-values.yaml`마다 Application `argo-<cluster>-appset`을 만들고, 그것이 ApplicationSet `argo-<cluster>-appset`을 배포해 파일의 `releases`에 적힌 항목만 Application `<release>-<cluster>`로 만든다. Argo CD 자체(`argocd`)는 hub 전용이라 여기에 넣지 않는다.

- Argo Rollouts(`argo-rollouts-<cluster>`)는 원격 chart `argo-rollouts`(`https://argoproj.github.io/argo-helm`)를 직접 설치한다. values는 `03-components/argo/argo-rollouts/values.yaml`과 선택 `<cluster>-values.yaml`, chart 버전은 `02-installs/argo/values.yaml`의 `versions.argo-rollouts`(클러스터 파일의 `versions`로 덮어쓴다), namespace는 `argo`이다.
- 새 항목(예: argo-workflows, 아직 없음)은 `02-installs/argo/templates/applicationset.yaml`의 `$catalog`, `values.yaml`의 `versions`, `03-components/argo/<release>/values.yaml`을 추가한 뒤 클러스터 파일의 `releases`에 적는다. 새 chart repo나 namespace가 필요하면 AppProject `infra`의 `sourceRepos`와 `namespaces` 컴포넌트도 확인한다.
- sync는 **자동**(selfHeal, prune 없음)이다. 버전이나 values를 바꾼 PR은 머지하면 바로 반영되므로 머지 전에 렌더링 diff를 확인한다. git에서 지운 리소스는 OutOfSync로 남으며 확인 후 수동으로 prune한다. RollingSync는 없다.
- `releases`에서 항목을 빼면 Application만 지워지고 클러스터 리소스는 남는다. `releases`는 필수이며 빈 목록(`[]`)도 된다.
- Argo Rollouts의 Helm release 이름은 `argocd`로 고정한다. Deployment selector에 들어가 있어 바꿀 수 없다.
- CRD는 `helm.sh/resource-policy: keep`이고 Argo CD가 tracking하지 않는다. 버전을 올리면 sync 때 함께 갱신된다.

## Argo CD 구조 (app of apps / ApplicationSet)

```
00-root-app/          # 최초 1회 수동 적용: kubectl apply -f ./00-root-app/ (bootstrap-project.yaml, root-infra.yaml)
01-application-sets/  # 컴포넌트별 ApplicationSet. 릴리스 목록, 배포 순서(wave), 기본 chart 버전, source 종류(helm|local|git)를 정의
02-installs/          # 설치 대상 클러스터 목록(apollo-router, argo, aws-load-balancer-controller, cilium, external-secrets, istio, karpenter, olm, prometheus-stack)과 클러스터별 ApplicationSet chart(apollo-router, aws-load-balancer-controller, external-secrets, karpenter, prometheus-stack 제외)
03-components/        # 컴포넌트별 릴리스 디렉터리 (values / 로컬 chart)
```

### 02-installs / 03-components 디렉터리 규칙

컴포넌트에 `02-installs/<component>/`가 있는지에 따라 values 규칙이 다르다.

**`02-installs/`에 chart(`Chart.yaml`)가 있는 컴포넌트** (클러스터마다 ApplicationSet이 따로다)

```
ApplicationSet <component> (01-application-sets/<component>.yaml)   02-installs/<component>/*-values.yaml 마다
 └─ Application <component>-<cluster>-appset (project bootstrap)
     └─ ApplicationSet <component>-<cluster>-appset (02-installs/<component>, RollingSync)
         └─ Application <release>-<cluster>

02-installs/<component>/
  Chart.yaml, templates/              # 릴리스 목록과 배포 순서(wave)
  values.yaml                         # 기본 chart 버전(versions.<release>). 클러스터 목록이 아니다
  <name>-values.yaml                  # 설치 대상의 유일한 기준. global.cluster 필수, versions.<release> override 선택
03-components/<component>/
  <release>/values.yaml               # 공통 values (로컬 chart면 Chart.yaml, templates/도 같은 디렉터리)
  <release>/<cluster>-values.yaml     # 선택. 없으면 공통 values로 설치한다
```

- 클러스터 추가(apollo-router, aws-load-balancer-controller, external-secrets, karpenter, prometheus-stack은 아래 별도 항목): `02-installs/<component>/`에 `global.cluster`를 적은 `*-values.yaml`을 만든다. 파일 이름은 `-values.yaml`로 끝나면 자유다. 컴포넌트의 모든 릴리스가 배포된다. 예외로 `argo`는 파일의 `releases`에 적은 항목만 배포하고, RollingSync를 쓰지 않는다.
- `<release>/` 아래 파일 이름은 반드시 `<cluster>-values.yaml`(클러스터 이름과 동일)이다. 다르면 읽히지 않는다. `global.cluster`는 쓰지 않는다.
- 클러스터 파일이 없으면 안 되는 릴리스는 `02-installs/<component>/values.yaml`의 `requiredClusterValues`에 적는다. 파일이 없으면 Argo CD가 렌더링 에러를 내고 sync하지 않는다.
- 클러스터 제거: `02-installs/<component>/`의 클러스터 파일을 지우면 Application `<component>-<cluster>-appset`만 없어진다. **ApplicationSet `<component>-<cluster>-appset`과 컴포넌트 Application은 남아 `main`의 변경을 계속 배포한다.** 멈추려면 `kubectl delete applicationset -n argo <component>-<cluster>-appset`을 실행한다(클러스터 리소스는 남는다).
- `global.cluster` 실수: 값이 없거나 두 파일에서 같으면 ApplicationSet `<component>`가 에러가 되어 그 컴포넌트의 클러스터 추가/제거가 멈춘다. 오타면 기존 클러스터는 위의 "제거" 상태가 되고 오타 이름의 것이 새로 생긴다(`<release>/` 파일이 있으면 PR 검사가 실패한다).
- PR 검사 `validate-appset-values`: 클러스터 값 누락/형식/중복, 알 수 없는 키와 `versions` 오타, `<release>/`의 파일 이름 오타와 `global.cluster`, 필수 클러스터 파일 누락, `releases` 누락/알 수 없는 항목/중복과 hub 전용 릴리스의 클러스터 파일(argo), appset chart 렌더링 실패. 로컬 실행: `ruby scripts/validate-appset-values.rb`
- **RollingSync는 wave 순서를 보장하지 않는다.** Application마다 따로 감지한 revision으로 판단하므로, 뒤 wave가 새 커밋을 먼저 감지하면 앞 wave를 기다리지 않는다. 순서가 필요한 변경(CRD -> 본체 등)은 PR을 나눠 앞 릴리스가 Synced/Healthy가 된 것을 확인하고 다음을 머지한다.
- **Application 정의만 바꾸는 변경**(버전, `02-installs/<component>/templates`): RollingSync가 새 정의로 비교하기 전에 완료로 처리해 sync 없이 OutOfSync로 남을 수 있다. 머지 후 OutOfSync가 남으면 wave 순서대로 수동 sync한다.

**`02-installs/`에 클러스터 목록만 있는 컴포넌트** (apollo-router, aws-load-balancer-controller, external-secrets, karpenter, prometheus-stack. 릴리스가 하나라 ApplicationSet 하나가 Application을 직접 만든다)

```
ApplicationSet <component> (01-application-sets/<component>.yaml)   02-installs/<component>/*-values.yaml 마다
 └─ Application <component>-<cluster> (project infra)

02-installs/<component>/<name>-values.yaml                # global.cluster만 쓴다. Chart.yaml, values.yaml, templates/는 두지 않는다
03-components/<component>/<release>/values.yaml           # 공통 values
03-components/<component>/<release>/<cluster>-values.yaml # 필수
```

- 클러스터 추가: `global.cluster`를 적은 `*-values.yaml`을 만든다. `<release>/<cluster>-values.yaml`도 함께 만든다(karpenter: IAM role, cluster 이름, SQS queue. prometheus-stack: ECR 이미지 경로. external-secrets: IAM role, 이미지 경로, store 허용 namespace. aws-load-balancer-controller: cluster 이름, VPC ID, IAM role, 이미지 경로. apollo-router: graphRef, API key의 Secrets Manager 이름). 없으면 PR 검사가 실패하고 Argo CD가 렌더링하지 못한다.
- 클러스터 파일을 지우면 Application `<component>-<cluster>`가 지워진다. 클러스터 리소스는 남는다.
- chart 버전은 로컬 chart의 `Chart.yaml` dependency다. `versions` override는 없다.

**`02-installs/`에 없는 컴포넌트** (ApplicationSet 하나가 모든 클러스터를 만든다)

```
03-components/<component>/<release>/
  values.yaml              # 공통 values
  <cluster>-values.yaml    # 이 파일이 있으면 해당 클러스터에 배포. 반드시 global.cluster: <클러스터명> 포함
```

- 예약 파라미터는 `release`(ApplicationSet의 릴리스 항목)와 `global`(values 파일의 `global` 키)뿐이다. `global.cluster`는 필수, `global.version`은 클러스터별 chart 버전 override(선택)이다.
- `appprojects`는 hub 클러스터 전용이라 `<cluster>-values.yaml` 규칙의 예외이다.
- `argo/argo-cd`는 hub 전용이다. ApplicationSet `argo`의 list generator가 Application `argocd`를 만들며 `values.yaml`만 읽는다(`<cluster>-values.yaml`은 PR 검사가 실패한다). `argo`의 나머지 릴리스는 `02-installs/argo`를 따른다.

### `-addons` 릴리스

`<컴포넌트>-addons`는 본체 컴포넌트(릴리스)가 설치한 CRD에 의존하는 추가 리소스를 담은 이 repo의 로컬 chart다. 본체 릴리스가 Healthy가 된 뒤 다음 wave로 배포된다. 리소스 종류는 `templates/` 아래 하위 디렉터리로 구분한다(예: `cilium-addons/templates/clusterwide-network-policies/`). EKS add-on(AWS 관리형)이나 컴포넌트의 선택 기능과는 무관하다.

### Namespace 관리

- namespace는 이 repo의 `namespaces` 컴포넌트(`03-components/namespaces/namespaces/<cluster>-values.yaml`의 `namespaces`)에서만 만든다. 새 인프라 Application은 `CreateNamespace=true`를 쓰지 않는다. 개발자 영역(k8s-chart)에서는 만들지 않는다.
- 관리 제외(`values.yaml`의 `reservedNamespaces`; 같은 이름을 넣으면 렌더링 실패): `kube-system`, `kube-public`, `kube-node-lease`, `default`(시스템), `argo`(Argo CD 자체), `olm`, `operators`(OLM 소유), `cilium-secrets`(cilium chart가 생성).
- 추가 방법: `<cluster>-values.yaml`의 `namespaces.<name>`에 항목을 추가한다. 필드: `mesh: ambient`(라벨 `istio.io/dataplane-mode: ambient`, 다른 값은 에러), `podSecurity.{enforce,audit,warn}`(`privileged|baseline|restricted` -> `pod-security.kubernetes.io/<mode>` 라벨), `labels`, `annotations`.
- 모든 Namespace에는 `argocd.argoproj.io/sync-options: Delete=false,Prune=false`가 붙어 Application이 지워져도 namespace와 안의 리소스는 삭제되지 않는다.
- `arc-system`, `arc-runners`는 ambient를 쓰지 않는다(결정). 예전에 `github-arc/namespace.yaml`이 ambient 라벨로 선언했고 과거 Argo가 apply한 기록(last-applied)도 있으나 현재 라이브에는 라벨이 없다(누가/왜 제거했는지는 확인하지 못함, 라벨 제거는 managedFields에 흔적이 남지 않는다). 따라서 선언을 제거해도 라이브는 변하지 않는다. ambient 사용 여부는 사용자 결정(사용 안 함)이며, 원하면 별도 PR에서 `mesh: ambient`로 추가한다. namespace 선언은 이 컴포넌트 한 곳에만 둔다.
- 주의: 라벨 변경은 트래픽에 영향을 준다. ambient 라벨은 해당 namespace의 Pod가 ztunnel을 타게/벗어나게 하므로 PR 리뷰를 엄격히 한다. Argo의 apply는 이전에 적용한 필드만 지우므로 **라벨 제거는 별도 확인 후 수행**한다(필드를 지워도 live에서 라벨이 안 지워질 수 있다).
- PSA(`podSecurity`)는 `warn`/`audit`로 먼저 측정한 뒤 `enforce`를 권장한다. 현재 어떤 namespace에도 설정하지 않았다.

Application/ApplicationSet/AppProject 이름은 hub의 `argo` namespace에서 repo 간에 공유된다. 이 repo의 root는 `root-infra`(k8s-chart의 root는 `root-apps`)이며, 새 리소스 이름이 다른 repo와 겹치지 않는지 확인한다.

### olm 컴포넌트 (Operator Lifecycle Manager)

OLM 업스트림 문서(olm.operatorframework.io)는 `operator-sdk olm install`만 안내하고 Helm/kustomize/GitOps 설치 방법이 없다. 그래서 이 repo에는 매니페스트를 두지 않고, 각 `kustomization.yaml`이 **업스트림 릴리스 자산(`crds.yaml`, `olm.yaml`)을 버전 고정 URL로 직접 참조**하며(`https://github.com/operator-framework/operator-lifecycle-manager/releases/download/<version>/...`), 변경은 `patches`로만 한다(CRD/Namespace에 `Delete=false,Prune=false`, `operators` 앱이 관리하는 `global-operators` OperatorGroup 제외). 참고: 업스트림 repo의 `deploy/upstream/quickstart/*.yaml`은 릴리스 자산과 내용이 달라 쓰지 않는다. CRD(`olm-crds`)는 wave 1, 나머지(`olm`)는 wave 2이며 둘 다 `ServerSideApply=true`(CRD가 커서 client-side apply 불가)이다.

구조와 values 규칙은 위 "`02-installs/`에 있는 컴포넌트"를 따른다. 릴리스는 `olm-crds`(wave 1), `olm`(wave 2)이다. 둘 다 kustomize라 `<release>/`에 values 파일을 두지 않고 버전 override(`versions`)도 없다.

- 버전의 단일 출처는 `03-components/olm/olm-crds/kustomization.yaml`과 `03-components/olm/olm/kustomization.yaml`의 URL이며, **두 파일의 버전은 항상 같아야 한다**.
- 업그레이드: 두 파일의 URL 버전을 바꾸고, 변경 전/후 `kubectl kustomize 03-components/olm/olm-crds`, `.../olm` 렌더링을 비교(diff)해 PR에 첨부한다. 렌더링 시점에 github 접근이 필요하다.
- 롤백(버전 되돌리기) 주의: RollingSync가 실행하는 sync는 prune을 하지 않는다(생성된 Application에 `syncPolicy.automated.prune`이 없음). 새 버전에서 추가된 리소스(예: v0.46.0의 NetworkPolicy 7개)는 revert해도 남고 OutOfSync로 보이므로, 확인 후 해당 리소스만 수동으로 prune한다.
