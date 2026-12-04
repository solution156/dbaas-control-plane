# WP0 — Kiến trúc sản phẩm DBaaS: từ Foundation đến dịch vụ đa tenant

**Bản review cho Nguyễn Việt Quý · 03-12-2026 · Chưa phê duyệt triển khai.**

**Kết luận:** giữ API/worker Go và giao dịch cấp phát hiện có. Điểm cần đổi không phải là engine đầu tiên mà là mô hình vòng đời: **một database của khách có một ID ổn định, nhiều operation và lịch sử placement**. Worker được quyền thực thi intent đã duyệt, không được tự chọn chủ sở hữu, nâng quota hay chuyển nơi nhận ghi. Trở ngại gần nhất của dev là bộ sinh/kiểm GitOps còn bắt buộc đầu vào backend ngay cả khi chỉ cần dựng runtime. Chưa có căn cứ để bán một mức cách ly, TLS hay khôi phục cụ thể. [C1–C6, G1–G3, R1, A1]

## 1. Mốc đối chiếu và cách đọc bằng chứng

Đọc trực tiếp hai file dưới `/root/kubeblocks/product/`, không dùng attachment hay bản trên mạng:

- **N** = `DBaaS_Control_Plane_KubeBlocks_13_Muc.md`, mục 1–13: nguồn yêu cầu nghiệp vụ. SHA-256 `6ead80f3559c69943a7707e9d53633c3a60490b8cf9ac8362c841ab2363d4fea`. Ký hiệu **N §x** luôn chỉ mục x của file này.
- **B** = `DBaaS_Product_Blueprint_Hermes.md` v2.0: §3–5 là ranh giới và bất biến; §6–8 là cách giao; §11–12 quy định đầu ra và điểm dừng WP0. SHA-256 `1ad08c0951338a3b8264cd929b9e869fbbadc70ba4d81271b0b797624d6f5968`.

| Checkout local (path tuyệt đối) | Branch | HEAD local | Remote cấu hình, chỉ ghi host |
|---|---|---|---|
| `/root/kubeblocks/product/kubeblocks-runtime` | `review/talos-dev-foundation` | `1bfc94f699dc73697f207206e020aa9e620774ee` | origin, upstream: github.com |
| `/root/kubeblocks/product/kubeblocks-addons` | `review/talos-dev-foundation` | `82692e3115fa4803e380a11ae7dee9c5a8b81fff` | origin, upstream: github.com |
| `/root/kubeblocks/product/dbaas-control-plane` | `review/talos-dev-foundation` | `cf821e5763523f3e9b45444dbdae48e7dde69f5c` | origin: github.com |
| `/root/kubeblocks/product/dbaas-gitops` | `review/talos-dev-foundation` | `01982b8dc5410899024510bf004f1266c5974112` | origin: github.com |

Đủ bốn checkout; cả bốn sạch lúc bắt đầu, không tìm thấy `AGENTS.md` trong các checkout. Backend chỉ có README ở gốc, chưa có convention tài liệu kiến trúc; dùng path dự phòng B §11. **Đã có** = đọc được hành vi hoặc cấu hình ở HEAD local, không đồng nghĩa đã chạy. **Thiếu** = thiếu trong schema/contract/profile đã chỉ tên. **Chưa xác minh** = không có bằng chứng đích trong phạm vi WP0 (bao gồm các ref GitLab nội bộ); không kết luận là tài nguyên không tồn tại. **Đề xuất** = quyết định thiết kế chờ duyệt. Không dùng GitHub thay cho GitLab, không truy cập remote.

**Chỉ mục source.** Mỗi mã dưới đây chỉ `repo/path@SHA`; SHA ngắn ứng với HEAD đầy đủ trong bảng trên. Số dòng là vị trí trong file ở mốc đó.

