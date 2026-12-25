## k8s infra init

### Cilium (For CNI part of load balance and network policies)
Argo CD가 배포한다(직접 설치하지 않는다). 정의: `01-application-sets/cilium.yaml`, values: `02-components/cilium/`. 구조는 아래 "Argo CD 구조" 참고.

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

```bash
helmfile apply -f ./karpenter/helmfile.yaml
```

### istio (For service mesh)

Gateway API CRD를 포함해 Argo CD가 배포한다(직접 설치하지 않는다). 정의: `01-application-sets/istio.yaml`, values: `02-components/istio/`. namespace의 ambient 등록은 `namespaces` 컴포넌트의 `mesh: ambient`로 한다(아래 "Namespace 관리" 참고).

### external-dns

```bash
helm upgrade --install external-dns ./external-dns -f ./external-dns/overwrite-values.yaml -n external-dns --create-namespace
```

### argo cd

```bash
# argo cd
helmfile apply -f ./argo/helmfile.yaml

# Add keycloak authentication
kubectl -n argo patch secret argocd-secret --patch='{"stringData": { "oidc.keycloak.clientSecret": "<REPLACE_WITH_CLIENT_SECRET>" }}'
```

## Argo CD 구조 (app of apps / ApplicationSet)

```
00-root-app/          # 최초 1회 수동 적용: kubectl apply -f ./00-root-app/ (bootstrap AppProject + root-infra Application)
01-application-sets/  # 컴포넌트별 ApplicationSet. 릴리스 목록, 배포 순서(wave), 기본 chart 버전, source 종류(helm|local|git)를 정의
02-components/        # 컴포넌트별 릴리스 디렉터리 (values / 로컬 chart)
```

### 02-components 디렉터리 규칙

```
02-components/<component>/<release>/
  values.yaml              # 공통 values (upstream chart면 values만, 로컬 chart면 Chart.yaml, templates/도 같은 디렉터리)
  <cluster>-values.yaml    # 이 파일이 있으면 해당 클러스터에 배포. 반드시 global.cluster: <클러스터명> 포함
```

- 예약 파라미터는 `release`(ApplicationSet의 릴리스 항목)와 `global`(values 파일의 `global` 키)뿐이다. `global.cluster`는 필수, `global.version`은 클러스터별 chart 버전 override(선택)이다.
- gateway-api CRD는 2단계로 올린다: 먼저 live와 같은 v1.5.1을 `gateway-api/lomeone-values.yaml`의 `global.version`으로 인수하고, 이후 별도 PR에서 override를 제거해 ApplicationSet 기본 버전(v1.7.0)으로 올린다.
- `appprojects`는 hub 클러스터 전용이라 `<cluster>-values.yaml` 규칙의 예외이다.
- `olm`은 예외다. 클러스터당 values 파일이 `olm/appset/`에 하나만 있고 파일 이름도 클러스터 이름과 달라도 된다(아래 "olm 컴포넌트").
- `02-components/olm/appset`은 릴리스가 아니라 클러스터별 ApplicationSet을 렌더링하는 chart다(아래 "olm 컴포넌트").

### `-addons` 릴리스

`<컴포넌트>-addons`는 본체 컴포넌트(릴리스)가 설치한 CRD에 의존하는 추가 리소스를 담은 이 repo의 로컬 chart다. 본체 릴리스가 Healthy가 된 뒤 다음 wave로 배포된다. 리소스 종류는 `templates/` 아래 하위 디렉터리로 구분한다(예: `cilium-addons/templates/clusterwide-network-policies/`). EKS add-on(AWS 관리형)이나 컴포넌트의 선택 기능과는 무관하다.

### Namespace 관리

