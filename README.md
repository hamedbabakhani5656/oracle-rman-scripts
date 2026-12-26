# Oracle RMAN Backup & Restore Scripts

دو اسکریپت Bash برای بکاپ Level 0 و Restore دیتابیس Oracle با RMAN.

| فایل | کاربرد |
|------|--------|
| `rman_backup_l0.sh` | بکاپ Level 0 همراه archivelog، controlfile و SPFILE |
| `auto_restore.sh` | Restore و Recovery مرحله‌به‌مرحله (Level 0 و Level 1) |

## ⚠️ هشدار

- `auto_restore.sh` دیتابیس با همان SID را خاموش می‌کند و روی آن بازنویسی می‌کند.
- `rman_backup_l0.sh` بکاپ‌های Obsolete را طبق Retention Policy پاک می‌کند.
- اول روی سرور آزمایشی اجرا کنید. مسئولیت استفاده با خود شماست.

## وضعیت تست

نسخه‌ی اولیه روی Oracle Database 19.31 و RHEL 8.10 با حدود ۳ ترابایت دیتا موفق بوده است. بهبودهای بعدی هنوز تست نشده‌اند.

## اجرا

با کاربر `oracle` و پروفایل اوراکل:

```bash
chmod +x rman_backup_l0.sh auto_restore.sh
./rman_backup_l0.sh
./auto_restore.sh
```

پیش از اجرای بکاپ، مسیرهای `BACKUP_BASE` و `.bash_profile` را با محیط خودتان تطبیق دهید. دیتابیس باید در حالت ARCHIVELOG باشد.