| Mã | Bằng chứng đã đọc |
|---|---|
| C1 | `dbaas-control-plane/migrations/001_foundation.sql@cf821e57`: 8–47 tenant/project, grants offering, instance và FK; 48–64 operation/index/audit; 66–110 RLS và quyền theo cột. |
| C2 | `dbaas-control-plane/internal/core/store.go@cf821e57`: 42–65 job và context transaction; 77–155 create; 164–229 đọc, claim/lease/fence, ghi kết quả và audit. `dbaas-control-plane/internal/core/store_test.go@cf821e57`: 38–125 quyền hai role, replay, tranh slot cuối, lease cũ. Đọc test, không chạy. |
| C3 | `dbaas-control-plane/api/openapi/v1.yaml@cf821e57`: 5–65, 85–94; `dbaas-control-plane/internal/httpapi/api.go@cf821e57`: 24–91, 130–148. Hai route nghiệp vụ, mã trả về, health probe tách riêng. |
| C4 | `dbaas-control-plane/internal/httpapi/token.go@cf821e57`: 19–48; `dbaas-control-plane/cmd/api/main.go@cf821e57`: 45–49. Hồ sơ access JWT và verifier OIDC. |
| C5 | `dbaas-control-plane/cmd/worker/main.go@cf821e57`: 47–81; `dbaas-control-plane/internal/runtime/kubeblocks/client.go@cf821e57`: 52–140. Claim → Ensure → Record; sở hữu, UID, đối chiếu spec/generation. |
| C6 | `dbaas-control-plane/charts/dbaas-control-plane/templates/workloads.yaml@cf821e57`: 10–59, 96–117, 129–153. Hai Deployment/SA, image chung; Role worker chỉ get/create Cluster trong namespace đã cấp. |
| C7 | `dbaas-control-plane/scripts/talos-dev-register.sql@cf821e57`: 1–14. Đăng ký một offering từ spec truyền vào và cấp cho một project, không phải quy trình publish catalog. |
| C8 | `dbaas-control-plane/.gitlab-ci.yml@cf821e57`: 12–29; `dbaas-control-plane/scripts/build-dev.sh@cf821e57`: 22–25; `dbaas-control-plane/.gitignore@cf821e57`. Khai báo scan/SBOM cho image backend và artifact, không phải hồ sơ scan mọi workload tenant. |
| R1 | `kubeblocks-runtime/deploy/crd-release/kubeblocks_crds.yaml@1bfc94f6` (đếm 28 CRD, SHA-256 local `95dab292d5e9c55547bae1eeddbc7ac66e9e823b36b9026f62860ef0be354885`); `kubeblocks-runtime/deploy/helm/.helmignore@1bfc94f6`: 31–32; `kubeblocks-runtime/deploy/helm/values-talos-dev.yaml@1bfc94f6`: 2–14; `kubeblocks-runtime/docs/talos-dev-upstream.md@1bfc94f6`: 3–8. CRD riêng, chart/operator 1.0.2, không tự cài addon, DataProtection tắt ở dev. |
| A1 | `kubeblocks-addons/addons/postgresql/values-talos-dev.yaml@82692e31`: 3–12; `kubeblocks-addons/addons/postgresql/templates/backuppolicytemplate.yaml@82692e31`; `kubeblocks-addons/addons/postgresql/templates/cmpd.yaml@82692e31`: 301–302, 321–322; `kubeblocks-addons/docs/talos-dev-upstream.md@82692e31`: 5–8. Dev chọn PostgreSQL 17.5.0/Spilo 17.5, không bật backup assets; có container yêu cầu UID 0. |
| A2 | `kubeblocks-addons/addons/postgresql/Chart.yaml@82692e31`, `kubeblocks-addons/addons/postgresql/Chart.lock@82692e31`, `kubeblocks-addons/addons/postgresql/charts/kblib/Chart.yaml@82692e31`. Chart 1.0.2, library 0.1.0; không suy engine dev từ `appVersion`. |
| G1 | `dbaas-gitops/environments/dev/config.example.json@01982b8d`; `dbaas-gitops/scripts/dev.py@01982b8d`: 34–62, 65–125, 128–160. Validate cả backend/IdP, hai AppProject, bốn Application manual-sync, smoke tách ngoài Argo. |
| G2 | `dbaas-gitops/scripts/check-render.py@01982b8d`: 18–64, 99–111; `dbaas-gitops/scripts/check-harbor.py@01982b8d`: 16–19, 39–40; `dbaas-gitops/scripts/check-cluster.sh@01982b8d`: 5–18; `dbaas-gitops/scripts/probe.py@01982b8d`: 15–43. Các bước kiểm còn phụ thuộc backend; probe SQL dùng `prefer`. |
| G3 | `dbaas-gitops/docs/TALOS-DEV.md@01982b8d`: §0–4 (runbook sandbox, không phải biên bản); `dbaas-gitops/docs/RELEASE.md@01982b8d`: 1–7 (checklist chưa thực thi). |
| G4 | `dbaas-gitops/tests/test_dev.py@01982b8d`: 14–34, 50–59; `dbaas-gitops/tests/config.local.json@01982b8d`; `dbaas-gitops/README.md@01982b8d`: 3–5. Fixture có người gọi; hai manifest mẫu cũ không dùng cùng generator. |

## 2. Ai điều khiển database và dữ liệu đi đâu?

**Sơ đồ đích** (B §2, N §1, §4, §6, §11). Mũi tên là lời gọi hoặc dòng dữ liệu, không phải bằng chứng kết nối thật. Lát cắt có source: API → metadata → worker → KubeBlocks [C1–C6]; đường SQL mới có probe [G2].

```mermaid
flowchart TB
  IDP[Authentik riêng] -->|OIDC| UI[Admin Console / Customer Portal]
  UI -->|access token| API[Control Plane: quyền, quota, placement]
  APIclient[API client] --> API
  API -->|xác minh issuer và khóa công khai| IDP
  Catalog[Catalog / Policy Center] -->|revision đã duyệt| API
  Ops[Database Operations] -->|yêu cầu cùng loại operation| API
  API -->|một transaction| Meta[(PostgreSQL metadata độc lập)]
  Meta -->|job đã duyệt và lease| W[Cluster Worker]
  W -->|observation có fence| Meta
  W -->|intent tenant trong namespace được cấp| CR[KubeBlocks Cluster]
  Git[GitLab + Argo CD] -->|CRD / operator / addon / backend| Platform[Nền tảng]
  Platform --> Operator[Operator + addon]
  CR --> Operator
  Operator --> DB[(Database tenant / PVC)]
  App[Ứng dụng khách] -->|SQL qua private endpoint và TLS| DB
  DB -->|backup mã hóa| Vault[(Kho backup ở miền lỗi được duyệt)]
  Vault -->|restore có phê duyệt| NewDB[(Instance mới)]
  DB -->|exporter / log collector| Tele[(Kho telemetry)]
  Tele -->|truy vấn giới hạn tenant| API
```

