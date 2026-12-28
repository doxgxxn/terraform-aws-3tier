# terraform-aws-3tier

[![PR checks](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/pr-checks.yml/badge.svg)](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/pr-checks.yml)
[![Security](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/security.yml/badge.svg)](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/security.yml)
[![LocalStack integration](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/localstack.yml/badge.svg)](https://github.com/doxgxxn/terraform-aws-3tier/actions/workflows/localstack.yml)

AWS 3-tier 웹 인프라(ALB → ECS Fargate → RDS PostgreSQL)를 Terraform으로 구축·운영하는 레포입니다.
모듈화된 코드 베이스 위에 **dev/prod 환경 분리**, **S3 원격 상태(네이티브 잠금)**, **GitHub OIDC 키리스 CI/CD**,
그리고 **DevSecOps 파이프라인** — 시크릿 스캔(gitleaks), IaC 스캔(tfsec·trivy·checkov, SARIF→Code Scanning),
**OPA/Conftest policy-as-code 게이트**, LocalStack 통합 테스트 — 를 포함합니다.
모든 PR은 보안 게이트를 전부 통과해야 머지됩니다.

## 아키텍처

```mermaid
flowchart LR
    User((Internet)) --> ALB

    subgraph VPC["VPC · 2 AZ"]
        subgraph pub["Public subnets"]
            ALB["ALB<br/>:80 (:443 w/ ACM)"]
            NAT["NAT GW<br/>(prod only)"]
        end
        subgraph appsub["Private app subnets"]
            ECS["ECS Fargate<br/>nginx app · CPU 오토스케일링"]
        end
        subgraph dbsub["Private db subnets<br/>(인터넷 라우트 없음)"]
            RDS[("RDS PostgreSQL 16<br/>prod: Multi-AZ")]
        end
    end

    ALB -->|"SG: ALB만 허용"| ECS
    ECS -->|"SG: app tier만 허용 :5432"| RDS
    ECS -.->|이미지 풀 · AWS API| NAT
    SSM["SSM Parameter Store<br/>(SecureString: DB 패스워드)"] -.->|ECS secrets 주입| ECS
```

보안 그룹이 체인으로 좁혀집니다: 인터넷 → ALB(:80/:443만) → 태스크(ALB SG에서만) → RDS(태스크 SG에서만, :5432). DB 서브넷에는 인터넷 라우트 자체가 없습니다.

## 디렉토리 구조

```
├── bootstrap/            # 1회 실행: 상태 버킷 + GitHub OIDC 롤 (키리스 CI의 기반)
├── modules/
│   ├── network/          # VPC, 3계층 서브넷(public/app/db), IGW, NAT 토글
│   ├── alb/              # ALB, SG, 타깃그룹, HTTP(S) 리스너 (ACM ARN 주면 443+리다이렉트)
│   ├── ecs-service/      # 클러스터, 태스크 정의, 서비스, IAM 롤 분리, 오토스케일링, 로그
│   └── rds/              # PostgreSQL, 서브넷 그룹, SG, SSM SecureString 패스워드
├── envs/
│   ├── dev/              # 비용 최소화: NAT 없음, 단일 AZ RDS, 에페메럴 전제
│   └── prod/             # 가용성 우선: NAT, Multi-AZ RDS, 태스크 2+, 삭제 보호
├── policy/
│   └── terraform/        # OPA/Rego 정책 + 유닛 테스트 (plan JSON을 게이트)
├── tests/
│   └── localstack/       # LocalStack 통합 테스트 루트 (network 모듈 apply→검증→destroy)
└── .github/workflows/    # pr-checks / security(스캔+정책) / localstack / deploy / destroy
```

## 핵심 설계 결정

- **원격 상태 = S3 + 네이티브 lockfile** — Terraform 1.10+의 `use_lockfile = true`를 사용해 DynamoDB 잠금 테이블 없이 상태 잠금을 처리합니다(DynamoDB 방식은 deprecated 수순). 버킷 이름은 계정 종속이라 커밋하지 않고 `-backend-config`로 주입합니다.
- **키리스 CI (GitHub OIDC)** — 장기 액세스 키를 GitHub Secrets에 넣지 않습니다. `bootstrap/`이 OIDC IdP와 이 레포 전용 trust policy를 가진 롤을 만들고, CI는 매 실행마다 단기 자격증명을 받습니다. IAM 권한은 `t3t-*` 프리픽스로 스코프.
- **시크릿은 코드·상태 외부로** — DB 마스터 패스워드는 `random_password`로 생성해 SSM SecureString에 저장하고, ECS 태스크 정의의 `secrets`(valueFrom)로 런타임에만 주입합니다. tfvars·레포·태스크 정의 JSON 어디에도 평문이 없습니다.
- **dev/prod는 같은 모듈, 다른 자세** — 환경 차이는 전부 모듈 입력으로 표현됩니다.

| | dev | prod |
|---|---|---|
| NAT 게이트웨이 | 없음 (태스크가 public 서브넷 + public IP, 인그레스는 여전히 ALB SG만) | 단일 NAT (예산 시 AZ당 NAT 전환) |
| ECS 태스크 | 1개 (max 2) | 2개+ 2AZ (max 4), CPU 타깃 트래킹 |
| RDS | db.t4g.micro 단일 AZ, 최종 스냅샷 생략 | Multi-AZ, 7일 백업, 삭제 보호, 최종 스냅샷 |
| 포지셔닝 | 에페메럴 (apply → 검증 → destroy) | 상시 운영 가정 |

- **tfsec 예외는 전부 근거 주석** — 공개 ALB, 데모용 CMK 미사용 등 의도된 예외는 `#tfsec:ignore:<rule> -- 사유` 형태로 코드에 남겨 스캐너를 끄지 않고 결정을 문서화합니다. checkov 예외도 같은 원칙으로 `.checkov.yaml`에 사유와 함께 명시합니다.

## 보안 파이프라인 (DevSecOps)

PR 하나가 머지되기까지 거치는 보안 게이트 전체 흐름입니다.

```mermaid
flowchart LR
    PR([PR / push]) --> SS["gitleaks<br/>시크릿 스캔 (전체 히스토리)"]
    PR --> IAC["IaC 스캔<br/>tfsec · trivy · checkov"]
    PR --> PT["conftest verify<br/>정책 유닛 테스트 15개"]
    PR --> LS["LocalStack<br/>apply → 실측 검증 → destroy"]
    IAC -->|SARIF| CS[(GitHub<br/>Code Scanning)]
    LS --> PLAN["dev 루트 전체 plan JSON"]
    PLAN --> OPA["OPA/Conftest<br/>policy-as-code 게이트"]
    SS & IAC & PT & OPA --> MERGE([merge → apply])
```

### 3중 스캐너 + 정책 게이트

| 레이어 | 도구 | 실패 기준 | 비고 |
|---|---|---|---|
| 시크릿 | gitleaks | 누출 1건 | `fetch-depth: 0` — 과거 커밋 포함 전체 히스토리 |
| IaC 정적 분석 | tfsec | MEDIUM+ | 루트 모듈별 매트릭스 |
| IaC 정적 분석 | trivy config | HIGH/CRITICAL | 전체 결과는 SARIF로 Code Scanning 탭에 업로드 |
| IaC 정책 스캔 | checkov | 수용 목록 외 전부 | 예외는 `.checkov.yaml`에 사유 명시 (200개 체크 통과) |
| Policy-as-Code | OPA/Conftest | deny 1건 | **실제 plan JSON**을 게이트 — 아래 참조 |

### OPA 정책 — 실제 plan을 막는다

정적 스캐너는 HCL을 보지만, `policy/terraform/`의 Rego 정책은 LocalStack을 상대로 생성한
**dev 루트 전체의 `terraform plan` JSON**(ALB+ECS+RDS 포함)을 검사합니다. 변수·조건식이
전부 해석된 최종 결과물을 막는 것이라 우회가 없습니다.

- **SG-001** — 80/443 외 포트의 0.0.0.0/0 인그레스 금지
- **RDS-001/002** — `publicly_accessible` 금지, `storage_encrypted` 강제
- **ECS-001/002** — privileged 컨테이너 금지, `readonlyRootFilesystem` 강제
- **NET-001** — 서브넷 `map_public_ip_on_launch` 금지 (public IP는 서비스 레벨에서 명시적으로만)
- **IAM-001** — `Allow` + `Action:*` + `Resource:*` 인라인 정책 금지

정책 자체도 테스트 대상입니다: `security_test.rego`의 유닛 테스트 15개가 "나쁜 plan은 deny,
정상 plan은 통과"를 CI에서 증명합니다 (`conftest verify`).

### 코드 레벨 하드닝

- **VPC 기본 SG 잠금** — `aws_default_security_group`을 룰 0개로 채택해 allow-all 기본 동작 제거. LocalStack 테스트가 룰 수 0을 실측 확인.
- **VPC Flow Logs** — REJECT 트래픽을 CloudWatch로 (고신호·저비용 슬라이스), 30일 보존.
- **불변 컨테이너** — `readonlyRootFilesystem: true`, 실행/태스크 IAM 롤 분리, 시크릿은 SSM valueFrom 주입만.
- **RDS** — 저장 시 암호화, 비공개, IAM DB 인증, postgresql/upgrade 로그 CloudWatch 내보내기, 스냅샷 태그 복사.
- **상태 버킷** — 버저닝 + SSE + 퍼블릭 액세스 차단 + 라이프사이클(비최신 버전 90일, 미완료 멀티파트 7일).
- **키리스 CI** — OIDC 단기 자격증명, IAM은 `t3t-*` 프리픽스 스코프. 장기 키가 존재하지 않으니 유출될 키도 없습니다.

## CI/CD 파이프라인

**PR → main:** `fmt` / `validate`(env·bootstrap 매트릭스) / `tflint`(recommended preset + AWS ruleset) / `tfsec`(MEDIUM+, 루트 모듈별 매트릭스)가 항상 실행됩니다. AWS 자격(레포 변수 `AWS_ROLE_ARN`)이 등록돼 있으면 env별 `terraform plan`이 실행되고 결과가 **PR 코멘트로 업서트**됩니다(env별 스티키 코멘트). 자격 미등록 상태에서는 plan/deploy 잡이 **자동 skip**되어 파이프라인은 비용 0으로 녹색을 유지합니다.

**main 머지:** `deploy.yml`이 dev에 apply → `prod` environment(필수 리뷰어 설정 시 수동 승인 게이트)를 거쳐 prod에 apply. 동시 배포는 `concurrency`로 직렬화됩니다.

### LocalStack 통합 테스트

AWS 계정 없이도 매 PR·푸시마다 인프라가 **실제로 생성되는지**를 검증합니다. CI가 ubuntu 러너에서 LocalStack Community(docker)를 띄우고, `tests/localstack/` 루트로 network 모듈 전체(3계층 서브넷 6개·IGW·NAT·라우트 테이블)를 `terraform apply`한 뒤 AWS CLI(`--endpoint-url`)로 VPC CIDR·서브넷 수·IGW 어태치·NAT 상태·0.0.0.0/0 라우트를 실측 확인하고 `destroy`로 정리합니다. ALB·ECS·RDS는 LocalStack Pro 전용이라 apply 범위에서 의도적으로 제외하는 대신, ALB+ECS+RDS를 포함한 dev 루트 전체를 LocalStack 엔드포인트로 `terraform plan`하여 구성 전체가 클라우드 접근 없이 유효한 plan을 만드는 것까지 확인합니다 — 미지원 리소스를 억지로 강행하지 않고 지원 범위를 명시하는 쪽을 택했습니다.

**철수:** `destroy.yml`(workflow_dispatch)로 환경 단위 teardown — 에페메럴 dev의 비용 통제 수단입니다.

## 시작하기

```bash
# 1. 기반 생성 (로컬 관리자 자격증명, 1회)
cd bootstrap && terraform init && terraform apply

# 2. 출력 2개를 GitHub 레포 변수로 등록
#    tf_state_bucket -> TF_STATE_BUCKET / ci_role_arn -> AWS_ROLE_ARN
gh variable set TF_STATE_BUCKET -b "<tf_state_bucket>"
gh variable set AWS_ROLE_ARN -b "<ci_role_arn>"

# 3. 이후는 PR 플로우: 브랜치 → PR(plan 코멘트 확인) → 머지(자동 apply)
# 로컬에서 직접 돌릴 때:
cd envs/dev
terraform init -backend-config="bucket=<TF_STATE_BUCKET>"
terraform plan
```

## 비용

0원 운영이 기본 전제입니다.

- **dev를 에페메럴로 운용** — apply로 올려 검증·증빙 후 바로 destroy. 시간 과금 리소스(ALB·Fargate·RDS)는 수 시간 기준 수백 원 미만이며, 프리티어 계정(가입 12개월)에서는 ALB 750h/월·RDS db.t4g.micro 750h/월·20GiB 스토리지가 무료 범위입니다.
- Fargate는 프리티어가 없어 상시 가동 시 태스크 1개(0.25 vCPU/0.5GB)당 약 $9/월 — dev를 상시로 두지 않는 이유입니다.
- NAT 게이트웨이(~$32/월)는 dev에서 제거하고 트레이드오프(태스크 public IP, 인그레스는 SG로 차단 유지)를 코드 주석으로 남겼습니다.
- VPC·IGW·SG·SSM 스탠다드 파라미터·CloudWatch 소량 로그는 상시 무료입니다.

## 로컬 품질 체크

```bash
terraform fmt -check -recursive
terraform -chdir=envs/dev init -backend=false && terraform -chdir=envs/dev validate
tflint --recursive --config "$(pwd)/.tflint.hcl"
tfsec envs/dev --minimum-severity MEDIUM
trivy config . --severity HIGH,CRITICAL
checkov --config-file .checkov.yaml -d .
gitleaks git .
conftest verify --policy policy/terraform   # OPA 정책 유닛 테스트
```

## License

[MIT](LICENSE)
