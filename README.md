# vmproxmox

Script cho Proxmox VE. Danh mục: https://kickchuot.github.io/vmproxmox/

## Thêm một script vào trang

1. Đặt script trong repo, ví dụ `vm/ten-script.sh`.
2. Tạo `catalog/ten-script.json`. Tên file thành địa chỉ trang. Lấy `catalog/xpenology-vm.json` làm mẫu.
3. Push lên `main`. GitHub Actions tự dựng lại trang; file thiếu thông tin sẽ báo lỗi và trang cũ được giữ nguyên.

| Trường | Bắt buộc | Nội dung |
|---|---|---|
| `name`, `summary` | có | Tên và mô tả một câu |
| `type` | có | `vm`, `ct`, `addon`, `tool` |
| `category` | có | Một mục trong `categories` của `site/config.json` |
| `script` | có | Đường dẫn file `.sh`. Lệnh chạy được tạo từ đây |
| `added` | có | Ngày thêm, `YYYY-MM-DD`. Ngày cập nhật lấy từ git |
| `tested` | có | `true` khi đã chạy trên máy Proxmox thật; `false` sẽ hiện cảnh báo |
| `description`, `warnings`, `requirements`, `steps`, `keywords` | không | Danh sách chuỗi |
| `specs` | không | Cấu hình mặc định, dạng `"Mục": "Giá trị"` |
| `links` | không | Danh sách `{ "label", "url" }` |

## Xem thử trên máy

Cần Node.js 22, không phải cài gói nào.

```bash
node site/build.mjs
```

Rồi mở `_site/index.html`.

## Đổi ngôn ngữ

Dịch `site/strings/vi.json` thành `site/strings/en.json`, rồi đổi `lang` trong `site/config.json`. Chuỗi trong `catalog/` có thể viết theo ngôn ngữ: `{ "vi": "...", "en": "..." }`.