- **Identity khác quyền sử dụng.** Authentik sở hữu đăng nhập, issuer và vòng đời khóa; DBaaS quyết định membership ở từng scope. Hai UI là hai OIDC client; không giữ client secret trong trình duyệt, không kết nối Kubernetes hay metadata trực tiếp. Metadata và DB của IdP được bootstrap/backup độc lập với dịch vụ DBaaS. [B §2, §5; C1, C4, G3]
- **Quản trị khác SQL.** Argo quản lý nền tảng; worker là writer của spec `Cluster` tenant; operator reconcile workload và báo status. Smoke riêng không phải database khách. Dữ liệu SQL đi thẳng đến endpoint. Mục tiêu khi API/IdP mất là kết nối SQL đang phục vụ không bị cắt chỉ vì sự cố đó; phải thử riêng kết nối đang mở, kết nối mới, quyền hết hạn và giới hạn khi rotate. [B §2; C5–C6, G1–G3]
- **Backup khác metadata.** Operation lưu ai yêu cầu, revision, backup ID, vùng lưu, trạng thái và điểm khôi phục; bytes backup/WAL ở kho bảo vệ, khóa thuộc chủ quản khóa. Restore mặc định sang ID mới, không ghi đè nguồn. Metadata không chứa dữ liệu khách, mật khẩu, raw log hay time series. Không coi `Backup` thành công là restore đã kiểm. [N §4, §6–8, §13; B §2, §5, §8; R1, A1]

## 3. Ma trận quyền ghi cho 10 repo đích

Tên dưới đây là **path logic trong group `dbaas`**, không phải URL/checkout đã kiểm của GitLab. Một repo có thể chỉ là cấu hình; không yêu cầu tạo thêm sáu repo, sáu service hay sáu DB. [B §3]

| Repo đích | Ai đang đảm nhiệm trong 4 checkout | Dữ liệu được ghi và hợp đồng qua biên | Không thuộc quyền |
|---|---|---|---|
| `engine/kubeblocks-operator` | `kubeblocks-runtime` [R1] | Source operator, CRD release, chart, ma trận tương thích. Argo cài; controller ghi status và reconcile Pod/PVC/Service theo CR. | Không quyết định tenant, offering hay quota. |
| `engine/kubeblocks-addons` | `kubeblocks-addons` [A1–A2] | Version/topology, image, library và hook theo engine. Giao định nghĩa component/capability kỹ thuật cho runtime và catalog. | Không cấp quyền bán/dùng offering; có template chưa có nghĩa đã qualify. |
| `platform/control-plane` | `dbaas-control-plane` [C1–C4, C7] | Writer nghiệp vụ: ownership, project entitlement, pin revision, placement, intent, operation, quota và audit; xuất OpenAPI/read model đã lọc. | Không ghi SQL khách, không reconcile Pod, không phát danh tính. |
| `delivery/gitops` | `dbaas-gitops` [G1–G3] | AppProject, Application, cấu hình site không nhạy cảm, pin SHA/digest, inventory và trình tự promote. Chart ở repo chủ. | Không tạo hoặc prune `Cluster` tenant; không dùng manifest rollback để hoàn tác dữ liệu. |
| `platform/offering-catalog` | Một phần ở registration SQL + spec từ smoke [C7, G1]; chưa thấy publisher trong API [C3] | Owner schema và revision nội dung; publish bất biến → CP validate, nhập và cấp quyền theo project. Có thể bắt đầu bằng repo cấu hình review. | Không UPDATE instance đã cấp, không quyết định entitlement. |
| `platform/cluster-worker` | `cmd/worker`, adapter và Deployment riêng **trong backend** [C2, C5–C6] | Nhận job có version/lease; writer spec runtime cho placement đã duyệt; trả UID, generation, mã kết quả qua contract. Hôm nay ghi các cột kết quả trong metadata bằng role worker. | Không sửa IAM/quota, không tự cutover. Chưa cần tách repo vật lý. |
| `platform/policy-center` | Chưa thấy contract policy nghiệp vụ trong schema/API; chart có securityContext/RBAC tĩnh [C1, C3, C6, A1] | Owner rule/revision, inheritance, exception và evaluation/evidence; CP ghi binding tài nguyên đã được phép. Worker thực thi revision đã chốt. | Không tự cấp DB hoặc để policy cấp thấp gỡ mandatory rule. |
| `platform/database-operations` | Một phần là runbook/probe; dev tắt backup [G2–G3, R1, A1] | Owner workflow backup/restore/PITR, upgrade, telemetry và recovery drill. Gọi operation của CP; xuất bằng chứng/kết quả theo instance. | Không mở queue khác; không tự cấp quyền restore/delete. |
| `web/admin-console` | Chưa thấy UI trong bốn checkout xét; hai route backend chưa đủ [C3, C7, G1] | Admin/DBA gọi API để enable offering, duyệt policy, placement/incident và xem audit; chỉ ghi qua quyền phía server. | Không ghi metadata trực tiếp hoặc gọi Kubernetes. |
| `web/customer-portal` | Chưa thấy UI trong bốn checkout xét; có create/get operation [C3] | Khách gọi API theo project: chọn offering, tạo DB, lấy hướng dẫn kết nối, xem sức khỏe/backup, yêu cầu restore. | Không tự quyết quyền hoặc hiển thị topology nội bộ và Secret. |

## 4. Đối chiếu đủ 13 mục yêu cầu với source

