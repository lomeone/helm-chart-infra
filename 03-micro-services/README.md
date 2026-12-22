# 03-micro-services

개발자 서비스([k8s-chart](https://github.com/lomeone/k8s-chart))를 배포하는 Argo CD 구조. 클러스터 관리자가 관리한다.
개발자는 k8s-chart에 chart와 values만 쓰고, **어디에 무엇을 배포할 수 있는지는 이 repo가 정한다.**

```
root-apps (00-root-app/root-apps.yaml, 최초 1회 수동 적용)
 └─ ApplicationSet micro-services (application-sets/)         services/*.yaml 마다
     └─ Application svc-<service>-appset (project apps-system)
         └─ ApplicationSet svc-<service> (service-appset/)     k8s-chart에 <cluster>-values.yaml이 있으면
             └─ Application svc-<service>-<cluster> (project apps)
```

`svc-` 접두사는 `argo` namespace에서 인프라 Application/ApplicationSet과 이름이 겹치지 않게 한다. 인프라 쪽 이름에는 쓰지 않는다.

## 서비스 등록

PR 하나로 다음을 함께 바꾼다.

1. namespace가 없으면 `02-components/namespaces/namespaces/<cluster>-values.yaml`에 추가
2. `02-components/appprojects/apps.yaml`의 `destinations`에 클러스터/namespace 추가
3. `03-micro-services/services/<service>.yaml` 추가. 파일 이름이 서비스 이름이고 k8s-chart의 `02-micro-services/<service>/`와 같아야 한다.

```yaml
namespace: lomeone
clusters: [lomeone]
```

선택 값(`autoSync`, `rollingSync`, `adoptExisting`)은 `service-appset/values.yaml`에 설명이 있다. 그 외 키는 렌더링이 실패한다.
로컬 확인: `helm template x 03-micro-services/service-appset --set service=<service> -f 03-micro-services/services/<service>.yaml`

## 권한 경계

k8s-chart에 무엇을 써도 바뀌지 않는 것:

| 항목 | 이유 |
|---|---|
| project, repoURL, revision, path, namespace, cluster, Application 이름 | service-appset이 등록 파일의 값만 쓴다. 개발자 values의 키는 template에서 참조하지 않는다 |
| 배포되는 서비스 | 등록 파일이 있는 서비스만 배포된다. k8s-chart에 디렉터리를 만드는 것만으로는 아무 일도 없다 |
| 리소스 종류와 namespace | AppProject `apps`가 렌더링 결과를 검사한다. templates에 직접 쓰든 chart dependency로 가져오든 같다 |
| 렌더링 도구 | `.argocd-source.yaml`로 plugin(helmfile)으로 바꾸거나 repoURL/path/revision을 바꿀 수 없다. releaseName, valueFiles 등 helm 옵션은 바꿀 수 있지만 결과는 같은 검사를 받는다 |

AppProject가 막지 **못하는** 것:

- **Pod 권한**: privileged, hostPath, hostNetwork Pod를 막지 않는다. 노드 권한을 얻으면 위 경계를 모두 우회할 수 있다. namespace의 `podSecurity.enforce: baseline`으로 막아야 한다(현재 미설정).
- **같은 project의 다른 namespace**: 허용된 namespace가 여러 개면 한 서비스가 `metadata.namespace`로 다른 서비스의 namespace에 배포할 수 있다. 이미 다른 Application이 관리하는 리소스는 `FailOnSharedResource`가 막는다.
- **ServiceAccount의 IAM role**: `role-arn` annotation은 자유롭게 쓸 수 있다. 실제 제한은 IAM trust policy(namespace:serviceaccount)가 한다.
- **hostname**: `external-gateway`가 모든 namespace의 route를 받으므로 HTTPRoute로 `*.lomeone.com`, `*.moyemap.com`의 아무 hostname이나 쓸 수 있다.
- **ExternalSecret**: ClusterSecretStore가 허용한 namespace라면 그 store가 읽을 수 있는 모든 secret을 읽을 수 있다. store의 `conditions`로 제한한다.
- **외부 chart와 이미지**: dependency로 공개 chart를 받거나 임의의 이미지를 쓰는 것은 막지 않는다.

리소스 종류를 추가할 때(`namespaceResourceWhitelist`): IAM 같은 클라우드 리소스 CRD, Role/RoleBinding, OLM 리소스는 이 경계를 우회하는 수단이 되므로 넣지 않는다.

## 기존 Application에서 인수(컷오버)

같은 리소스를 관리하는 Application이 이미 있을 때의 순서. 기존 Application이 있는 상태에서 `adoptExisting` 없이 등록해도 `FailOnSharedResource`가 sync를 실패시키므로 덮어쓰지 않는다.

1. k8s-chart `main`의 렌더링이 라이브 리소스와 같은지 확인하고, 기존 Application 매니페스트를 백업한다.
2. `adoptExisting: true`로 등록한다. Application만 생기고 sync되지 않는다.
3. 기존 Application을 **non-cascading**으로 삭제한다(워크로드는 남는다).
4. 새 Application의 diff가 `argocd.argoproj.io/tracking-id`뿐인지 확인하고 수동 sync한다.
5. `adoptExisting`을 제거하는 PR을 머지한다. 이때부터 자동 sync된다(`autoSync: false`가 아니면).

기존 Application을 지운 뒤에도 리소스에 이전 tracking-id가 남아 있어 `FailOnSharedResource`가 계속 막기 때문에 `adoptExisting`이 필요하다.

## 서비스 폐기

자동으로 지워지는 것은 Application까지이고 워크로드는 남는다.

1. `services/<service>.yaml`을 지우는 PR을 머지한다. Application `svc-<service>-appset`이 없어진다.
2. ApplicationSet `svc-<service>`를 지운다(생성된 Application도 함께 없어지고 워크로드는 남는다).
3. 남은 워크로드를 확인하고 지운다.
4. 필요 없어진 `apps`의 destination과 namespace를 정리한다.

2, 3은 클러스터를 직접 바꾸는 작업이므로 승인 후 실행한다.
