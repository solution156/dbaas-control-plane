# Preview Customer Portal — PostgreSQL

Source độc lập tại `web/portal-preview/`, không đổi `/portal/` hoặc `/admin/`. UI dùng adapter cùng origin với đúng các route `/v1/projects/{project}/…` trong OpenAPI hiện tại. Không có truy vấn Kubernetes, API list-project, hay API secret mới. URL fragment chỉ giữ UUID project/operation; reload cần đăng nhập lại, rồi tải lại trạng thái. Không ghi token vào storage, log hoặc URL. `operator_ready` là báo cáo của operator; SQL vẫn chưa kiểm.

## Build từ cache

Dùng Node `26.12.1`, pnpm `12.15.0`, và cache/mirror nội bộ đã duyệt chứa đúng các package trong `pnpm-lock.yaml`. Lock giữ integrity của dependency closure; không tải từ npm public. Với môi trường cô lập không có metadata npm, chỉ dùng `--trust-lockfile` với lock đã review; lệnh vẫn chạy offline, giữ integrity và tắt lifecycle scripts. Đây không thay cho supply-chain review hoặc quét CVE của bản phát hành.

```bash
cd /root/kubeblocks/product/dbaas-control-plane/web/portal-preview
export PATH="/root/.hermes/tools/node-26.12.1-linux-x64/bin:$PATH"
pnpm --store-dir /root/.hermes/cache/pnpm/store install --offline --frozen-lockfile --ignore-scripts --trust-lockfile
node --test tests/contract.test.mjs
node node_modules/vite/bin/vite.js build
```

Output: `dist/`, không chứa site `config.json`, fixture hay secret. Xem `public/ATTRIBUTION.md` và `public/LICENSE-Cozystack.txt`; khi phân phối phải giữ cả hai.

## Chạy với fixture HTTPS trên loopback (không cần Authentik thật)

Nếu nhận file ZIP preview, giải nén và vào thư mục chứa `dist/`; không cần cài npm hoặc build lại. Script tạo CA/cert **chỉ dùng cho preview** ngoài repo. Nhập `root.crt` ở đường dẫn script in ra vào **profile browser thử nghiệm riêng**, không thay trust hệ thống và không bỏ xác minh TLS:

```bash
bash preview-local.sh 8443
```

Nếu cần chạy browser suite tự động, có thể tạo fixture certificate thủ công như sau:

```bash
T=$(mktemp -d); chmod 700 "$T"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=DBaaS preview local CA' -keyout "$T/root.key" -out "$T/root.crt"
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=127.0.0.1' -keyout "$T/leaf.key" -out "$T/leaf.csr"
printf '%s\n' 'subjectAltName=IP:127.0.0.1' 'extendedKeyUsage=serverAuth' > "$T/leaf.ext"
openssl x509 -req -days 2 -in "$T/leaf.csr" -CA "$T/root.crt" -CAkey "$T/root.key" -CAcreateserial -extfile "$T/leaf.ext" -out "$T/leaf.crt"
node "$PWD/tests/fixture.mjs" "$PWD/dist" "$T/leaf.key" "$T/leaf.crt" 8443
```

Mở `https://127.0.0.1:8443/portal-preview/` trên cùng máy. Fixture tự cấp phiên tổng hợp, không nhập credential thật. UUID được phép: `11111111-1111-4111-8111-111111111111`; UUID bị từ chối: `aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa`. Dùng `metrics-db` để thử happy path, `offering-disabled` để thử lỗi ở field offering, `quota-db` để thử quota. Chạy browser test tự động với Chromium đã tin CA của fixture: `node tests/browser.mjs "$PWD/dist" "$T/leaf.key" "$T/leaf.crt" "$CHROMIUM"`. Suite khởi động fixture riêng và kiểm request qua CDP. Không dùng fixture server ngoài loopback.

## Ranh giới thử site và đóng gói

Artifact UI nói chuyện với DBaaS API hiện có. Khi có phê duyệt thử live, dùng HTTPS và cùng-origin reverse proxy `/v1/`, điền bản site của `config.example.json` cạnh `index.html` dưới tên `config.json`. Callback phải trùng chính xác URI đã được đăng ký ở Authentik; không đổi config Authentik ở đây. Với URL preview khác callback đang dùng, chỉ thử bằng fixture cho tới khi có cấu hình hợp lệ. Cấu hình CSP chỉ cho asset nội bộ và đúng origin IdP trong `connect-src`, đặt `Referrer-Policy: no-referrer`, không log hoặc cache bearer, authorization code hay response connection. Không in dữ liệu broker hoặc credentials ra console.

Rollback local: không có thay đổi mặc định; tiếp tục dùng `/portal/` cũ. Archive WP5 cũ không chứa UI này. Khi duyệt chuyển route, mở rộng packager để chứa **đầu ra build `dist/` và attribution** (không gồm `node_modules`, fixture hay site config), tạo BOM/ứng viên mới và kiểm lại trên staging; không sửa archive hoặc tái dùng chữ ký cũ.