Mỗi dòng là một quyết định có thể kiểm. Cột source dẫn tới đúng `repo/path@SHA` ở §1; “thiếu” chỉ áp dụng cho đường sản phẩm đã xét. Các bài nghiệm thu trong bảng **chưa chạy ở WP0**.

| Yêu cầu gốc | Source hiện tại | Khoảng trống | Quyết định/đề xuất | WP | Cách nghiệm thu |
|---|---|---|---|---|---|
| N §1, §2: 8 nhóm logic, trạng thái độc lập | C1–C3, C5: quan sát nằm trên operation | Chưa có read model lifecycle/health lâu dài | Instance làm gốc ownership, không biến thành bảng chứa mọi dữ liệu | 2 | Khi operation đã xong nhưng mất quan sát, API trả stale/unknown và thời điểm đo, không đổi lịch sử thành failed. |
| N §3.1–3.2: Domain, membership và RBAC nhiều cấp | C1, C4: project principal `(issuer, subject)`, `can_provision`; xác thực access JWT | Thiếu Domain, tenant membership, role theo scope | Giữ định danh có issuer; FK/binding theo scope; không suy quyền từ tên/email | 2–3 | Hai issuer trùng subject vẫn khác người; viewer đọc được nhưng không tạo; principal ngoài project thật bị từ chối. |
| N §3.3: quota tenant + project | C1–C2: khóa tenant rồi project, tăng hai bộ đếm cùng transaction | Không có sổ giữ/dùng/trả theo operation và loại tài nguyên; lỗi không rõ không tự trả slot | Khởi đầu `database.count`; allocator duy nhất ở CP, đối soát trước giải phóng | 2 | Hai request khác nhau tranh slot cuối: chỉ một được nhận; replay không tăng quota; lỗi giữa transaction không để lại intent lẻ. |
| N §3.4, §9.4: catalog pin và snapshot | C1, C2, C7, A1–A2: code có hậu tố revision; instance copy engine/version/spec | Không có publish bất biến/compatibility đầy đủ; spec còn là hình dạng runtime | Catalog phát revision có digest + capability đã thử; CP chụp snapshot và grant | 2–3 | Publish v2 không đổi spec/digest v1; project chưa được grant không thể tạo; từ chối capability chưa nghiệm thu. |
| N §4.1–4.3: scheduler, placement và endpoint | C1: cụm/namespace gắn cả project và instance; C2 lấy vị trí trực tiếp từ project; G2 tự dựng hostname cho probe | Thiếu placement history, capacity có độ mới và endpoint product | Tách ID nghiệp vụ khỏi địa chỉ vật lý; lọc capability/region/isolation trước chọn cụm | 2; DR 4 | Có current + target nhưng chỉ một nơi nhận ghi; chuyển placement giữ nguyên instance ID; không chọn capacity quá hạn. |
| N §4.4: lifecycle, step, event và retry | C1–C3, C5: create/claim/record; `UNIQUE(instance_id)` | Chưa lưu nhiều operation/instance, attempt có giới hạn, step/event tổng quát | Thêm operation type, serialize thao tác xung đột; giữ replay create tương thích | 2 | Create rồi update/backup giữ hai ID operation; restart sau POST mất phản hồi không nhân đôi `Cluster`. |
| N §5.1–5.3: NetworkPolicy, Pod Security, inheritance | C1, C3, C6, A1: quyền namespace và securityContext không phải policy engine | Chưa có revision/binding/exception/evaluation nghiệp vụ; UID 0 của addon có thể bị admission từ chối | Rule mandatory không bị scope con nới; exception theo component, có owner và hạn | 1 kiểm admission; 4 enforcement | Client hợp lệ kết nối, namespace khác bị chặn; thử policy audit/warn/enforce, exception hết hạn; không hạ chuẩn cụm để pass. |
| N §6.1: parameter theo engine/version, revision và rollback | C1–C3, A1: spec copy lúc create, không có API cấu hình | Thiếu metadata kiểu/range/restart và lịch sử bind/apply | Bảo tồn applied revision, thay đổi bằng operation có kiểm capability | 2 contract; 4 vận hành | Từ chối tham số sai version; áp revision mới rồi quay revision trước, so trạng thái thực và audit. |
| N §6.2–6.4: metrics/logs/alerts và retention | C1, C3, A1: API/schema chưa có binding và read API telemetry; addon có thành phần metrics | Chưa thấy tenant filter, chính sách retention, vòng đời alert qua API | Telemetry backend giữ dữ liệu thô; CP lọc query theo project; rule revision, fingerprint để nối firing/resolved | 4 | Dữ liệu hai project cùng tên metric/log không lẫn; confirm expiry, alert firing → resolved cùng fingerprint và đúng kênh. |
| N §7.1–7.3: compliance, CVE, exception, remediation | C1, C3, C8: scan/SBOM cho build backend, không có finding theo instance trong API/schema | Thiếu liên kết digest đang chạy → finding → bằng chứng → phê duyệt → reassessment | Policy Center giữ finding/evidence ref; Ops thực hiện remediation qua CP sau kiểm tương thích/backup | 4–5 | Gắn finding với imageID thực, version scanner/DB; hết hạn exception phải đánh giá lại; không tự đóng finding khi upgrade vừa được yêu cầu. |
| N §7.4: audit thành công và thất bại | C1–C2: append `create_requested`, kết thúc `succeeded`/`blocked`; audit bắt buộc operation ID | Request bị từ chối trước tạo operation không đi qua audit này; thiếu correlation, policy revision và retention độc lập | Audit có request ID kể cả khi không có operation; export chỉ đọc/append theo scope, khử bí mật | 2; 4 | Lần tạo được chấp thuận và lần bị deny đều truy dấu được; tenant admin không thể xóa dấu vết. |
| N §8.1–8.4: ERD theo nhóm | C1–C3: có tenancy/catalog/lifecycle tối thiểu; không có các nhóm binding/evaluation/config/telemetry trong migration | Không thể chọn 1:1 từ sơ đồ tổng thể làm ràng buộc vĩnh viễn | Xem ERD rút gọn ở §5; binding có scope và revision, observation/evidence có thời gian riêng | 2–4 | Đổi binding giữ lịch sử và xác định được revision áp lúc xảy ra finding. |
| N §9.1–9.5: FK sở hữu, scope, revision, desired/observed | C1: FK tổ hợp instance→project và operation→instance; C5 so spec/UID | FK hiện kéo theo vị trí; không có observed state độc lập sau create | Giữ FK tenant/project khi tách placement; FK thật cho tài nguyên chính; audit đa loại phải kiểm scope | 2 | DB từ chối ghép tenant A/project B và binding sai chủ; UID khác không bị nhận làm của mình. |
| N §10: index phục vụ truy vấn Portal, operation, finding | C1: unique/index và partial index `worker_queue`; C2 query theo project | Chưa có API danh sách và truy vấn compliance để chọn index/GIN | Thiết kế index theo tenant/project + sort/cursor và đường claim; chỉ thêm nếu có truy vấn đo được | 2, 4 | Với dữ liệu nhiều tenant, xem plan dưới role runtime cho list/claim; phân trang ổn định, lọc trước khi trả hàng, không quét rồi lọc trong UI. |
| N §11: ba lớp isolation | C1–C2, C4, C6: RLS, context trong transaction, role hạn chế; G3 yêu cầu kiểm deny | Chưa chứng minh role thực không bypass RLS, CNI/CSI/Secret isolation hay TLS client | Tách kiểm authz API, DB query và đường workload; không công bố dedicated/shared chỉ dựa namespace | 2–4 | Dùng project tồn tại nhưng không có membership; tái dùng DB connection khác actor; đối chứng client được phép và client bị chặn trên cùng endpoint. |
| N §12: thứ tự migration | `migrations/001_foundation.sql` [C1], đã có người dùng trong runbook [G3] | 10 tên DDL gợi ý không phải lịch sử schema thật; chưa xác minh đã chạy ở site nào | Giữ nguyên 001, migration tiến theo phụ thuộc và điều kiện ở §6 | 2 | Cài DB mới và nâng fixture từ Foundation bảo toàn ID, FK, quyền và audit; có biên bản phục hồi. |
| N §13: instance trung tâm, đa engine, DR | C1–C3, C7, R1, A1, G3: một offering PG dev, backup tắt | Thiếu resource backup/endpoint/policy/telemetry khai thác theo instance; chưa chứng minh DR hay engine thứ hai | Phân kỳ theo capability từng offering; PostgreSQL metadata không ràng buộc engine tenant | 2–5 | Restore marker sang ID mới, source không đổi; mất metadata khôi phục và nhận lại đúng UID, không cấp DB trùng. |

