# Dev FE·BE·recommendation·MySQL 실행과 내부 통신

## 이번 구성의 범위

공용 Dev EC2에서 Nginx, Next.js, NestJS, FastAPI recommendation, MySQL을 Docker Compose로 실행한다. BE는 `GET /api/health`에 `{"status":"ok","service":"jobdam-be"}`를 반환한다. 이 API는 DB 상태를 조회하지 않는다. recommendation은 `GET /health`만 제공하고 BE의 `GET /api/health/recommendation`으로 BE→recommendation 통신을 확인한다.

MySQL은 8.0.46, 기본 저장 엔진 InnoDB, 기본 문자셋 utf8mb4, 정렬 규칙 utf8mb4_unicode_ci를 사용한다. MySQL 시스템 DB만 초기화한다. 앱용 DB, 테이블, ORM, 마이그레이션, 앱용 DB 계정은 아직 만들지 않는다.

## 요청 흐름

```mermaid
flowchart LR
    Browser[브라우저] -->|FE 도메인 HTTPS 443| Nginx
    subgraph EC2[Dev EC2]
        Nginx -->|frontend:3000| FE[Next.js]
        FE -->|backend:4000/api/health| BE[NestJS]
        BE -->|recommendation:8000/health| Recommendation[FastAPI recommendation]
        Nginx -->|API 키 검사 후 /recommendation/ 접두사 제거| Recommendation
        BE -.->|db:3306 · 현재는 연결 검증만| DB[MySQL]
        DB --> Volume[영구 데이터 볼륨]
    end
```

`app` 네트워크에는 Nginx·FE·BE가 연결된다. `recommendation` 네트워크에는 Nginx·BE·recommendation이 연결된다. `database` 네트워크에는 BE·MySQL만 연결하고 외부로 라우팅하지 않는다. FE와 Nginx는 DB 네트워크에 참여하지 않으며 recommendation도 DB에 직접 연결하지 않는다.

| 호출 | 주소 | 현재 상태 |
|---|---|---|
| 브라우저 → FE | `https://jobdam-dev.duckdns.org` | HTTP는 HTTPS로 이동 |
| 로컬 서버 → 공용 Dev BE | `https://jobdam-api-dev.duckdns.org/api/health` | `X-Dev-Api-Key` 필요 |
| FE 서버 → BE | `http://backend:4000/api/health` | 배포 검증에서 FE 컨테이너 안의 Node.js로 호출 |
| BE → MySQL | `db:3306` | TCP 연결 검증. 앱 계정 인증·쿼리는 후속 작업 |
| 로컬 BE → Dev recommendation | `https://jobdam-api-dev.duckdns.org/recommendation/health` | `X-Dev-Api-Key` 필요 |
| Dev BE → recommendation | `http://recommendation:8000/health` | 내부 통신, 키 없음 |
| BE → DB 데이터 조회·저장 | 이후 DB 드라이버/ORM으로 구현 | 아직 없음 |

`backend`, `db`는 Docker 내부 DNS 이름이다. 브라우저나 개발자 PC에서는 해석되지 않는다. 컨테이너 안의 `localhost`는 그 컨테이너 자신이므로 다른 서비스를 부를 때 사용하지 않는다.

BE·recommendation·DB에는 호스트 포트를 연결하지 않는다. Nginx만 80·443을 공개하고, API 도메인의 `/api/`와 `/recommendation/` 요청은 개발용 키를 확인한 뒤 해당 서비스로 전달한다. 키가 없거나 틀리면 401, API의 HTTP 요청은 403이며 나머지 API 도메인 경로는 404다. IP 직접 접근과 알 수 없는 호스트는 거부한다. 인증서·키 관리와 검증은 [HTTPS 운영 안내](dev-https.md)를 따른다.

## FE에서 BE 호출

