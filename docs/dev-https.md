# Dev 도메인·HTTPS·API 키

## 연결 구조

두 DuckDNS A 레코드는 Elastic IP `15.135.100.54`를 가리킨다. EC2는 시드니 리전의 `i-0ea81fbfd256a0775`다. IP는 DNS 연결 대상이며 직접 접속용으로 제공하지 않는다.

| 요청 | 동작 |
|---|---|
| `https://jobdam-dev.duckdns.org/` | Next.js로 전달 |
| FE 도메인의 HTTP | 같은 경로의 HTTPS로 308 이동 |
| `https://jobdam-api-dev.duckdns.org/api/health` | 정상 `X-Dev-Api-Key`가 있으면 BE 응답 200 |
| API 경로의 키 없음·오답 | 401 |
| API 도메인의 HTTP | 403. 키가 있는 요청은 처음부터 HTTPS 사용 |
| `https://jobdam-api-dev.duckdns.org/recommendation/health` | 정상 `X-Dev-Api-Key`가 있으면 FastAPI 응답 200. 키 없음·오답은 401 |
| `/docs`, Swagger UI 정적 파일, `/docs-json`, `/docs-yaml` | HTTPS에서 키 없이 문서 열람 |
| `/recommendation` | 404. 추천 서비스는 `/recommendation/` 아래에서 호출 |
| 그 밖의 HTTPS 경로(예: `/`) | 키를 확인한 뒤 경로와 쿼리를 그대로 NestJS에 전달. 미등록 경로는 BE가 404 반환 |
| 등록되지 않은 Host·IP 직접 접근 | HTTP 연결 종료, 알 수 없는 TLS SNI의 핸드셰이크 거부 |
| 두 도메인의 `/.well-known/acme-challenge/` HTTP 경로 | 인증기관의 도메인 검증 파일만 제공 |

정상 API 도메인을 Host/SNI로 지정해 IP에 직접 연결해도 보호된 경로는 같은 키 검사를 거친다. 이 키는 개발자용 외부 입구를 제한하며 사용자 인증·권한 검사를 대신하지 않는다. BE·recommendation·DB 컨테이너 포트는 호스트에 공개하지 않는다. Dev Next.js→BE는 `http://backend:4000/api`, BE→recommendation은 `http://recommendation:8000` 내부 주소를 사용하므로 Nginx용 키가 필요 없다.

보안 그룹에는 443/TCP 인터넷 접근을 추가했다. 기존 80/TCP 및 특정 IP의 SSH 22 규칙은 유지한다. DNS·보안 그룹·EIP는 이 Compose workflow가 자동 생성하는 리소스가 아니다.

## API 키 보관과 주입

