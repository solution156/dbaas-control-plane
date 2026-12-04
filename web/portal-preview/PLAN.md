# PLAN — Làm chắc luồng tạo PostgreSQL trong Customer Portal

## Baseline và quyết định

- **Preview local đã đạt; runtime vẫn chờ.** `web/portal-preview/` dùng UI Cozystack có chọn lọc; `/portal/` cũ vẫn mặc định. Baseline có build offline, 3 contract test đạt và Chromium loopback fixture đi qua luồng bình thường, project sai `404`, cũng như reload **sau khi đã biết** operation ID. Bằng chứng cũ: `/root/kubeblocks/product/.source-evidence/portal-preview/{build.log,browser.log}`. Không coi đó là kết quả của các task bên dưới.
- `src/main.jsx` (`CreateForm`) giữ `Idempotency-Key` qua `useRef` theo payload; mất khi remount/reload. Thành công có `id`/`instanceId`, dùng hash để mở operation. Nếu server đã nhận `POST` nhưng mất phản hồi, không có UUID operation để theo dõi.
- Hợp đồng đã đối chiếu: `POST /v1/projects/{project}/instances` nhận `{name, offering}` cùng `Idempotency-Key`; `202` có `Operation` và `Location`. `internal/core/store.go` (`Store.Create`) kiểm quyền và dò replay theo **project + issuer + subject + key + loại CREATE** trước quota; trùng key khác fingerprint trả conflict. Key không phải quyền truy cập. **Cùng key với actor khác không chứng minh là replay.** Không có API tra theo idempotency key hoặc list operation cho preview. UI hiện không có nguồn xác thực ổn định để chứng minh cùng actor qua lần đăng nhập khác.
- **Giải pháp đã chọn:** cùng phiên đang mở, chỉ retry bằng thao tác người dùng với **cùng project, payload, key và phiên**. Sau reload/remount/đổi phiên khi chưa nhận `202`: báo kết quả chưa xác định và **không replay hoặc gửi lệnh mới cho yêu cầu chưa đối soát**. Không tự suy actor từ token. Khôi phục tự động operation chưa biết hoặc replay xuyên phiên cần quyết định hợp đồng riêng; không nằm trong kế hoạch này.

## PORTAL-01 — Test mất phản hồi, retry an toàn trong cùng phiên

**Đọc:** `src/main.jsx` (`CreateForm`, `ProjectConsole.create`), `src/api.mjs` (`portalApi.create`), `tests/fixture.mjs`, `tests/browser.mjs`. Cần đối chiếu thì chỉ đọc `Store.Create` và handler `POST /instances`. **Được sửa:** các test và tối thiểu code preview liên quan đến create/error; không refactor toàn Portal.

1. Thêm case fixture theo opt-in: nhận/kiểm request, lưu một operation và payload theo key, **sau đó** ngắt trả lời request đầu (phản hồi mạng mất thật trong fixture, không biến thành từ chối business). Giữ case bình thường và kiểm quyền hiện có.
2. Fixture hiện dùng một `opID` cố định; không được chỉ so ID đó hoặc dùng boolean `created` để kết luận không trùng. Thêm sổ tạo operation cho case mới để phân biệt **tổng POST**, **số operation mới**, và **số replay**. Hai key khác nhau phải đếm thành hai lần tạo trong case kiểm; dữ liệu kiểm chỉ nội bộ fixture, không log key thô/token.
3. Browser sau mất phản hồi hiển thị thông báo kết quả chưa xác định; không tự retry. Người dùng bấm thử lại cùng payload trong cùng project, khi form và auth session vẫn đang mở. Phải có đúng 2 POST, 1 operation mới, 1 replay của key cũ; 202 lần sau đưa về trang theo dõi. Nếu hành vi nào đã đúng, chỉ bổ sung test cho phần đó. Không tự phát sinh key mới để xử lý lỗi mạng, 401, 404 hoặc conflict.
4. Giữ regression `422` lỗi field, quota `409`, project sai `404` và không lộ endpoint cũ. **DONE:** browser loopback đã chứng minh các điểm trên, contract test pass. Xong lượt này mới mở `PORTAL-02`.

## PORTAL-02 — Reload trước khi biết operation ID: nhắc đúng, không tạo lại

**Phụ thuộc:** `PORTAL-01`. **Đọc/sửa:** `src/main.jsx`, `src/api.mjs` hoặc helper nhỏ trong `src/`, `tests/`. Không sửa backend, IdP hay OIDC client chung.