FE Actions의 `BE_BASE_URL` GitHub Secret이 배포 스크립트와 Compose를 거쳐 FE 실행 환경에 주입된다. 현재 값은 `http://backend:4000/api`이며 Compose에는 주소를 고정하지 않는다. 성공한 설정은 EC2의 `.frontend.env`에 유지한다. FE 서버 코드에서는 서버 전용 공통 요청 함수를 사용한다.

```ts
import { beFetch } from '@/lib/server/be-fetch';

// Server Component, Server Action, Route Handler의 요청 처리 중 호출
const response = await beFetch('/health');
const result = await response.json();
```

이 환경변수에는 `NEXT_PUBLIC_` 접두사를 붙이지 않는다. 서버에서 BE를 호출하므로 이 구간에 브라우저 CORS 설정은 필요하지 않다. 사용자 인증 기능이 생기면 토큰·권한 처리는 별도로 구현한다.

## DB 연결과 비밀번호

BE에는 향후 연결에 사용할 `DB_HOST=db`, `DB_PORT=3306`을 넣어 둔다. 아직 DB 연결 라이브러리·계정·앱용 DB가 없으므로 BE가 SQL을 실행하지는 않는다. 배포 검증은 BE에서 MySQL의 TCP 포트에 연결하고, MySQL 컨테이너 안에서는 관리자 인증 후 `SELECT 1`을 실행한다. 두 검사는 별개이며 BE의 DB 인증·쿼리 성공을 뜻하지 않는다.

관리자 비밀번호의 원본은 시드니 리전 Parameter Store의 `/jobdam/dev/mysql/root-password`다. Standard 등급의 `SecureString`으로 저장하며 KMS 키 `alias/aws/ssm`을 사용한다. 최초 EC2에서 생성했던 64자리 값을 그대로 이전하므로 MySQL 계정 비밀번호는 변경하지 않는다.

infra·FE·BE 배포 스크립트는 EC2 IAM 역할로 Parameter Store를 조회한다. EC2의 기존 `AmazonSSMManagedInstanceCore` 정책에 `GetParameter` 권한이 포함돼 있다. 별도의 AWS 키를 컨테이너에 넣지 않는다. 최초 이전 때만 지정한 Parameter에 `PutParameter`하는 임시 정책을 추가하고, 이전 검증 후 제거한다. 임시 정책 예시는 `aws/ec2-mysql-root-migration-policy.json`이며 자동 배포에서 적용하지 않는다.

읽어온 값은 `/opt/jobdam/secrets/mysql-root-password`라는 실행용 사본으로 MySQL에만 읽기 전용 연결한다. 호스트 디렉터리는 root만 접근하는 0700, 파일은 MySQL 컨테이너의 비root 프로세스가 읽을 수 있는 0444 권한이다. Parameter가 없거나 복호화할 수 없거나 형식이 다르면 배포를 중단한다. 임의의 새 비밀번호를 생성하지 않는다.

사본이 이미 있으면 Parameter 값과 같은지 확인하고 파일을 교체하지 않아 기존 컨테이너의 파일 마운트를 유지한다. DB가 실행 중이면 저장된 값으로 로컬 소켓 인증까지 검사한다. 사본이 없으면 Parameter Store에서 복구한다. 비밀값은 Git, 이미지, GitHub Secrets, SSM 명령 본문이나 로그에 포함하지 않는다.

Parameter와 기존 사본의 값이 다르면 덮어쓰지 않고 중단한다. 이 절차는 비밀번호 자동 교체 기능이 아니다. 비밀번호를 교체하려면 MySQL 계정 변경, Parameter 값, 실행용 사본을 별도로 맞춰야 한다. DB 데이터 볼륨의 백업은 비밀번호 보관과 별개다.

앱 기능을 구현할 때는 필요한 DB에만 권한이 있는 앱 계정을 따로 만든다. 관리자 비밀번호는 BE에 전달하지 않는다.

## 데이터 보존