## 5. ERD, state và hợp đồng cần giữ ổn định

**Quan hệ đích** — tên dưới đây là khái niệm, không phải yêu cầu đổi tên bảng Foundation. N §1.1 vẽ 1:1 cho placement; N §4.3/§8.2 cần lịch sử 1:N. B §4 dung hòa: **tối đa một placement đang phục vụ**, không phải tối đa một bản ghi suốt đời.

```text
Domain → Tenant → Project → Instance (ID bền vững)
Principal(issuer, subject) ── membership/role(scope) ──► Tenant / Project
CatalogRevision ─ entitlement(Project) ─► snapshot(Instance)
Instance 1:N Placement → InfraCluster → Region     [0..1 serving, target riêng]
Instance 1:N Operation → Step/Event; Operation 1:N QuotaReservation
Instance → Endpoint / Backup / ConfigBinding / PolicyBinding / TelemetryBinding
Binding → Revision; PolicyBinding → Evaluation → Finding → Evidence / Exception
Finding → Remediation được duyệt → Operation → Reassessment
```

**State machine đề xuất** [N §2.2, §4.2–4.4, §9.5; hiện trạng C1–C5]:

| Trục và writer | Chuyển trạng thái và điều kiện | Dấu hiệu không được đánh đồng |
|---|---|---|
| Intent/lifecycle — CP | accepted → provisioning → active; update/retire phải qua operation được phép. Xóa chỉ hoàn tất sau bằng chứng thu hồi. | Mất quan sát không xóa ownership. |
| Placement — CP | preparing → serving → retired; target chỉ phục vụ sau xác nhận đồng bộ, fence source, chuyển endpoint và audit. Trước cutover có thể bỏ target; sau đó không tự trỏ lại source cũ. | Khi không chắc nơi nào còn ghi: dừng cutover, không mở ghi cả hai nơi. |
| Operation — CP giữ contract, worker trả kết quả | Hiện `pending → provisioning → succeeded/blocked`; đích thêm retry có ngân sách/thời hạn, phân loại lỗi và trạng thái cần người xử lý. Replay không phải operation mới. | `succeeded` v1 là operator hội tụ, không phải bằng chứng SQL hay health lâu dài. |
| Observation — worker/probe | Quan sát có UID, generation, observedGeneration, observedAt; ảnh chụp hết độ mới chuyển stale/unknown. SQL probe có kết quả và timestamp riêng. | Không suy ready từ Argo Synced hoặc từ probe trước cutover. |
| Quota — CP | held khi accept → used khi xác nhận cấp; release một lần sau xác minh không có resource hoặc đã thu hồi; outcome chưa rõ vẫn giữ và đưa đối soát. | Hết TTL/lease không chứng minh resource không tồn tại. |