팀원은 [dev Swagger UI](https://jobdam-api-dev.duckdns.org/docs)의 **Authorize → devApiKey**에 기존 dev 키를 입력해 API를 호출한다. 공개 문서와 추천 경로를 제외한 요청은 NestJS가 받는다. Nginx는 검증된 키 헤더와 사용자 쿠키를 BE에 전달한다. BE에 새 경로를 추가할 때 Nginx 설정을 바꿀 필요가 없다.

최초 적용 시 `SWAGGER_ENABLED`를 지원하는 BE 이미지를 dev에 먼저 배포하고 이 infra 변경을 적용한다. infra 검증은 키 없이 문서를 읽을 수 있는지, 실제 헬스체크가 키 유무에 따라 200 또는 401을 반환하는지 확인한다.

키는 EC2에서 암호학적 난수 32바이트를 64자리 16진수로 생성해 `/jobdam/dev/nginx/api-key`에 Standard SecureString으로 저장한다. KMS 키는 `alias/aws/ssm`이며 root 비밀번호와는 별개다. 최초 생성에만 EC2 역할에 지정 Parameter의 쓰기 권한을 임시 부여하고 제거한다.

infra 배포의 `render-api-secret.py`가 EC2 역할로 값을 조회한다. 64자리 소문자 16진수와 SecureString 형식을 검사한 뒤 다음 파일을 준비한다.

- `/opt/jobdam/secrets/dev-api-key`: 검증용 사본. root만 읽는 0600.
- `/opt/jobdam/secrets/nginx/dev-api-key.map`: Nginx가 읽는 키 검사 규칙. 파일 0600, 디렉터리 0700.

BE는 기존 키에서 계산한 SHA-256 값을 `DEV_API_KEY_SHA256_FILE`로 읽어 테스트 번호 요청을 검증한다. Nginx는 공개 문서와 FE·recommendation으로 보내는 요청에서 키 헤더를 제거한다. 배포 FE는 개발자 키 없이 BE를 내부 호출한다.

조회 실패·형식 오류·기존 키와 불일치하면 배포를 중단한다. Parameter만 바꾸는 것은 지원하는 키 교체 절차가 아니다. 교체 시 개발자 환경변수와 Nginx 실행 사본을 함께 전환하는 절차를 별도로 수행한다.

개발자는 권한 있는 AWS 콘솔의 시드니 리전 Parameter Store에서 값을 확인해 로컬 서버 전용 `DEV_API_KEY` 환경변수에 넣는다. FE의 `beFetch`는 이 변수에 값이 있으면 실행 모드와 관계없이 HTTPS 요청에 키를 넣는다. 로컬 `pnpm dev`와 production 모드의 `pnpm start` 모두 해당한다. EC2는 내부 BE 주소를 사용하고 키 환경변수를 설정하지 않으므로 보내지 않는다. FE의 BE 주소는 GitHub Secret `BE_BASE_URL`에서 런타임에 주입하고 로컬은 `.env.local`을 사용한다.

값은 채팅·Git·이미지·명령 인수·로그에 남기지 않는다. `nginx -T`는 전체 설정과 키까지 출력할 수 있으므로 사용하지 않고, 설정 확인은 `nginx -t`로 한다. [FE 설정·요청 함수 안내](https://github.com/tech-for-impact-jobdam/jobdam-fe/blob/main/docs/backend-requests.md)를 따른다.

로컬 BE는 같은 키를 `.env`의 `RECOMMENDATION_API_KEY`로 설정하고 `RECOMMENDATION_BASE_URL=https://jobdam-api-dev.duckdns.org/recommendation`을 사용한다. Nginx가 `/recommendation/` 접두사를 제거하므로 공개 `/recommendation/health`는 FastAPI의 `/health`로 전달된다. BE의 `/api/health/recommendation`은 BE가 실제로 recommendation을 호출하는 확인 API다.

## 인증서와 자동 갱신

Let’s Encrypt 인증서 하나에 두 도메인을 포함한다. Certbot 5.10.0 이미지를 digest로 고정하며 `scripts/tls-common.sh`에서 관리한다. 인증서·개인키는 `/opt/jobdam/letsencrypt`, HTTP 검증 파일은 `/opt/jobdam/acme/webroot`에 저장하고 Git에서 제외한다. Nginx에는 인증서 디렉터리 전체를 읽기 전용으로 연결해 갱신 후 심볼릭 링크 변경도 보이게 한다.

최초 발급은 EC2에서 `bootstrap-dev-tls.sh <staged-repo-directory>`로 진행한다. 기존 HTTP 설정을 백업하고 ACME webroot를 잠시 연결한 뒤 발급한다. 끝나면 기존 HTTP 설정을 복원하며, 인증서가 준비된 뒤 infra 적용으로 HTTPS를 켠다. 발급 이메일은 등록하지 않았고 만료 대응은 아래 갱신 작업으로 관리한다.

`jobdam-tls-renew.timer`는 하루 두 번 갱신을 확인한다. 최대 1시간의 무작위 지연과 재부팅 시 누락 실행 보완을 설정했다. 갱신 스크립트는 앱·infra와 같은 배포 잠금을 사용한다. 갱신 명령 성공 후 Nginx 설정을 검사하고 reload하며 FE HTTPS 응답을 확인한다. 실패는 systemd 서비스 상태와 journal에 남는다. 별도의 알림 연동은 아직 없다.

아래 명령은 개발자 Windows가 아니라 EC2의 SSM 셸에서 실행한다.

```bash
# 인증기관의 테스트 환경으로 갱신 절차 시험
sudo bash /opt/jobdam/scripts/renew-dev-tls.sh --dry-run

# 다음 실행 시각과 최근 결과 확인
sudo systemctl list-timers jobdam-tls-renew.timer
sudo journalctl -u jobdam-tls-renew.service -n 50 --no-pager
```

## 배포 검증

infra workflow는 Bash 구문·비밀값 실패 처리 테스트 후 적용한다. `verify-edge.py`는 인증서 검증을 켠 HTTPS로 FE 200, HTTP 이동, 키 없음·오답·대문자 변형 거부, 정상 키 200, 알 수 없는 경로·Host·IP 거부를 검사한다. 키는 Python 프로세스 안에서 읽고 헤더로만 전송한다. FE→BE 내부 HTTP와 BE→DB TCP 검사도 유지한다.

앱 배포의 `verify_frontend` 역시 HTTPS와 올바른 서버 이름을 사용한다. `/api/health`는 더미 응답으로 DB 쿼리 성공을 뜻하지 않는다.

## 참고

- [Certbot 인증서 발급·갱신](https://eff-certbot.readthedocs.io/en/stable/using.html)
- [Nginx TLS 설정](https://nginx.org/en/docs/http/ngx_http_ssl_module.html)
- [Nginx map의 대소문자 처리](https://nginx.org/en/docs/http/ngx_http_map_module.html)