`jobdam-dev-mysql-data` 볼륨을 MySQL의 `/var/lib/mysql`에 연결한다. 컨테이너나 BE 이미지를 교체해도 볼륨은 유지한다. 일반 배포에서 `down -v`나 볼륨 삭제를 실행하지 않는다.

볼륨 보존은 백업이 아니다. EC2 디스크 장애에 대비한 백업·복원 절차는 후속 작업이다. 아직 앱 데이터는 없다.

## 배포 역할

| 레포 | 변경하는 내용 | 실행 조건 |
|---|---|---|
| jobdam-fe | FE 이미지 | 기존 수동 Actions |
| jobdam-be | BE 이미지·더미 API | `Deploy BE to dev` 수동 Actions |
| jobdam-recommendation | FastAPI 이미지·health API | `Deploy recommendation to dev` 수동 Actions |
| jobdam-infra | Compose·Nginx·배포 스크립트 | 대상 파일을 main에 반영하거나 수동 실행 |

BE Actions는 테스트·빌드, 실행 이미지의 HTTP 검사, ECR 업로드를 수행한 뒤 SSM으로 `deploy-be.sh`를 호출한다. `deploy=false`는 최초 infra 구성에 필요한 이미지 업로드만 수행할 때 사용한다.

배포용 IAM 사용자 `jobdam-github-actions`에는 기존 FE·SSM 권한에 더해 `jobdam-be` ECR 저장소 업로드·태그 조회 권한을 부여한다. 추가 정책은 `aws/github-actions-be-ecr-policy.json`에 기록한다. 이 JSON은 문서화된 정책이며 infra Actions가 IAM에 자동 적용하지 않는다.

EC2의 `/opt/jobdam/.images.env`에는 마지막으로 성공한 FE·BE·recommendation 이미지 주소를, `.frontend.env`에는 FE의 `BE_BASE_URL`을 보관한다. 처음 전환할 때 `.frontend.env`가 없으면 실행 중인 FE에서 기존 값을 읽어 보존한다. 초기 서버에서는 `.frontend.env`에 값이 먼저 필요하다. 이 파일을 셸 코드로 실행하지 않고 허용한 변수만 읽는다.

적용 직전 실행 중인 컨테이너도 확인해서 다른 앱의 버전을 유지한다. 각 앱 배포는 해당 서비스만 갱신한다. FE 배포 실패 시 이전 이미지와 BE 주소를 함께 복원하고 성공한 설정 파일은 유지한다. recommendation 배포도 검증 실패 시 이전 이미지로 복원한다. BE·infra 배포와 인증서 갱신도 저장된 FE 설정을 사용한다. 모든 배포 스크립트는 같은 파일 잠금으로 동시 실행을 방지한다.

infra 적용은 기존 파일을 백업하고 새 설정을 검증한 뒤 서비스를 갱신한다. 실패 시 이전 파일 복원을 시도한다. DB 데이터·관리자 비밀번호는 삭제하지 않는다. 첫 구성에서 실패하면 새 BE·DB 컨테이너가 남을 수 있으므로 상태를 확인한다. 설정 복원은 DB 데이터나 스키마 복원이 아니다.

앱·인프라 배포와 인증서 갱신 점검이 성공하면 EC2에서 FE·BE·추천 서비스·MySQL·Nginx·Certbot의 미사용 이미지를 정리한다. 새 이미지를 받기 전에 로컬 이미지 ID를 기록하므로 같은 태그를 다시 받아 이름이 사라진 구버전도 추적할 수 있다. 현재 Compose 설정의 이미지, 실행·중지된 컨테이너의 이미지, 인증서 갱신에 지정된 Certbot 이미지는 보관한다. 앱 배포 검증이 실패하면 정리를 건너뛰고 기존 롤백 절차를 실행한다. 이전 앱 버전은 ECR의 커밋 태그로 다시 배포할 수 있다. DB 데이터는 별도의 볼륨에 보관한다.