**Hợp đồng qua biên và phép thử phân xử** (B §4; đây là đề xuất, không sửa OpenAPI):

| Bất biến | Owner / payload tối thiểu | Bài nghiệm thu quyết định |
|---|---|---|
| Identity/tenancy | CP nhận actor từ access token đã verify, resolve scope qua membership; ràng buộc FK `(project_id, tenant_id)` xuyên instance/placement/backup. | Sai issuer/audience/type bị 401; token đúng nhưng project ngoài scope không đọc/tạo được; role DB runtime không sửa quyền. [C1–C4] |
| Instance/placement | CP chọn placement theo capability, region/capacity mới, chính sách và fencing; instance ID không chứa namespace/cluster. | Thử migration có target: trước và sau chuyển endpoint chỉ một đích ghi được; giữ ID và lịch sử. [C1–C2] |
| Offering/config | Catalog/Policy phát revision bất biến; CP sở hữu grant và applied binding. Revision gồm engine/version, topology, giới hạn tài nguyên/storage, tính năng, digest, ma trận addon/cluster, evidence ID. | Sửa nội dung với cùng revision bị từ chối; cùng revision triển khai lại không đổi intent. Không biết capability thì từ chối, không chọn mặc định gần nhất. [C1–C2, C7, A1–A2] |
| Operation/quota | CP giữ idempotency `(project, issuer, subject, operationType, key)` + hash intent chuẩn hóa. Tạo instance/operation/reservation/audit cùng transaction; replay trước kiểm quota. | Cùng key/cùng intent trả ID cũ, khác intent conflict; retry đồng thời và rollback không vượt quota. Tách xung đột thao tác đang chạy khỏi unique vĩnh viễn trên instance. [C1–C3] |
| Execution | CP → worker: `contractVersion, opId, type, instanceId, placementId, scope, intentRevision/digest, capabilities, fence, leaseUntil`; worker → CP: IDs/fence, UID, generation, observedAt, outcome/errorCode. Có thể dùng DB/role hiện tại trước khi tách process contract thành dịch vụ; không mở queue thứ hai. | Worker sai cluster/lease hết hạn không ghi được; GET theo tên ổn định sau timeout, chỉ nhận đúng owner/spec/UID. Retry có backoff và deadline, không tái tạo object đã từng có UID rồi biến mất. [C1–C2, C5–C6] |
| State/read API | CP tách operation khỏi read model instance. Đề xuất bổ sung list/detail instance, offering được cấp, lịch sử operation, backup/restore point; trả region/DC công khai, isolation đã kiểm, revision, mốc quan sát và tình trạng bảo vệ. | Bảo toàn hai route v1; cũ vẫn đọc đúng nghĩa `succeeded`; client mới phân biệt operator-ready, SQL-verified và unknown. Không trả node/namespace nội bộ như định danh khách. [C2–C3, C5] |
| Endpoint/credential | CP cấp descriptor private endpoint/TLS và quyền lấy/rotate credential qua secret manager; tài khoản ứng dụng không phải superuser. Portal chỉ hiện hướng dẫn được phép và dấu vết truy cập. | Đúng hostname/CA kết nối; CA/hostname sai hoặc hạ TLS bị từ chối. User project khác không lấy được credential, credential cũ bị thu hồi sau rotation. Probe SQL hiện dùng `prefer`, **không** qua gate này. [C3, G2–G3] |
| Audit/evidence | CP ghi actor + tenant/project + resource + request/operation + kết quả + policy revision + timestamp. Policy/Ops trả evidence ref có scope/retention. | Ghép request bị deny và operation được duyệt với audit tương ứng; tenant khác không đọc được evidence; không thấy giá trị bí mật hay payload SQL khách trong log/audit. [C1–C3, C8] |

API chỉ nhận khái niệm sản phẩm; không nhận CRD/Helm values tùy ý. Hiện request có `name, offering`, nhưng `Job.Spec` vẫn là JSON mà adapter ánh xạ sang `Cluster`. Đề xuất chuyển intent có kiểu/version ở biên worker, chuẩn hóa quantity trước khi fingerprint; serialize theo adapter nội bộ. Giữ cách so observed spec có tính đến server default thay vì chỉ tin annotation. [C2–C3, C5]

## 6. Kế hoạch migration tiến từ Foundation — không phải DDL

Căn cứ N §9–13, B §4/§8 và C1–C3, C5, C7. Không biết 001 đã chạy tại site nào, nên xử lý như migration đã phát hành. Không rename bảng, reset DB hay đánh lại số migration theo bản gốc.

