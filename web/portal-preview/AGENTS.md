# AGENTS.md — DBaaS Customer Portal

Áp dụng cho `web/portal-preview/`. Dùng shell trên host hiện tại, checkout `/root/kubeblocks/product/dbaas-control-plane`. Không cần link web, clone, tải ZIP, hay chạy lại WP0–WP5.

## Bắt đầu mỗi lượt

1. Đọc [`PLAN.md`](PLAN.md), sau đó đọc `/root/kubeblocks/product/.source-evidence/PORTAL-EXECUTION-STATUS.md`. Status là sổ tay bàn giao; `PLAN.md` là phạm vi và thứ tự đã chốt. Nếu xung đột, không tự mở rộng phạm vi.
2. Chạy `git status --short` ở checkout. Giữ nguyên thay đổi có sẵn, kể cả file untracked; không checkout, reset, stash, stage, commit hay push. Portal preview hiện chưa commit là trạng thái dự kiến. Chỉ đọc file trong danh sách của task. Đọc phần kết quả đầu của `.source-evidence/PORTAL-COZYSTACK-CHECKPOINT.md` nếu cần đối chiếu baseline; không phục dựng từ các mục lịch sử trong file đó.
3. Chọn **một task `READY` đầu tiên** trong status và thực hiện nó. Nếu đang `IN PROGRESS` từ lượt trước, tiếp tục đúng task đó. Nếu không có task chạy được, nêu blocker và dừng. Không tự làm vượt sang mục cần duyệt.

## Phạm vi và bất biến

- Chỉ sửa source/test dưới `web/portal-preview/`; phần backend, OpenAPI và `web/client.mjs` chỉ đọc. Không đổi mặc định `/portal/`, `/admin/`, Authentik, worker, KubeBlocks, GitOps, lockfile, hoặc artifact WP5 cũ. Không thăm dò Talos/Harbor, không deploy/sync/publish. Dùng fixture tổng hợp trên loopback và cache tool/dependency đã có.
- UI chỉ gọi IdP đã cấu hình theo flow PKCE hiện có và DBaaS API cùng origin. Không đưa Kubernetes client hoặc endpoint mới vào browser. API kiểm quyền theo project; không dùng dữ liệu trong URL, bộ nhớ browser, token decode, hoặc danh mục cache làm bằng chứng quyền truy cập. `404` không phân biệt project không có với không được phép và không để lại dữ liệu project cũ.
- Không ghi token, mật khẩu, Secret, credential hoặc endpoint DB vào log hay state khôi phục. Không dùng JWT decode để xác nhận người vừa đăng nhập là cùng actor nhằm cho phép replay. Khôi phục dựa trên UUID operation đã biết phải xin API kiểm quyền lại; reload/reauth không tự gửi `POST`. `operator_ready` không chứng minh SQL sẵn sàng.
- Giữ Cozystack `v1.7.4` / `0e20b46397bdc96c66d0006b545a0c27a54ce438` và attribution hiện có; không kéo lại upstream hoặc thêm thư viện để giải task.

## Cổng bàn giao

Viết hoặc mở rộng test hẹp trước; giữ nguyên những assertion quyền truy cập hiện có. Chạy lệnh kiểm trong `PLAN.md`, phân biệt fixture với live. Nếu đã có đúng hành vi thì thêm regression test, không sửa code chỉ để tạo diff. Không báo PASS cho bài test chưa chạy. Cập nhật **chỉ** dòng/trạng thái liên quan trong `/root/kubeblocks/product/.source-evidence/PORTAL-EXECUTION-STATUS.md`: task ID, file thay đổi, test/câu lệnh và kết quả, blocker, bước tiếp. Mark `DONE` và mở task kế tiếp chỉ khi đủ tiêu chí; nếu không ghi `IN PROGRESS`/`BLOCKED`. Sau đó báo ngắn và dừng để lượt kế tiếp chọn task.
