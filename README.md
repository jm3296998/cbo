# اتصال سرور (پورت 3000) به دامنه از طریق Cloudflare Tunnel

بر اساس پروژه `n8n-main` (که `3x-ui` و `nginx` را روی پورت ثابت `3000` اجرا می‌کند)، این فایل‌ها ساخته شده‌اند:

- `setup-cf-tunnel.sh` — اسکریپت مستقل اتصال به Cloudflare Tunnel (قابل اجرا روی سرور لینوکسی یا داخل کانتینر)
- `Dockerfile` — نسخه به‌روزشده `n8n-main/Dockerfile` همراه با `jq`، `cloudflared` و اسکریپت تونل
- `start.sh` — نسخه به‌روزشده `n8n-main/start.sh` با قابلیت راه‌اندازی خودکار تونل از طریق متغیرهای محیطی
- `nginx.conf.template` — همان تنظیمات مسیرهای پورت `3000` (`/managepanel/`، `/sub/`، `/`، `/in1` تا `/in9`)

## روش ۱: اجرا روی سرور یا داخل کانتینر (حالت تعاملی)

فایل `setup-cf-tunnel.sh` را داخل سرور کپی کنید و اجرا کنید:

```bash
chmod +x setup-cf-tunnel.sh
sudo bash setup-cf-tunnel.sh
```

اسکریپت از شما می‌پرسد:
1. روش احراز هویت:
   - **API Token** (پیشنهادی — دسترسی‌های لازم: `Account -> Cloudflare Tunnel -> Edit`، `Zone -> DNS -> Edit`، `Zone -> Zone -> Read`)
   - **Global API Key + Email**
2. دامنه یا ساب‌دامنه (مثلاً `panel.example.com`)
3. نام تونل (اختیاری — به‌صورت خودکار ساخته می‌شود)

پس از اجرا:
- `cloudflared` را در صورت نیاز نصب می‌کند
- تونل را می‌سازد (یا اگر با همان نام وجود داشته باشد دوباره استفاده می‌کند)
- مسیر Ingress را روی `http://127.0.0.1:3000` تنظیم می‌کند
- رکورد `CNAME` پروکسی‌شده به سمت `<TUNNEL_ID>.cfargotunnel.com` می‌سازد یا آپدیت می‌کند
- توکن تونل را با مجوز `600` در `/etc/cloudflared/tunnel.token` ذخیره می‌کند (API Key / API Token روی دیسک ذخیره نمی‌شود)
- `cloudflared` را به‌صورت سرویس (`systemd` / `openrc`) یا در پس‌زمینه (داخل Docker) اجرا می‌کند

## روش ۲: اجرا با متغیرهای محیطی (بدون سؤال)

### با API Token (پیشنهادی)
```bash
CF_API_TOKEN="YOUR_TOKEN" \
CF_HOSTNAME="panel.example.com" \
LOCAL_PORT=3000 \
bash setup-cf-tunnel.sh --non-interactive
```

### با Global API Key + Email
```bash
CF_API_KEY="YOUR_GLOBAL_API_KEY" \
CF_EMAIL="you@example.com" \
CF_HOSTNAME="panel.example.com" \
LOCAL_PORT=3000 \
bash setup-cf-tunnel.sh --non-interactive
```

اگر توکن دسترسی خواندن Account ID را نداشت، `CF_ACCOUNT_ID` را هم پاس دهید. همچنین در شبکه‌های محدود می‌توانید `CF_PROTOCOL=http2` تنظیم کنید.

## روش ۳: اجرای مستقیم با Docker

```bash
docker build -t xui-cf-tunnel .
docker run -d --name xui-tunnel --restart unless-stopped \
  -e CF_API_TOKEN="YOUR_TOKEN" \
  -e CF_HOSTNAME="panel.example.com" \
  -e CF_PROTOCOL="auto" \
  xui-cf-tunnel
```

یا اگر از قبل `CF_TUNNEL_TOKEN` دارید:
```bash
docker run -d --name xui-tunnel --restart unless-stopped \
  -e CF_TUNNEL_TOKEN="YOUR_TUNNEL_TOKEN" \
  xui-cf-tunnel
```

## آدرس‌های خروجی پس از اتصال

- پنل مدیریت: `https://<YOUR_DOMAIN>/managepanel/`
- لینک سابسکریپشن: `https://<YOUR_DOMAIN>/sub/`
- اینباندها: `https://<YOUR_DOMAIN>/` و `/in1` تا `/in9`
