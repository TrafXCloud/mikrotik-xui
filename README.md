# mikrotik-xui

ابزاری رایگان برای میکروتیک (RouterOS 7) که خروجی پورت‌های 3x-ui را از جدول‌های روتینگ روتر انتخاب می‌کند.

> ⚠️ در حال توسعه است و هنوز تست کامل نشده. قبل از استفاده از روتر بکاپ بگیرید.

## ایده
- 3x-ui به شکل کانتینر روی خود میکروتیک اجرا می‌شود.
- هر جدول روتینگ (مثلاً تانل آلمان) یک IP روی veth کانتینر دارد.
- همه‌ی inboundهای پنل روی همه‌ی IPها گوش می‌دهند و xray از همان IPی بیرون می‌رود که اتصال به آن رسیده است.
- پس خروجی هر پورت فقط با NAT روی میکروتیک انتخاب می‌شود. برای عوض کردن خروجی یک پورت، فقط یک دستور لازم است.
- ابزار فقط چیزهایی را تغییر می‌دهد که comment آن‌ها با `xui:` شروع می‌شود. تانل‌ها، جدول‌ها و routeهای شما دست نمی‌خورند.

## نصب
در ترمینال میکروتیک:

```
/tool fetch url="https://raw.githubusercontent.com/TrafXCloud/mikrotik-xui/main/xui.rsc" dst-path=xui.rsc
/import file-name=xui.rsc
```

برای اینکه بعد از ری‌استارت روتر هم بماند:

```
/system scheduler add name=xui-load start-time=startup on-event="/import file-name=xui.rsc"
```

## راه‌اندازی روی روتر
اول ببینید چه چیزهایی هست و چه چیزهایی ساخته می‌شود (هیچ چیزی تغییر نمی‌کند):

```
:global xui; $xui install
```

اگر هشداری (`WARN`) نبود، موارد `ADD` را بسازید (بریج، veth، کانتینر 3x-ui، NAT، mangle و filter با comment `xui:`):

```
:global xui; $xui install apply
```

## استفاده
فهرست دستورها:

```
:global xui; $xui help
```

وضعیت جدول‌ها، IPها و پورت‌ها:

```
:global xui; $xui list
```

اضافه کردن یک جدول روتینگ موجود به xui:

```
:global xui; $xui table add to-de
```

فرستادن یک پورت به یک جدول (بعد از آن، inbound همان پورت را در پنل بسازید):

```
:global xui; $xui port add 9001 to-de
```

بردن یک پورت به جدول دیگر:

```
:global xui; $xui port move 9001 to-fi
```
