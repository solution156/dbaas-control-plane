# DBaaS Control Plane

Nền tảng phát triển backend, **chưa phải release production**. Hai tiến trình Go dùng PostgreSQL metadata; API nhận yêu cầu theo project, worker gọi KubeBlocks. Frontend dùng [OpenAPI](api/openapi/v1.yaml). Argo CD triển khai nền tảng, không reconcile instance tenant do worker tạo.

## Phần đã có

- `POST /v1/projects/{project}/instances` nhận `name`, `offering` (mã phiên bản gói hoặc mã offering legacy) và `Idempotency-Key`. `GET /v1/projects/{project}/operations/{id}` đọc kết quả. API xác minh access token và kiểm tra quyền theo project. Cấu hình Authentik dùng issuer và client riêng cho Portal và Admin.
- Migration [`001_foundation.sql`](migrations/001_foundation.sql) có composite FK, RLS, quyền DB API/worker tách riêng, quota số instance theo tenant và project, enqueue + audit trong một transaction. Worker bị giới hạn bởi binding DB theo `session_user` và phân quyền Kubernetes theo namespace. Một project có một đích được gán trước; đây chưa phải scheduler động.
- Worker chỉ `GET`/`CREATE` Cluster tại tên ổn định, bảo vệ `DoNotTerminate`, giữ chỗ nếu chưa rõ kết quả. Kết quả `succeeded` là operator đã thấy generation hiện hành và báo Running, **không phải** SQL/Redis đã kết nối, chứng nhận engine hay health liên tục. `blocked` hiện cần điều tra thủ công và không tự xóa. Riêng lượt CREATE đầu tiên, khi Worker xác nhận chưa ghi tài nguyên (`no_write`), reservation được giải phóng và quota được hoàn; các trường hợp còn nghi ngờ ghi giữ nguyên reservation.

## Kiểm tra từ source

Dùng Go 1.26 và Docker có sẵn một image PostgreSQL 17 theo digest. Script chỉ chạy một container test trên loopback và dọn container của nó.

```bash
export POSTGRES_TEST_IMAGE='<approved-postgresql-17-image>@sha256:<digest>'
bash scripts/test-postgres.sh
go vet ./...
```

Kiểm thử dùng hai DB role thật; fixture cung cấp hai offering thử nghiệm với engine khác nhau, không phải catalog cài được trên cụm. Kiểm PostgreSQL có cạnh tranh quota, idempotency, cách ly và worker mất lease. Kiểm HTTP/KubeBlocks dùng máy chủ thử nghiệm, không phải cụm sản phẩm.

## Nhập revision từ Catalog

Trước khi áp dụng migration [005](migrations/005_catalog_revisions.sql), DBA
tạo login riêng `dbaas_catalog_importer`, không cho login này sở hữu schema
hay thừa hưởng role API/worker. Build `go build ./cmd/catalog-import` và chạy
`catalog-import revision.json` với `DBAAS_DSN_FILE` của login đó. Dùng TLS
`verify-full` cho kết nối metadata. Lệnh đọc `revision.json.sha256` bên
cạnh manifest và gửi nguyên bytes đến PostgreSQL. Nhập lại cùng bytes thành
công; cùng mã revision với nội dung khác sẽ bị từ chối.
Nếu import đồng thời trong transaction isolation `REPEATABLE READ` gặp lỗi
`concurrent catalog import`, hủy transaction cũ và thử lại bằng transaction
mới; không xem lỗi cần retry là bằng chứng revision đã bị đổi nội dung.

Lệnh import chỉ ghi revision kỹ thuật vào `dbaas.catalog_revisions`.

### Nâng cấp offering legacy

Migration [006](migrations/006_commercial_packages.sql) giữ các offering đã
tồn tại dưới dạng legacy, cùng revision và grant theo project hiện có. Khi
bootstrap một offering legacy đã được duyệt trên schema trước 006, áp dụng 005,
nhập revision Catalog, rồi để schema owner tạo offering với đúng mã và digest
trước khi áp dụng 006. Dừng các tiến trình API DB-01 đang ghi trước khi áp
dụng 006. Trên schema sau 006,
`PUT /v1/projects/{project}/offerings/{code}` chỉ cấp quyền cho offering
legacy đang bật. Các offering được chèn trực tiếp sau 006 mặc định là
`technical` và không đủ điều kiện cấp quyền qua đường này.

### Công bố gói sau migration 006

1. DBA cấu hình `dbaas.sales_clients` cho issuer/client của Portal và Admin,
   cấp quyền công bố trong `dbaas.package_publishers` và quyền duyệt theo
   project trong `dbaas.registration_reviewers`.
2. Admin có quyền công bố gọi `PUT /v1/admin/package-versions/{code}` với
   `profile.code` và `profile.digest` của revision đã nhập, `terms` và
   `instanceLimit` đã duyệt. Chỉ gửi `price` khi đã có giá, tiền tệ và đơn vị
   được duyệt. Nếu revision đã gắn với một offering legacy, dùng revision
   Catalog mới đã được duyệt cho gói thương mại.