## 최초 배포 순서

1. BE Actions를 `deploy=false`로 실행해서 커밋 태그 이미지를 ECR에 올린다.
2. EC2의 `.images.env`에 실행 중인 FE 이미지와 첫 BE 이미지 주소를 기록한다. `.frontend.env`에는 `BE_BASE_URL=<FE가 사용할 BE 주소>` 한 줄을 준비한다. 기존 FE가 실행 중이면 최초 전환에서 그 값을 가져온다. 이 파일에는 API 키를 넣지 않는다.
3. Parameter Store의 root `SecureString`을 먼저 준비한다. 기존 EC2 파일에서 이전할 때는 임시 권한으로 `scripts/migrate-mysql-root-parameter.sh`를 실행한다. 기존 Parameter가 다른 값이면 덮어쓰지 않는다. 이전 후 임시 쓰기 권한을 제거한다.
4. [HTTPS 운영 안내](dev-https.md)에 따라 API SecureString과 최초 인증서를 준비한다. infra 변경을 main에 반영하면 자동 실행이 Parameter를 읽고 설정·내부 연결·HTTPS 접근 경계를 검증한다.
5. BE Actions를 기본 `deploy=true`로 실행해 단독 BE 배포 경로도 확인한다.

## 로컬 개발과 후속 작업

recommendation 최초 추가 시에는 해당 레포 Actions를 `deploy=false`로 실행하고 infra Actions Variable `RECOMMENDATION_INITIAL_IMAGE`에 게시된 ECR 커밋 태그 주소를 넣는다. infra를 적용하면 이미지 주소를 `.images.env`에 저장한다. 이후에는 저장된 주소·실행 중 이미지가 우선하므로 초기 Variable은 제거해도 된다. ECR·IAM은 infra workflow가 자동 생성하지 않으며 업로드 권한은 `aws/github-actions-recommendation-ecr-policy.json`에 기록한다.

BE의 `RECOMMENDATION_BASE_URL`은 Compose가 `http://recommendation:8000`으로 주입한다. 로컬 BE는 BE 레포의 `scripts/setup-local-recommendation.ps1`로 공개 주소와 API 키를 `.env`에 설정한다. `NODE_ENV`와 관계없이 키가 있을 때만 헤더로 보내며, EC2 BE에는 키를 넣지 않는다. BE 요청 함수·확인 API 사용법은 BE 레포의 `docs/recommendation.md`를 따른다.

로컬 BE는 개발자 PC의 MySQL을 사용한다. 직접 설치하거나 BE 레포에 로컬 DB용 Compose를 추가할 수 있다. 로컬 BE가 PC에서 실행되면 DB 주소는 `127.0.0.1:<로컬 포트>`다. Dev의 `db:3306`을 로컬에서 그대로 사용하지 않는다.

공용 Dev BE·DB의 호스트 포트는 열려 있지 않다. 로컬 Next.js 서버는 API 도메인의 HTTPS 경로에 `X-Dev-Api-Key`를 넣어 BE에 접근한다. 키와 호출 함수는 서버에서만 사용한다. FE의 공통 fetch 함수와 로컬 환경변수 설정은 FE 레포에서 관리한다.

다음 DB 작업은 ORM 선택, 앱용 DB·계정 생성, 마이그레이션, 실제 쿼리 검증이다. recommendation은 health와 통신만 준비했으며 실제 추천 기능은 후속 작업이다.

## 참고

- [MySQL 공식 Docker 이미지](https://hub.docker.com/_/mysql)
- [Docker Compose secrets](https://docs.docker.com/compose/how-tos/use-secrets/)
- [Docker Compose 네트워크](https://docs.docker.com/compose/how-tos/networking/)
- [Parameter Store SecureString](https://docs.aws.amazon.com/systems-manager/latest/userguide/secure-string-parameter-kms-encryption.html)