- namespace는 이 repo의 `namespaces` 컴포넌트(`02-components/namespaces/namespaces/<cluster>-values.yaml`의 `namespaces`)에서만 만든다. 새 인프라 Application은 `CreateNamespace=true`를 쓰지 않는다. 개발자 영역(k8s-chart)에서는 만들지 않는다.
- 관리 제외(`values.yaml`의 `reservedNamespaces`; 같은 이름을 넣으면 렌더링 실패): `kube-system`, `kube-public`, `kube-node-lease`, `default`(시스템), `argo`(Argo CD 자체), `olm`, `operators`(OLM 소유), `cilium-secrets`(cilium chart가 생성).
- 추가 방법: `<cluster>-values.yaml`의 `namespaces.<name>`에 항목을 추가한다. 필드: `mesh: ambient`(라벨 `istio.io/dataplane-mode: ambient`, 다른 값은 에러), `podSecurity.{enforce,audit,warn}`(`privileged|baseline|restricted` -> `pod-security.kubernetes.io/<mode>` 라벨), `labels`, `annotations`.
- 모든 Namespace에는 `argocd.argoproj.io/sync-options: Delete=false,Prune=false`가 붙어 Application이 지워져도 namespace와 안의 리소스는 삭제되지 않는다.
- `arc-system`, `arc-runners`는 ambient를 쓰지 않는다(결정). 예전에 `github-arc/namespace.yaml`이 ambient 라벨로 선언했고 과거 Argo가 apply한 기록(last-applied)도 있으나 현재 라이브에는 라벨이 없다(누가/왜 제거했는지는 확인하지 못함, 라벨 제거는 managedFields에 흔적이 남지 않는다). 따라서 선언을 제거해도 라이브는 변하지 않는다. ambient 사용 여부는 사용자 결정(사용 안 함)이며, 원하면 별도 PR에서 `mesh: ambient`로 추가한다. namespace 선언은 이 컴포넌트 한 곳에만 둔다.
- 주의: 라벨 변경은 트래픽에 영향을 준다. ambient 라벨은 해당 namespace의 Pod가 ztunnel을 타게/벗어나게 하므로 PR 리뷰를 엄격히 한다. Argo의 apply는 이전에 적용한 필드만 지우므로 **라벨 제거는 별도 확인 후 수행**한다(필드를 지워도 live에서 라벨이 안 지워질 수 있다).
- PSA(`podSecurity`)는 `warn`/`audit`로 먼저 측정한 뒤 `enforce`를 권장한다. 현재 어떤 namespace에도 설정하지 않았다.

Application/ApplicationSet/AppProject 이름은 hub의 `argo` namespace에서 repo 간에 공유된다. 이 repo의 root는 `root-infra`(k8s-chart의 root는 `root-apps`)이며, 새 리소스 이름이 다른 repo와 겹치지 않는지 확인한다.

### olm 컴포넌트 (Operator Lifecycle Manager)

OLM 업스트림 문서(olm.operatorframework.io)는 `operator-sdk olm install`만 안내하고 Helm/kustomize/GitOps 설치 방법이 없다. 그래서 이 repo에는 매니페스트를 두지 않고, 각 `kustomization.yaml`이 **업스트림 릴리스 자산(`crds.yaml`, `olm.yaml`)을 버전 고정 URL로 직접 참조**하며(`https://github.com/operator-framework/operator-lifecycle-manager/releases/download/<version>/...`), 변경은 `patches`로만 한다(CRD/Namespace에 `Delete=false,Prune=false`, `operators` 앱이 관리하는 `global-operators` OperatorGroup 제외). 참고: 업스트림 repo의 `deploy/upstream/quickstart/*.yaml`은 릴리스 자산과 내용이 달라 쓰지 않는다. CRD(`olm-crds`)는 wave 1, 나머지(`olm`)는 wave 2이며 둘 다 `ServerSideApply=true`(CRD가 커서 client-side apply 불가)이다.

배포 순서(RollingSync)는 클러스터마다 독립적으로 진행된다. 한 클러스터가 멈춰도 다른 클러스터의 배포를 막지 않는다.

```
ApplicationSet olm (01-application-sets/olm.yaml)            olm/appset/*-values.yaml 마다
 └─ Application olm-<cluster>-appset (project bootstrap)
     └─ ApplicationSet olm-<cluster>-appset (02-components/olm/appset, RollingSync)
         ├─ Application olm-crds-<cluster> (wave 1)
         └─ Application olm-<cluster>      (wave 2)
```

