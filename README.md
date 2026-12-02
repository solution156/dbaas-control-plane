# DBaaS Control Plane

Nền tảng phát triển backend, **chưa phải release production**. Hai tiến trình Go dùng PostgreSQL metadata; API nhận yêu cầu theo project, worker gọi KubeBlocks. Frontend dùng [OpenAPI](api/openapi/v1.yaml). Argo CD triển khai nền tảng, không reconcile instance tenant do worker tạo.

## Phần đã có

- `POST /v1/projects/{project}/instances` nhận `name`, `offering` (`name@revision`) và `Idempotency-Key`. `GET /v1/projects/{project}/operations/{id}` đọc kết quả. Identity dùng issuer/subject đã xác minh, phân quyền theo membership. API nhận JWT access token kiểu `at+jwt` (RS256, audience riêng), không dùng ID token. Chưa tích hợp với IdP cụ thể.
- Migration [`001_foundation.sql`](migrations/001_foundation.sql) có composite FK, RLS, quyền DB API/worker tách riêng, quota số instance theo tenant và project, enqueue + audit trong một transaction. Worker bị giới hạn bởi binding DB theo `session_user` và phân quyền Kubernetes theo namespace. Một project có một đích được gán trước; đây chưa phải scheduler động.
- Worker chỉ `GET`/`CREATE` Cluster tại tên ổn định, bảo vệ `DoNotTerminate`, giữ chỗ nếu chưa rõ kết quả. Kết quả `succeeded` là operator đã thấy generation hiện hành và báo Running, **không phải** SQL/Redis đã kết nối, chứng nhận engine hay health liên tục. `blocked` hiện cần điều tra thủ công; không tự xóa hay hoàn quota.

## Kiểm tra từ source

Dùng Go 1.26 và Docker có sẵn một image PostgreSQL 17 theo digest. Script chỉ chạy một container test trên loopback và dọn container của nó.

```bash
export POSTGRES_TEST_IMAGE='<approved-postgresql-17-image>@sha256:<digest>'
bash scripts/test-postgres.sh
go vet ./...
```

Kiểm thử dùng hai DB role thật; fixture cung cấp hai offering thử nghiệm với engine khác nhau, không phải catalog cài được trên cụm. Kiểm PostgreSQL có cạnh tranh quota, idempotency, cách ly và worker mất lease. Kiểm HTTP/KubeBlocks dùng máy chủ thử nghiệm, không phải cụm sản phẩm.

## Build và triển khai dev

```bash
docker build --build-arg GO_IMAGE='<approved-go-builder-image>@sha256:<digest>' \
  -f build/Dockerfile -t dbaas-control-plane:dev .
```

Builder phải có CA bundle và truy cập Go module mirror/checksum theo chính sách môi trường; dùng build profile đã duyệt nếu air-gap. Image chứa `/api` và `/worker`, chạy UID/GID 65532. Chart tại `charts/dbaas-control-plane` dùng một image theo digest và ServiceAccount riêng cho hai tiến trình.

Trước khi render chart, tạo metadata PostgreSQL riêng và hai login role `dbaas_api` / `dbaas_worker` không phải owner; chạy migration bằng schema owner đã cấp quyền, rồi nhập tenant, project, worker binding và offering đã review bằng quy trình DBA. `tests/fixtures/seed.sql` **không** dùng để cài môi trường thật. Dùng TLS `verify-full` và CA phù hợp cho metadata DB. Tạo Secret riêng của API và worker (key `dsn`, có thể kèm `ca.crt` và DSN `sslrootcert=/run/db/ca.crt`); API cần TLS Secret (`tls.crt`, `tls.key`), URL discovery và audience. Tạo namespace workload trước, kiểm baseline network/admission, cấp CA và Secret pull registry khi cần. Không commit giá trị Secret. Chart worker hiện dùng API server của cụm triển khai chart; chưa có đường đa cụm.

Cấu hình Argo dev ở repo `dbaas-gitops`, đọc chart Git theo commit; không bật staging/production cho bản này. Runtime, addon và image nội bộ phải được nghiệm thu riêng.

## Chưa được bàn giao

Catalog/instance read APIs, quota tài nguyên, placement động, cleanup/delete/retry có quản trị, backup/restore và upgrade, policy center, observability, compliance/remediation và operational SLO. Chưa có thử nghiệm Kubernetes thật, Harbor/scan/sign hay release OCI. DB migration hiện áp dụng một lần có kiểm soát; không chạy khi từng replica khởi động. Portal/Admin do đội frontend phát triển riêng.