1. **Chốt baseline trước WP2:** DBA ghi schema/version, số tenant/project/instance/operation/audit, reserved theo scope, worker bindings, quyền thực tế và snapshot có thể restore. Kiểm conflict ownership, UID/placement, spec và key trùng; bản ghi không ánh xạ chắc chắn phải cách ly để owner duyệt, không tự đoán domain/region.
2. **Expand, không cắt đường đọc cũ:** thêm cấu trúc Domain/membership, immutable revision, placement/history, operation type, reservation và observation độc lập. FK thật cho resource; tạo constraint mới ở chế độ tương thích, chưa bỏ FK/unique cũ. Bảo toàn ID và idempotency create của client v1.
3. **Backfill theo lô, lặp lại an toàn:** một placement ban đầu từ tuple cluster/namespace/resource name của từng instance; phân biệt *đã đặt chỗ* với *đang phục vụ*. Chụp từ spec của chính instance, không từ offering đang thay đổi; cùng code mà nội dung khác phải lưu nguồn lịch sử riêng. Gán type create cho operation cũ; giữ UID/fence và audit ID. Reconcile counters với từng instance; không chuyển thành usage hay trả quota chỉ vì op `blocked`.
4. **Chuyển đọc/ghi có kiểm soát:** một transaction ghi tương thích cũ/mới cho create; shadow-read đối chiếu counts, hash snapshot, tổng held+used, tenant FK và duy nhất serving. Version hóa job; chỉ claim loại hỗ trợ. Drain worker cũ/đợi lease hết hạn trước khi bật writer mới. Khi tất cả consumer đọc được type mới, mới bỏ `UNIQUE(instance_id)`, thay bằng khóa replay và kiểm xung đột operation đang chạy; bỏ ràng buộc project phải cố định placement ở đúng bước chuyển tương thích. Không mở operation thứ hai khi binary cũ còn có thể xử lý nhầm thành create.
5. **Validate rồi mới siết/dọn:** DB mới và fixture từ 001 phải cho cùng bất biến; đo index/query plan dưới API/worker role, thử concurrency, retry và rollback transaction. Trước khi ghi loại dữ liệu mới có thể quay app về đường cũ đã kiểm; sau đó ưu tiên forward-fix. Restore metadata trong môi trường cách ly rồi đối soát UID/fence/endpoint/quota với workload còn sống trước mở ghi. Dọn cột cũ ở đợt sau; rollback manifest không khôi phục DB/khóa/WAL.

## 7. Các quyết định đề nghị Quý duyệt

| Quyết định | Phương án đề nghị và hệ quả nếu chưa duyệt |
|---|---|
| **D1 — Danh tính và quyền** | N §3.2 ví dụ IdP khác và subject đơn; B §4–5 chọn Authentik riêng và cặp `(issuer, subject)`, phù hợp Foundation [C1, C4]. Giữ membership trong sản phẩm; chốt scope/actor được publish, provision, restore, upgrade, delete và tách người duyệt khi cần. Dev Authentik trên VM/Compose không phải HA prod. Không chấp nhận ID token thay access token; nếu issuer không phát profile tương thích thì duyệt ADR/token profile và test âm trước WP3. |
| **D2 — Placement và cách ly** | Chọn 1:N lịch sử, tối đa một serving, có fencing và cutover tường minh, thay vì cố định project→cluster suốt đời [N §1.1, §4.3, §8.2; B §4; C1]. Quý/Platform xác định shared hay dedicated, region/failure domain, storage class và policy admission được phép; nếu Spilo không phù hợp thì đổi profile hoặc xin ngoại lệ phạm vi nhỏ có hạn, không nới toàn cụm [A1]. Chưa duyệt thì không hứa mức cách ly. |
| **D3 — Vòng đời và quota** | Duyệt 1:N operation, scope replay có type, held/used/released và quy tắc không trả chỗ khi outcome không chắc. Giữ nguyên 001, dùng migration tiến ở §6 thay vì 10 migration ngay theo gợi ý N §12–13. Rủi ro chính là worker cũ nhận job mới hoặc hai placement cùng ghi; phải qua tương thích/fence trước mở capability. [C1–C2, C5] |
| **D4 — Revision, worker và repo** | Duyệt ma trận §3: catalog/policy publish nội dung bất biến; CP quyết định grant, snapshot và binding; worker thực thi theo version. Giữ worker trong backend đến khi contract ổn; không đổi tên repo tại WP0. Khi di chuyển cần đối chiếu bộ SHA/ref GitLab, validator tên repo [G1], module path (`dbaas-control-plane/go.mod@cf821e57`), CI và trust Argo trước đổi đường deploy. |
| **D5 — Bảo vệ và cam kết bán** | Restore mặc định sang instance mới; chốt ai quản CA/Secret manager/khóa backup và cách phục hồi khóa, nơi lưu, retention, xóa/export, đối tượng duyệt và phạm vi hỗ trợ. Không ấn định RPO/RTO/SLA từ thiết kế: Quý đưa mục tiêu theo offering, DBA đo drill khi mất nguồn và mất metadata trước khi công bố. Duyệt provenance/license/notice và quy trình vá từng bộ artifact trước phân phối. [N §7–9, §13; B §5, §9; R1, A1, G3] |

## 8. Trình tự triển khai và điều kiện dừng

Đây là **gate cho lượt sau**, không phải việc đã chạy. Thứ tự B §8 không trùng số giai đoạn schema N §1/§12: WP1 chứng minh runtime trước khi mở rộng control plane.

