# Dev FE·BE·recommendation·MySQL 실행과 내부 통신

## 이번 구성의 범위

공용 Dev EC2에서 Nginx, Next.js, NestJS, FastAPI recommendation, MySQL을 Docker Compose로 실행한다. BE는 `GET /api/health`에 `{"status":"ok","service":"jobdam-be"}`를 반환한다. 이 API는 DB 상태를 조회하지 않는다. recommendation은 `GET /health`만 제공하고 BE의 `GET /api/health/recommendation`으로 BE→recommendation 통신을 확인한다.

MySQL은 8.0.46, 기본 저장 엔진 InnoDB, 기본 문자셋 utf8mb4, 정렬 규칙 utf8mb4_unicode_ci를 사용한다. 앱용 DB `jobdam`과 앱 계정·마이그레이션 계정은 1회성 bootstrap 스크립트로 만들고, 테이블은 BE 배포 때 BE 이미지의 마이그레이션(`node dist/db/migrate.js`)으로 만든다. 자세한 내용은 [앱 DB·계정과 마이그레이션](#앱-db계정과-마이그레이션)을 참고한다.

## 요청 흐름

```mermaid
flowchart LR
    Browser[브라우저] -->|FE 도메인 HTTPS 443| Nginx
    subgraph EC2[Dev EC2]
        Nginx -->|frontend:3000| FE[Next.js]
        FE -->|backend:4000/api/health| BE[NestJS]
        BE -->|recommendation:8000/health| Recommendation[FastAPI recommendation]
        Nginx -->|API 키 검사 후 /recommendation/ 접두사 제거| Recommendation
        BE -->|db:3306 · jobdam_app| DB[MySQL]
        Migrate[migrate 일회성] -->|db:3306 · jobdam_migrator| DB
        DB --> Volume[영구 데이터 볼륨]
    end
```

`app` 네트워크에는 Nginx·FE·BE가 연결된다. `recommendation` 네트워크에는 Nginx·BE·recommendation이 연결된다. `database` 네트워크에는 BE·MySQL만 연결하고 외부로 라우팅하지 않는다. FE와 Nginx는 DB 네트워크에 참여하지 않으며 recommendation도 DB에 직접 연결하지 않는다.

| 호출 | 주소 | 현재 상태 |
|---|---|---|
| 브라우저 → FE | `https://jobdam-dev.duckdns.org` | HTTP는 HTTPS로 이동 |
| 로컬 서버 → 공용 Dev BE | `https://jobdam-api-dev.duckdns.org/api/health` | `X-Dev-Api-Key` 필요 |
| FE 서버 → BE | `http://backend:4000/api/health` | 배포 검증에서 FE 컨테이너 안의 Node.js로 호출 |
| BE → MySQL | `db:3306` | TCP 연결 검증, 앱 계정 설정 후에는 `/api/health/db`로 인증·`SELECT 1` 검증 |
| 로컬 BE → Dev recommendation | `https://jobdam-api-dev.duckdns.org/recommendation/health` | `X-Dev-Api-Key` 필요 |
| Dev BE → recommendation | `http://recommendation:8000/health` | 내부 통신, 키 없음 |
| BE → DB 데이터 조회·저장 | `jobdam_app` 계정, Drizzle ORM | 스키마·기준 데이터만. 업무 API는 후속 |

`backend`, `db`는 Docker 내부 DNS 이름이다. 브라우저나 개발자 PC에서는 해석되지 않는다. 컨테이너 안의 `localhost`는 그 컨테이너 자신이므로 다른 서비스를 부를 때 사용하지 않는다.

BE·recommendation·DB에는 호스트 포트를 연결하지 않는다. Nginx만 80·443을 공개한다. API 도메인에서 Swagger 문서는 공개하고 `/recommendation/`은 추천 서비스로 보낸다. 나머지 HTTPS 요청은 개발용 키를 검사해 경로 그대로 BE에 전달한다. 보호된 경로에 키가 없거나 틀리면 401, API의 일반 HTTP 호출은 403이다. 인증서·키 관리와 검증은 [HTTPS 운영 안내](dev-https.md)를 따른다.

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

BE에는 항상 `DB_HOST=db`, `DB_PORT=3306`을 넣는다. 앱 계정이 설정된 뒤에는 `DB_NAME`·`DB_USER`·`DB_PASSWORD_FILE`도 넣는다([앱 DB·계정과 마이그레이션](#앱-db계정과-마이그레이션)). 배포 검증은 BE에서 MySQL의 TCP 포트에 연결하고, MySQL 컨테이너 안에서는 관리자 인증 후 `SELECT 1`을 실행한다. 앱 계정이 설정돼 있으면 BE의 `/api/health/db`로 앱 계정 인증·쿼리까지 확인한다.

관리자 비밀번호의 원본은 시드니 리전 Parameter Store의 `/jobdam/dev/mysql/root-password`다. Standard 등급의 `SecureString`으로 저장하며 KMS 키 `alias/aws/ssm`을 사용한다. 최초 EC2에서 생성했던 64자리 값을 그대로 이전하므로 MySQL 계정 비밀번호는 변경하지 않는다.

infra·FE·BE 배포 스크립트는 EC2 IAM 역할로 Parameter Store를 조회한다. EC2의 기존 `AmazonSSMManagedInstanceCore` 정책에 `GetParameter` 권한이 포함돼 있다. 별도의 AWS 키를 컨테이너에 넣지 않는다. 최초 이전 때만 지정한 Parameter에 `PutParameter`하는 임시 정책을 추가하고, 이전 검증 후 제거한다. 임시 정책 예시는 `aws/ec2-mysql-root-migration-policy.json`이며 자동 배포에서 적용하지 않는다.

읽어온 값은 `/opt/jobdam/secrets/mysql-root-password`라는 실행용 사본으로 MySQL에만 읽기 전용 연결한다. 호스트 디렉터리는 root만 접근하는 0700, 파일은 MySQL 컨테이너의 비root 프로세스가 읽을 수 있는 0444 권한이다. Parameter가 없거나 복호화할 수 없거나 형식이 다르면 배포를 중단한다. 임의의 새 비밀번호를 생성하지 않는다.

사본이 이미 있으면 Parameter 값과 같은지 확인하고 파일을 교체하지 않아 기존 컨테이너의 파일 마운트를 유지한다. DB가 실행 중이면 저장된 값으로 로컬 소켓 인증까지 검사한다. 사본이 없으면 Parameter Store에서 복구한다. 비밀값은 Git, 이미지, GitHub Secrets, SSM 명령 본문이나 로그에 포함하지 않는다.

Parameter와 기존 사본의 값이 다르면 덮어쓰지 않고 중단한다. 이 절차는 비밀번호 자동 교체 기능이 아니다. 비밀번호를 교체하려면 MySQL 계정 변경, Parameter 값, 실행용 사본을 별도로 맞춰야 한다. DB 데이터 볼륨의 백업은 비밀번호 보관과 별개다.

관리자 비밀번호는 BE에 전달하지 않는다. BE는 `jobdam` DB에만 권한이 있는 앱 계정을 사용한다.

## 앱 DB·계정과 마이그레이션

| 항목 | 값 |
|---|---|
| 업무 DB | `jobdam` (`utf8mb4` / `utf8mb4_unicode_ci`) |
| 앱 계정 | `jobdam_app`@`%`: `jobdam.*`에 `SELECT, INSERT, UPDATE, DELETE` |
| 마이그레이션 계정 | `jobdam_migrator`@`%`: `jobdam.*`에 `ALL PRIVILEGES` |
| 비밀번호 원본 | Parameter Store SecureString `/jobdam/dev/mysql/app-password`, `/jobdam/dev/mysql/migrator-password` (64자리 hex, `alias/aws/ssm`) |
| EC2 사본 | `/opt/jobdam/secrets/mysql-app-password`, `/opt/jobdam/secrets/mysql-migrator-password` (0444, 디렉터리 0700) |

`@'%'`로 만드는 이유: `database` 네트워크는 `internal`이고 3306은 호스트에 공개되지 않으며 컨테이너 IP가 고정되지 않는다. root는 기존대로 `localhost` 전용이다.

어떤 값이 어느 컨테이너에 들어가는가

| 컨테이너 | 환경변수 | Compose secret |
|---|---|---|
| `backend` (상시) | `DB_HOST=db`, `DB_PORT=3306`, `DB_NAME=jobdam`, `DB_USER=jobdam_app`, `DB_PASSWORD_FILE=/run/secrets/mysql_app_password` | `mysql_app_password` |
| `migrate` (일회성) | `DB_HOST=db`, `DB_PORT=3306`, `DB_NAME=jobdam`, `DB_MIGRATION_USER=jobdam_migrator`, `DB_MIGRATION_PASSWORD_FILE=/run/secrets/mysql_migrator_password` | `mysql_migrator_password` |

마이그레이션 계정은 `backend`에 넣지 않는다.

### Compose 파일 구성

앱 DB 관련 설정(backend의 DB 변수·secret, `migrate` 서비스)은 `compose.dev-db.yaml`에 따로 둔다. 배포 스크립트(`select_compose`)는 두 비밀번호 사본이 **모두 있을 때만** `-f compose.dev-db.yaml`을 덧붙인다.

- 이유: Compose(비 Swarm)의 파일 secret은 bind mount다. 원본 파일이 없어도 `docker compose config`는 통과하지만, `up` 때 Docker가 그 경로에 **빈 디렉터리**를 만들어 마운트한다. 그러면 앱이 비밀번호를 읽지 못하고, 호스트에 남은 디렉터리 때문에 이후 동기화도 멈춘다. 빈 placeholder 파일은 앱이 빈 비밀번호로 접속을 시도하게 되므로 쓰지 않는다.
- 결과: bootstrap 전에는 기존과 똑같이 동작한다(backend에 DB 계정 없음, `/api/health/db`는 503, 마이그레이션 없음). infra 변경을 bootstrap보다 먼저 반영해도 배포가 깨지지 않는다.
- `migrate`는 `profiles: [migrate]`라서 평소 `up`에서는 뜨지 않고 `docker compose run`으로만 실행된다.

### 비밀번호 동기화

`sync_mysql_app_secrets`(`deploy-common.sh`)는 root 비밀번호와 같은 규칙을 따르며 BE·infra 배포마다 호출된다.

| 상태 | 동작 |
|---|---|
| 두 Parameter 모두 없음, 사본도 없음 | 경고만 출력하고 건너뜀 (bootstrap 전) |
| 하나만 있음 / Parameter는 없는데 사본이 있음 | 배포 중단 |
| 조회 실패(권한·네트워크), SecureString 아님, 64 hex 형식 아님 | 배포 중단, 기존 사본 유지 |
| 기존 사본과 값이 다름 | 배포 중단 (교체는 명시적인 회전 작업으로만) |
| DB 실행 중인데 두 계정 중 하나라도 `SELECT 1` 인증 실패 | 배포 중단, 사본 설치 안 함 |
| 정상 | 사본이 없으면 생성(0444), 있으면 inode 유지 |

파일 권한 0444: Compose 파일 secret은 호스트 소유권·권한을 그대로 가진 bind mount이고, backend·migrate는 이미지의 비root `node` 사용자로 실행된다. 호스트의 다른 사용자는 0700인 `secrets/` 디렉터리 때문에 접근할 수 없다.

### BE 배포 순서 (`deploy-be.sh`)

1. `load_images` → `sync_mysql_root_secret` → `sync_mysql_app_secrets`
2. 새 BE 이미지 pull
3. (앱 계정이 설정된 경우) 배포 전 백업: root로 `mysqldump --single-transaction --databases jobdam` → `/opt/jobdam/backups/`
4. (앱 계정이 설정된 경우) `docker compose run --rm --no-deps migrate`: **새 이미지**로 `node dist/db/migrate.js`. 이 동안 기존 backend는 계속 동작한다
5. 마이그레이션이 실패(종료 코드 1)하면 **backend를 교체하지 않고** 종료 코드 1로 끝난다. 스키마가 일부 적용됐을 수 있으므로 출력된 백업 경로를 확인하고 상태를 점검한다
6. 성공하면 backend 교체 → 기존 검증(내부 통신·FE·recommendation) + `/api/health/db`가 200·`"db":"ok"`인지 확인
7. 검증이 실패하면 이전 이미지로 backend를 되돌린다. **이미지 롤백은 스키마를 되돌리지 않는다.** 적용된 마이그레이션은 그대로 남으므로 마이그레이션은 이전 버전 앱과도 호환되게(추가 → 이관 → 전환 → 삭제) 작성한다

infra 적용(`apply-dev-infra.sh`)은 BE 이미지를 바꾸지 않으므로 마이그레이션을 실행하지 않는다. 비밀번호 동기화 후 앱 계정이 설정돼 있으면 backend에 DB 변수를 주입하고 `/api/health/db`까지 검증한다. 따라서 앱 계정을 설정한 뒤 infra를 적용할 때 실행 중인 BE 이미지는 `/api/health/db`를 지원하는 버전이어야 한다.

참고: BE Actions의 SSM `executionTimeout`은 480초다. 백업·마이그레이션(최대 120초)이 추가돼 최악의 경우(잠금 대기 + 마이그레이션 + 교체 실패 후 롤백) 이 시간을 넘을 수 있다. 실제로 시간 초과가 생기면 BE 레포에서 값을 늘린다.

### 배포 전 백업과 복원

- 위치: `/opt/jobdam/backups/jobdam-<UTC 시각>-<BE 커밋 앞 12자리>.sql` (디렉터리 0700, 파일 0600)
- 최근 10개만 남긴다. 여유 공간이 512 MiB 미만이면 백업 전에 배포를 중단한다
- 배포 때만 만든다. 정기 백업(cron)과 외부 저장(S3)은 아직 하지 않는다
- 실패 시 자동 복원은 하지 않는다. 필요하면 아래처럼 수동으로 복원한다

수동 복원 (EC2에서 root로):

```bash
cd /opt/jobdam
exec 9>.deploy-fe.lock; flock -w 60 9          # 배포와 동시에 실행하지 않음
db=$(docker ps -q --filter label=com.docker.compose.project=jobdam-dev --filter label=com.docker.compose.service=db)
dump=backups/jobdam-<시각>-<커밋>.sql
restore_sql() {  # 비밀번호는 stdin 첫 줄로만 전달
  { cat secrets/mysql-root-password; cat; } |
    docker exec -i "$db" sh -c 'IFS= read -r MYSQL_PWD; export MYSQL_PWD; exec mysql --protocol=SOCKET -u root'
}
# 덤프에는 백업 시점의 테이블만 있으므로, 이후 생긴 테이블까지 없애려면 먼저 DB를 비운다
echo 'DROP DATABASE jobdam; CREATE DATABASE jobdam DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;' | restore_sql
restore_sql < "$dump"
```

`DROP DATABASE`는 계정·권한을 지우지 않는다(권한은 `jobdam.*` 이름 기준). 복원한 뒤에는 그 시점과 맞는 BE 이미지로 되돌린다.

### 1회성 bootstrap (AWS 권한자)

`scripts/bootstrap-mysql-app-accounts.sh`는 자동 배포 payload에 포함하지 않는다. `migrate-mysql-root-parameter.sh`와 같은 성격의 1회성 스크립트다.

1. EC2 역할에 `aws/ec2-mysql-app-accounts-bootstrap-policy.json`(두 Parameter에 대한 `ssm:PutParameter`만)을 임시로 연결한다. 이 JSON은 문서화된 정책이며 infra Actions가 자동 적용하지 않는다.
2. 스크립트를 EC2의 `/opt/jobdam/scripts/`에 전달하고 SSM으로 `bash /opt/jobdam/scripts/bootstrap-mysql-app-accounts.sh`를 실행한다.
   - 두 Parameter가 없으면 64자리 hex 난수로 만들고(`Overwrite: false`), 있으면 그 값을 그대로 쓴다
   - 실행 중인 db 컨테이너에 root로 `CREATE DATABASE IF NOT EXISTS` / `CREATE USER IF NOT EXISTS` / `ALTER USER` / `GRANT`를 실행한다(BE 레포 `setup-local-db.ps1`과 같은 내용, 다시 실행해도 결과가 같음)
   - 두 계정으로 각각 `SELECT 1`을 확인하고 `jobdam_app`의 `CREATE TABLE`이 거부되는지 확인한다
   - 비밀번호는 명령줄 인자·출력에 남기지 않는다(stdin, 0600 임시 파일 후 삭제)
3. 출력에서 `SELECT 1 succeeded` 두 줄과 `DDL (CREATE TABLE) rejected as expected`를 확인한다.
4. 임시 정책을 제거한다.
5. 다음 infra 적용 또는 BE 배포에서 사본이 만들어지고 backend에 DB 계정이 주입된다. 그다음 BE 배포의 마이그레이션에서 테이블이 생긴다.

## 데이터 보존

`jobdam-dev-mysql-data` 볼륨을 MySQL의 `/var/lib/mysql`에 연결한다. 컨테이너나 BE 이미지를 교체해도 볼륨은 유지한다. 일반 배포에서 `down -v`나 볼륨 삭제를 실행하지 않는다.

볼륨 보존은 백업이 아니다. BE 배포 시 마이그레이션 직전의 `mysqldump`만 EC2 디스크에 남긴다([배포 전 백업과 복원](#배포-전-백업과-복원)). EC2 디스크 장애에 대비한 정기·외부 백업은 후속 작업이다.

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
6. 앱 DB는 [1회성 bootstrap](#1회성-bootstrap-aws-권한자) 후 infra 적용 → BE Actions `deploy=true` 순서로 반영한다. 실행 중인 BE 이미지는 `dist/db/migrate.js`와 `/api/health/db`가 포함된 버전이어야 한다.

## 로컬 개발과 후속 작업

recommendation 최초 추가 시에는 해당 레포 Actions를 `deploy=false`로 실행하고 infra Actions Variable `RECOMMENDATION_INITIAL_IMAGE`에 게시된 ECR 커밋 태그 주소를 넣는다. infra를 적용하면 이미지 주소를 `.images.env`에 저장한다. 이후에는 저장된 주소·실행 중 이미지가 우선하므로 초기 Variable은 제거해도 된다. ECR·IAM은 infra workflow가 자동 생성하지 않으며 업로드 권한은 `aws/github-actions-recommendation-ecr-policy.json`에 기록한다.

BE의 `RECOMMENDATION_BASE_URL`은 Compose가 `http://recommendation:8000`으로 주입한다. 로컬 BE는 BE 레포의 `scripts/setup-local-recommendation.ps1`로 공개 주소와 API 키를 `.env`에 설정한다. `NODE_ENV`와 관계없이 키가 있을 때만 헤더로 보내며, EC2 BE에는 키를 넣지 않는다. BE 요청 함수·확인 API 사용법은 BE 레포의 `docs/recommendation.md`를 따른다.

로컬 BE는 개발자 PC의 MySQL을 사용한다. 직접 설치하거나 BE 레포에 로컬 DB용 Compose를 추가할 수 있다. 로컬 BE가 PC에서 실행되면 DB 주소는 `127.0.0.1:<로컬 포트>`다. Dev의 `db:3306`을 로컬에서 그대로 사용하지 않는다.

공용 Dev BE·DB의 호스트 포트는 열려 있지 않다. 로컬 Next.js 서버는 API 도메인의 HTTPS 경로에 `X-Dev-Api-Key`를 넣어 BE에 접근한다. 키와 호출 함수는 서버에서만 사용한다. FE의 공통 fetch 함수와 로컬 환경변수 설정은 FE 레포에서 관리한다.

DB는 앱 계정·마이그레이션·`/api/health/db`까지 준비됐다. 업무 API·인증·테스트 seed, 비밀번호 자동 회전, 정기 백업은 후속 작업이다. recommendation은 health와 통신만 준비했으며 실제 추천 기능은 후속 작업이다.

## 참고

- [MySQL 공식 Docker 이미지](https://hub.docker.com/_/mysql)
- [Docker Compose secrets](https://docs.docker.com/compose/how-tos/use-secrets/)
- [Docker Compose 네트워크](https://docs.docker.com/compose/how-tos/networking/)
- [Parameter Store SecureString](https://docs.aws.amazon.com/systems-manager/latest/userguide/secure-string-parameter-kms-encryption.html)

## dev BE 증빙 사진

BE는 시니어가 올린 증빙 사진을 `EVIDENCE_STORAGE_DIR=/app/storage/evidence`에 저장한다. 컨테이너를 바꿔도 남도록 EC2의 `/opt/jobdam/evidence`를 연결한다. 인프라 적용과 BE 배포가 이 폴더를 BE 실행 사용자(node, uid 1000) 소유 0700으로 만든다. 사진은 최대 10MB이므로 두 HTTPS 서버 블록의 `client_max_body_size`를 `10m`으로 둔다. 이 폴더는 아직 백업하지 않으며 S3로 옮기면 볼륨을 뺀다.

## dev BE 문자 인증·AI 설정

인프라 적용과 BE 배포 시 EC2 역할이 Parameter Store의 `/jobdam/dev/auth/{otp-key,replay-key}`, `/jobdam/dev/solapi/{api-key,api-secret,sender}`, `/jobdam/dev/openai/api-key`, `/jobdam/dev/clova/{ocr-secret,ocr-invoke-url}`을 읽는다. 하나라도 없거나 형식이 맞지 않으면 파일을 바꾸지 않고 중단하므로, 새 Parameter는 이 변경을 적용하기 전에 먼저 등록한다. OpenAI 키는 SOLAPI `api-key`와 겹치지 않도록 `openai-api-key` 파일로 두고 `OPENAI_API_KEY_FILE`로 BE에 알린다. CLOVA OCR 값은 `clova-ocr-secret`, `clova-ocr-invoke-url` 파일로 두고 `CLOVA_OCR_SECRET_FILE`, `CLOVA_OCR_INVOKE_URL_FILE`로 알린다. Invoke URL은 https로 시작해야 한다. 발신번호를 뺀 키는 BE 전용 읽기 전용 디렉터리에 마운트하고, 등록 발신번호만 `SOLAPI_SENDER`로 주입한다. 값을 바꾼 뒤에는 Apply dev infrastructure 또는 BE 배포를 실행한다. 마이그레이션 서비스는 `JOBDAM_DEPLOY_ENV=dev`로 실행해 인증 기능이 있는 이미지에서 예약 테스트 계정도 준비한다.

### 외부 provider 키

외부 서비스 키는 Git, 이미지, GitHub Actions의 명령 본문에 넣지 않는다. EC2 역할이 시드니 리전 Parameter Store의 `SecureString`을 읽고, 배포 스크립트가 서비스별 파일로 렌더링한다.

| Parameter Store 경로 | 컨테이너 환경변수 | 주입 대상 |
| --- | --- | --- |
| `/jobdam/dev/provider/kakao-rest-api-key` | `KAKAO_REST_API_KEY` | backend |
| `/jobdam/dev/provider/kakao-mobility-rest-api-key` | `KAKAO_MOBILITY_REST_API_KEY` | backend |
| `/jobdam/dev/provider/openrouteservice-api-key` | `OPENROUTESERVICE_API_KEY` | backend |
| `/jobdam/dev/provider/commute-cache-hash-salt` | `COMMUTE_CACHE_HASH_SALT` | backend |
| `/jobdam/dev/provider/openai-recommendation-api-key` | `OPENAI_API_KEY` | recommendation |

BE용 OpenAI와 CLOVA 키는 위의 기존 `render-backend-auth.py` 흐름으로 관리한다. recommendation용 OpenAI 키만 별도 Parameter로 분리한다. 같은 실제 OpenAI 키를 사용하려면 두 Parameter에 같은 값을 저장할 수 있지만, 컨테이너에는 필요한 서비스에만 주입한다. recommendation에는 `OPENAI_EMBEDDING_MODEL=text-embedding-3-small`도 함께 주입한다.

배포 시 `scripts/render-provider-secrets.py`가 다음 파일을 생성한다.

- `/opt/jobdam/secrets/backend-provider.env` — backend 전용, 권한 0600
- `/opt/jobdam/secrets/recommendation-openai.env` — recommendation 전용, 권한 0600

Compose는 각 파일을 해당 서비스의 `env_file`로만 연결한다. Parameter가 누락되거나 `SecureString`이 아니거나 값 형식이 잘못되면 배포를 중단한다. 키를 교체하려면 Parameter Store 값을 먼저 준비하고 Apply dev infrastructure 또는 해당 서비스 배포를 실행한다.