- **values 규칙이 다른 컴포넌트와 다르다(olm만)**: `02-components/olm/appset/*-values.yaml`이 유일한 클러스터 목록이다. 클러스터당 파일 하나이고 `global.cluster`로 판별한다. 파일 이름은 `-values.yaml`로 끝나면 자유다. `olm-crds/`와 `olm/`에는 values 파일을 두지 않는다(읽지 않는다). chart 기본값인 `appset/values.yaml`은 클러스터 목록이 아니다.
- 클러스터 추가: `appset/`에 `global.cluster`를 적은 `*-values.yaml`을 만든다. `olm-crds`와 `olm`이 함께 배포된다.
- 클러스터 제거: values 파일을 지우면 Application `olm-<cluster>-appset`만 없어진다. **ApplicationSet `olm-<cluster>-appset`과 컴포넌트 Application은 남아 `main`의 변경을 계속 배포한다.** 배포를 멈추려면 `kubectl delete applicationset -n argo olm-<cluster>-appset`을 실행한다(컴포넌트 Application이 함께 없어지고 OLM 리소스는 남는다).
- `global.cluster` 실수: 값이 없으면 ApplicationSet `olm`이 에러가 되어 모든 클러스터의 추가/제거가 멈춘다. 값이 두 파일에서 같으면 이름 중복 에러가 난다. 오타면 기존 클러스터는 위의 "제거" 상태가 되고, 오타 이름의 Application과 ApplicationSet이 새로 생긴다. 오타를 고친 뒤 남은 것은 `kubectl delete applicationset -n argo olm-<오타>-appset`으로 지운다.
- PR 검사 `validate-olm-values`가 값 누락, 형식 오류, 중복, 파일 0개, `olm-crds/`나 `olm/`에 잘못 둔 values 파일을 찾는다. **등록되지 않은 클러스터 이름(오타)은 찾지 못한다.** 로컬 실행: `ruby scripts/validate-olm-values.rb`
- **Application 정의만 바꾸는 변경**(`appset/templates`의 `path`, `ignoreDifferences` 등): RollingSync가 새 정의로 비교하기 전에 완료로 처리해 sync 없이 OutOfSync로 남거나 wave 순서가 지켜지지 않을 수 있다. 정의 변경과 버전 변경은 PR을 나누고, 머지 후 OutOfSync가 남으면 `olm-crds-<cluster>`, `olm-<cluster>` 순서로 수동 sync한다.
- **버전 변경 때 `olm-crds`가 먼저 배포된다는 보장은 없다.** RollingSync는 Application마다 따로 감지한 revision으로 판단하므로, `olm`이 새 커밋을 먼저 감지하면 `olm-crds`를 기다리지 않는다. 새 버전의 `olm`이 새 CRD를 먼저 요구하면 PR을 나눠 `olm-crds`를 먼저 머지하고, Synced/Healthy를 확인한 뒤 `olm`을 머지한다(이때만 두 버전이 잠시 다르다).
- 버전의 단일 출처는 `02-components/olm/olm-crds/kustomization.yaml`과 `02-components/olm/olm/kustomization.yaml`의 URL이며, **두 파일의 버전은 항상 같아야 한다**.
- 업그레이드: 두 파일의 URL 버전을 바꾸고, 변경 전/후 `kubectl kustomize 02-components/olm/olm-crds`, `.../olm` 렌더링을 비교(diff)해 PR에 첨부한다. 렌더링 시점에 github 접근이 필요하다.
- 롤백(버전 되돌리기) 주의: RollingSync가 실행하는 sync는 prune을 하지 않는다(생성된 Application에 `syncPolicy.automated.prune`이 없음). 새 버전에서 추가된 리소스(예: v0.46.0의 NetworkPolicy 7개)는 revert해도 남고 OutOfSync로 보이므로, 확인 후 해당 리소스만 수동으로 prune한다.