1. Dùng case mất phản hồi của `PORTAL-01`; reload rồi xác thực lại với fixture. Đo không có POST tự phát và màn hình không diễn giải việc thiếu `202` là thất bại chắc chắn hay thành công. Thử cả đổi project trên cùng tab và URL có operation hợp lệ.
2. Nếu cần persist, chỉ dùng dấu hiệu chờ tối thiểu trong `sessionStorage` của tab, phiên bản rõ, gắn đúng UUID project. Ghi **trước** POST hợp lệ. Không lưu key, payload, token, subject, endpoint hay bí mật vào dấu hiệu này. Dữ liệu từ browser chỉ được dùng để **chặn** lặp, không cho qua quyền. Nếu storage lỗi ngay trước khi gửi hoặc marker lỗi/không đọc an toàn, hiển thị vấn đề và không tự gửi. Không âm thầm hết hạn marker rồi tự retry một POST. Trong phiên đang mở, retry dùng key trong bộ nhớ theo `PORTAL-01`.
3. Khi API trả `202` hợp lệ, ghi đường dẫn theo dõi bằng UUID rồi mới bỏ marker; chỉ GET operation sau khi API duyệt project. Đã có `202` thì reload giữ đường dẫn tracking hiện tại. Với kết quả chưa xác định sau reload/đổi phiên, không đưa ra nút gửi lại mù; chỉ hướng dẫn dùng UUID operation đã xác nhận hoặc liên hệ vận hành đối soát. Đừng thêm endpoint liệt kê hay nút xóa marker để bỏ qua kiểm soát. Project khác không bị lộ trạng thái/dữ liệu project trước.
4. **DONE:** browser case mất phản hồi → reload/reauth không tăng số POST, không thể vô tình gửi lại cùng project qua flow cũ; nếu có UUID hợp lệ vẫn GET và theo dõi. Chạy lại suite hiện có (create, 404, 422/409, operation, SQL-not-tested); thêm case 401 vào test khôi phục (không POST khi chưa có phiên hợp lệ).

## PORTAL-03 — Nghiệm thu sandbox thật và quyết định đổi route

**Không được chạy theo prompt này.** Cần Quý phê duyệt sandbox/đích Authentik, Go API, tài khoản test, evidence và rollback trước. Sau đó mới kiểm callback, quyền cross-project, mất phản hồi, vòng đời session và SQL/TLS thật. Việc đổi `/portal/` và xây ứng viên WP5 mới là bước riêng; không lồng chung với sửa preview, không ghi đè archive cũ.

## Lệnh kiểm trên host

Từ `/root/kubeblocks/product/dbaas-control-plane/web/portal-preview/`:

```bash
export PATH="/root/.hermes/tools/node-26.12.1-linux-x64/bin:$PATH"
node --test tests/contract.test.mjs
# Chỉ cần install nếu node_modules chưa có; dùng đúng lock và cache đã kiểm.
pnpm --store-dir /root/.hermes/cache/pnpm/store install --offline --frozen-lockfile --ignore-scripts --trust-lockfile
node node_modules/vite/bin/vite.js build
git diff --check
```

Chạy `tests/browser.mjs` theo [`README.md`](README.md) với fixture HTTPS, CA của profile riêng và dữ liệu tổng hợp. Trên host này Chromium trực tiếp từng thiếu `libnspr4.so`; dùng lệnh dưới đây với image local đã dùng cho baseline. Chạy từ `web/portal-preview/` **sau build**; `T` là đường dẫn tuyệt đối tới thư mục cert test tạo theo README (chứa `root.crt`, `leaf.key`, `leaf.crt`). Không dùng cert site hay chỉnh trust hệ thống.

```bash
N=/root/.hermes/tools/node-26.12.1-linux-x64
C=/root/.hermes/tools/chromium-1208/chrome-linux64
I=sha256:58e56a7904a3b083fc6015b4f8761245f859c656e1c0c5a85dff02fca9f592b3
timeout 65s docker run --rm --pull never --network none --cap-drop ALL \
  --security-opt no-new-privileges --tmpfs /tmp:exec --user 0:0 \
  -e HOME=/tmp/browser-home -e TMPDIR=/tmp \
  --mount "type=bind,src=$N,dst=/opt/node,readonly" \
  --mount "type=bind,src=$C,dst=/opt/chrome,readonly" \
  --mount "type=bind,src=$PWD/tests,dst=/checks,readonly" \
  --mount "type=bind,src=$PWD/dist,dst=/bundle,readonly" \
  --mount "type=bind,src=${T:?Set the test certificate directory},dst=/tls,readonly" \
  --entrypoint /bin/sh "$I" -ec '
    mkdir -p "$HOME/.pki/nssdb"
    certutil -N --empty-password -d "sql:$HOME/.pki/nssdb"
    certutil -A -d "sql:$HOME/.pki/nssdb" -n LocalFixtureCA -t "C,," -i /tls/root.crt
    /opt/node/bin/node /checks/browser.mjs /bundle /tls/leaf.key /tls/leaf.crt /opt/chrome/chrome
  '
```

Không bypass TLS hay fetch image/deps để làm test qua. `git diff --check` không bao phủ file untracked: kiểm `git status --short --untracked-files=all -- .` và giới hạn mọi file mới vào task. Nếu browser bị chặn, báo đúng lỗi, để task `BLOCKED` hoặc `IN PROGRESS`; không dùng fixture/log cũ để gắn PASS.