| Thứ tự | Bằng chứng mới cần có trước khi qua gate |
|---|---|
| **WP1 — Runtime dev độc lập** | Khắc phục đúng phụ thuộc [G1–G2]: generator, render, Harbor checks và DNS/PVC/SQL probe chạy với cấu hình **không có** backend URL/SHA/image/namespace bắt buộc, issuer hay Secret metadata. Checkout sạch render offline; Talos tin CA Harbor, Argo tin CA GitLab riêng; kiểm actual imageID cả init/helper, DNS, PVC RWO. Một owner CRD → Established → operator Ready → addon Available → smoke riêng có endpoint/Pod Ready và `SELECT 1`. Giữ PG 17.5.0 là một capability thử, không công bố TLS/HA/DR. Dừng nếu sai digest, admission, ownership hoặc SQL. [R1, A1–A2, G1–G3] |
| **WP2 — Foundation sản phẩm** | Nâng fixture 001 và cài DB mới, nghiệm thu các bất biến §5–6: isolation, revision pin, placement ID ổn định, 1:N operation, cạnh tranh quota, stale worker. Nối API với runtime WP1 không dựng lại CRD/operator/addon. [C1–C7] |
| **WP3 — Identity, Admin, Portal** | OIDC thực: discovery/JWKS, CA, chữ ký/issuer/audience/expiry, typ, client_id, jti; kiểm ID token bị từ chối. Admin chỉ enable offering đã publish; khách tạo qua API, replay cùng operation tạo một Cluster; private TLS với app user không-superuser chạy SQL; Portal hiện vùng/mức cách ly, revision, observedAt và “chưa được bảo vệ” khi chưa có backup. [C3–C7, G2–G3] |
| **WP4 — Vận hành và bảo vệ dữ liệu** | Test policy deny thật, config rollback, tenant-filter telemetry và audit; ghi marker → backup → restore ID mới → app đọc lại; mất source/khóa truy xuất qua quy trình recovery; nếu công bố PITR thì kiểm chuỗi WAL và giới hạn thời gian. Mất management/IdP không làm SQL chạy sẵn lệ thuộc vào API; khôi phục metadata và nhận lại đúng workload, không tạo bản sao. Lưu số đo RPO/RTO cùng phạm vi, không thay bằng mục tiêu. [C1, C5, G2–G3, R1, A1] |
| **WP5 — Phát hành** | GitLab nội bộ/charts nguồn pin SHA ở dev, Harbor là nguồn artifact. Chốt chart version trước acceptance; so render Git và OCI cùng release name, values, capabilities, tên component và refs. Staging thử install/upgrade/restore trên đúng bộ CRD/chart/image đã ký, SBOM/scan và khả năng rollback dữ liệu được duyệt. Production promote cùng bytes/digest, không build/package lại. Chỉ mở khách thật rồi xét engine thứ hai/multi-cluster khi support, isolation, license và SLO được duyệt. [B §6, §8–9; R1, A2, C8, G3] |

## 9. Vệ sinh source, kiểm local và bàn giao

| Path | Người dùng/tham chiếu đã kiểm | Đề xuất | Kiểm trước khi thay đổi ở WP khác |
|---|---|---|---|
| `dbaas-gitops/tests/config.local.json` [G4] | `tests/test_dev.py` nạp trong `setUp`; còn được truyền cho các probe generator | **Giữ** fixture, không dọn theo chữ `local` | Rà dữ liệu giả/scope và bảo đảm test offline vẫn tái lập. |
| `kubeblocks-addons/addons/postgresql/charts/kblib/` và `Chart.lock` [A2] | Dependency chart, bản bung đã pin cho repo-server offline | **Giữ** đầu vào render, không tự chạy dependency build thay bytes | So nguồn/checksum và render checkout sạch; so tên/ref Git và package khi nâng release. |
| `dbaas-gitops/argocd/projects/dev.yaml.example` và `environments/dev/control-plane.yaml.example` [G4, G1] | README xác định mẫu Foundation cũ; luồng hiện tại sinh Application từ `scripts/dev.py` | **Giữ làm lịch sử**, không apply song song; chưa đề nghị xóa | Nếu bỏ sau này, kiểm consumer ngoài repo, pin/site runbook và cả hai AppProject/ownership. |
| `dbaas-control-plane/build-evidence/` [C8] | Script sinh scan/SBOM; CI thu artifact; `.gitignore` đã loại, không phải file tracked tại baseline | **Để ở CI/kho release**, không commit output | Kiểm retention, phân quyền, liên kết digest trước promote; không đưa raw secret/log vào artifact. |

**Mức xác minh:** đã đọc hai file host, kiểm `git rev-parse HEAD`, `git branch --show-current`, `git ls-files`, `git status --short -uall`, phân biệt file ignored bằng `git ls-files --others --ignored --exclude-standard`; đọc schema, API, worker, chart, generator và runbook tại các mốc trên. Không chạy migration, test, render, pipeline, cluster probe hay gọi API live. Không có kết quả nghiệm thu Talos, GitLab/Runner, Harbor, Argo, Authentik, CNI/CSI, SQL/TLS, DR hoặc release đích trong WP0. Bằng chứng môi trường sau này phải ghi site/phạm vi, SHA/digest, thời điểm và kết quả đã lọc, không chỉ trạng thái xanh của Argo.

**Điểm dừng:** tài liệu này là đầu ra duy nhất; không thay schema, OpenAPI, code, test hay deploy. **Bước tiếp theo duy nhất được đề nghị:** Quý duyệt D1–D5 (có thể để các cam kết production ở trạng thái chưa chốt); chỉ sau chỉ định riêng mới mở WP1 với gate runtime độc lập ở trên.