3. Thành viên Portal có quyền cấp phát trong project gọi
   `PUT /v1/projects/{project}/package-versions/{code}/registration`.
   Admin có quyền duyệt project gọi
   `PUT /v1/admin/projects/{project}/registrations/{id}/decision` với
   `{"decision":"approve"}` hoặc `{"decision":"reject"}`.
4. Sau khi được duyệt, thành viên Portal gọi
   `POST /v1/projects/{project}/instances` với `offering` là mã phiên bản
   gói và gửi `Idempotency-Key`. Create kiểm tra entitlement và hạn mức
   trước khi ghi instance và job. Worker claim nhận digest và spec của
   revision đã gắn với phiên bản gói.

### API đọc theo vai trò

Áp dụng [migration 007](migrations/007_scoped_reads.sql),
[migration 008](migrations/008_operation_enqueue_order.sql) và
[migration 009](migrations/009_connection_proofs.sql) cho ứng viên kiểm thử local.
Migration 008 giữ thứ tự hiển thị theo timestamp và ID cho các operation đã lưu. Các placement có nhiều operation trước 008 sẽ hiển thị
runtime `unknown` và tạm thời giữ lại connection descriptor đã có. Một lần
reconcile hợp lệ được enqueue sau 008 cần hoàn thành với đúng UID và quan sát
mới để khôi phục readiness. Migration không tự enqueue reconcile. Một operation
lịch sử duy nhất giữ trạng thái quan sát của nó. Migration 009 giữ descriptor
cũ cho kiểm tra restore. API trả `409` cho người có quyền đọc khi chưa có bằng
chứng SQL/TLS còn hạn, binding hiện hành hoặc quan sát đúng UID và generation.
Xem [quy trình kiểm thử connection proof](docs/connection-proof.md) và điều
kiện owner cần đáp ứng trước khi chuyển đổi môi trường thật.

API trả `503 unavailable` nếu không tải được bộ khóa cần xác minh chữ ký JWT
hoặc nếu endpoint introspection báo lỗi dịch vụ, từ chối resource credential,
hay giới hạn tần suất. Client có thể thử lại sau và giữ phiên đăng nhập hiện tại.

Khi dùng Helm, đặt `api.cursorSecret` thành tên của Secret có sẵn trong namespace
của release. Secret cần key `cursor-key` chứa 32 byte ngẫu nhiên mã hóa base64url
không có padding. Chart mount file chỉ đọc cho API và trỏ `DBAAS_CURSOR_KEY_FILE`
đến file đó. Với manifest riêng, thiết lập biến này cho tiến trình API. Nếu thiếu
khóa hoặc sai định dạng, các API đọc mới trả `503 unavailable`.

Dùng cùng khóa cho mọi replica. API đọc khóa lúc khởi động. Khi thay nội dung
Secret cùng tên, chủ động rollout restart API Deployment để mọi replica đọc khóa
mới. Khi đổi tên Secret trong `api.cursorSecret`, cập nhật release để rollout pod
template mới. Trong lúc hai khóa cùng tồn tại giữa các replica, cursor có thể bị
từ chối. Sau khi rollout xong, client bắt đầu lại từ trang đầu. Bộ đóng gói phát
hành dùng manifest riêng cần cung cấp cấu hình mount và biến môi trường tương ứng.

## Build và triển khai dev

```bash
docker build --build-arg GO_IMAGE='<approved-go-builder-image>@sha256:<digest>' \
  -f build/Dockerfile -t dbaas-control-plane:dev .
```

Builder phải có CA bundle và truy cập Go module mirror/checksum theo chính sách môi trường; dùng build profile đã duyệt nếu air-gap. Image chứa `/api` và `/worker`, chạy UID/GID 65532. Chart tại `charts/dbaas-control-plane` dùng một image theo digest và ServiceAccount riêng cho hai tiến trình.

Trước khi render chart, tạo metadata PostgreSQL riêng và hai login role `dbaas_api` / `dbaas_worker` không phải owner; chạy migration bằng schema owner đã cấp quyền, rồi cấu hình tenant, project và worker binding bằng quy trình DBA. Dùng quy trình công bố gói ở trên cho các gói mới. `tests/fixtures/seed.sql` **không** dùng để cài môi trường thật. Dùng TLS `verify-full` và CA phù hợp cho metadata DB. Tạo Secret riêng của API và worker (key `dsn`, có thể kèm `ca.crt` và DSN `sslrootcert=/run/db/ca.crt`); API cần TLS Secret (`tls.crt`, `tls.key`), URL discovery và audience. Tạo namespace workload trước, kiểm baseline network/admission, cấp CA và Secret pull registry khi cần. Không commit giá trị Secret. Chart worker hiện dùng API server của cụm triển khai chart; chưa có đường đa cụm.

Cấu hình Argo dev ở repo `dbaas-gitops`, đọc chart Git theo commit; không bật staging/production cho bản này. Runtime, addon và image nội bộ phải được nghiệm thu riêng.

## Chưa được bàn giao

Quota tài nguyên, placement động, cleanup/delete/retry có quản trị, backup/restore và upgrade, policy center, observability, compliance/remediation và operational SLO. Chưa có thử nghiệm Kubernetes thật, Harbor/scan/sign hay release OCI. DB migration hiện áp dụng một lần có kiểm soát; không chạy khi từng replica khởi động. Portal/Admin do đội frontend phát triển riêng.
