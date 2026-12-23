# 番茄TV LOGO 与上架素材

> 品牌名：**番茄TV** ｜ Bundle Name：`com.cctomato.tv` ｜ 版本：1.9.0（1000900）

## 1. 图标设计说明

**造型**：一颗 Q 版西红柿 —— 圆润饱满的番茄果身（暖红渐变 + 左上高光 + 柔和投影）、
绿色五瓣花萼与果蒂，头顶伸出两根带金色小圆球的天线，周围点缀少量暖色星芒。

**设计意图**

- 只用「水果 + 天线」两个元素表达品牌：番茄对应「番茄」，天线对应「TV / 信号 / 播放」。
- 刻意**不加眼睛、嘴巴、手脚、腮红**等拟人元素，靠胖乎乎的轮廓、圆角、暖色渐变与柔光表现「萌」。
- 统一深暖棕描边（`#4B2D22`）+ 扁平高光，缩到 32–48px 仍能读出「红色圆果 + 绿色顶叶 + 两根天线」。
- 品牌色与应用内主题一致：番茄红 `#E54835`；背景暖米白渐变 `#FFFCF8 → #FBE4DE`。
- 无文字、无渐变透明边缘，满足应用市场图标（不透明、无自带圆角）要求。

**几何与留白**

| 项目 | 说明 |
|---|---|
| 基准画布 | 1024×1024 |
| 主体占比 | 约 74%（含天线与投影），四角留白 ≥ 8% |
| 分层图标前景 | 内容缩至画布 74%，落在系统安全区内 |
| 描边 | 30px（1024 基准），小尺寸不糊 |
| 圆角 | 不预置圆角，桌面/商店由系统遮罩裁切 |

**矢量源**：`design/logo/logo.svg`（1024 viewBox），与 PNG 使用同一套几何/配色，
可直接改色或放进设计工具二次编辑。

## 2. 已生成素材

全部位于 `design/logo/` 与 `design/store/`，由脚本生成：

```bash
node scripts/design/gen_logo.mjs                 # 生成全部图标 / 分层 / banner / 启动图 / 商店素材
powershell -ExecutionPolicy Bypass -File scripts/design/brand_banners.ps1   # 给 banner 叠「番茄TV」字标
node scripts/design/gen_logo.mjs --verify        # 生成并做颜色/轮廓自检
```

### 2.1 应用图标（不透明、无圆角，平台自行裁切）

已生成 24 个尺寸，覆盖手机 / 平板 / PC / 智慧屏 / 商店各档位：

| 尺寸 | 主要用途 |
|---|---|
| `logo_1024.png` | AppGallery 应用图标主文件 / 应用级 `app_icon` |
| `logo_512.png` | 商店高清图标、官网/宣传 |
| `logo_384.png` | 2in1 / 平板高密度 |
| `logo_256.png` | 通用高清 |
| `logo_216.png` | 鸿蒙标准启动图标（已接入 `entry` 资源） |
| `logo_192.png` | xxxhdpi |
| `logo_180.png` / `logo_167.png` / `logo_152.png` | 手机桌面常见档位 |
| `logo_144.png` / `logo_128.png` / `logo_120.png` | xxhdpi / xhdpi |
| `logo_108.png` / `logo_96.png` / `logo_88.png` / `logo_80.png` | 中尺寸 |
| `logo_72.png` / `logo_66.png` / `logo_64.png` / `logo_60.png` / `logo_58.png` | 小尺寸 |
| `logo_48.png` / `logo_36.png` / `logo_32.png` | 列表、通知、搜索结果 |

圆形图标（透明圆角，供需要圆形图标的渠道/宣传位）：
`logo_{1024,512,216,192,144,96,72,48}_round.png`。

### 2.2 鸿蒙分层图标

| 文件 | 说明 |
|---|---|
| `layered/foreground_1024.png` | 前景层（透明底，内容 74% 安全区）→ 已同步 `entry/.../media/icon_foreground.png` |
| `layered/background_1024.png` | 背景层（暖米白渐变）→ 已同步 `entry/.../media/icon_background.png` |
| `layered/foreground_512.png` / `background_512.png` | 中尺寸备份 |
| `layered/foreground_216.png` / `background_216.png` | 小尺寸备份 |

工程内 `entry/src/main/resources/base/media/layered_image.json` 已把前景/背景组合为
`$media:layered_image`，`module.json5` 的 `abilities[0].icon` 指向它；`AppScope/app.json5`
的应用图标为 `app_icon.png`（1024）。

### 2.3 智慧屏 / 商店 banner

| 文件 | 尺寸 | 用途 |
|---|---|---|
| `banner_tv_1920x1080.png` | 1920×1080 | 智慧屏详情页 / 大屏推荐位 |
| `banner_tv_1280x720.png` | 1280×720 | 商店详情页顶部 |
| `banner_tv_640x360.png` | 640×360 | 中尺寸 banner |
| `banner_tv_320x180.png` | 320×180 | TV 端推荐位标准尺寸 |
| `*_plain.png` | 同上 | 无字标版本（由平台自己叠加应用名时使用） |

### 2.4 启动图 / 宣传图

| 文件 | 尺寸 |
|---|---|
| `splash_1024.png` / `splash_216.png` | 1024² / 216² |
| `splash_1080x1920.png` | 1080×1920（竖屏启动/宣传，已接入增强启动页：`resources/{base,phone,tablet}/media/splash_start.png`） |
| `splash_1920x1080.png` | 1920×1080（横屏/大屏，已接入增强启动页：`resources/{tv,2in1}/media/splash_start.png`） |
| `design/store/promo_01_library_1024x500.png` ~ `promo_05_tv_1024x500.png` | 1024×500 商店宣传图 5 张（配图取自真机截图，文案见 `scripts/design/promo/promo_spec.json`） |

> 启动页：`entry/src/main/module.json5` 的 `startWindow: "$profile:start_window"` 启用增强启动页，
> 配置文件为 `entry/src/main/resources/base/profile/start_window.json`（背景图 `$media:splash_start`，`Cover` 填充），
> 按设备类型在 `resources/{base,phone,tablet,tv,2in1}/media/splash_start.png` 分别提供竖屏/横屏图。

### 2.5 应用市场上传目录 `design/store/`

| 文件 | 说明 |
|---|---|
| `icon_1024.png` / `icon_512.png` / `icon_216.png` / `icon_192.png` | 应用图标候选（推荐上传 216 或 1024） |
| `icon_512_round.png` | 圆形图标 |
| `banner_tv_1920x1080.png` / `_1280x720` / `_640x360` / `_320x180` | 智慧屏 banner |
| `promo_01_library` / `promo_02_storage` / `promo_03_iptv` / `promo_04_stream` / `promo_05_tv` `_1024x500.png` | 5 张宣传图（媒体库 / 存储库 / IPTV / 流媒体 / 大屏） |
| `splash_1080x1920.png` / `splash_1920x1080.png` | 启动/展示图 |

## 3. 上架华为应用市场素材清单

> 具体字段与尺寸以 AGC 后台当前表单为准；下列为本仓库已备/待补的完整清单。

### 3.1 已备好（可直接上传）

- [x] 应用名称：番茄TV
- [x] 应用图标 1024×1024 / 216×216（不透明、无圆角）
- [x] 手机 / 平板 / PC / 智慧屏各密度图标（32 → 1024）
- [x] 鸿蒙分层图标（前景 + 背景 + `layered_image.json`）
- [x] 智慧屏 banner（320×180 / 640×360 / 1280×720 / 1920×1080，带/不带字标）
- [x] 启动图、宣传图（`design/store/`）
- [x] 应用简介、详细描述、关键词、更新说明（见 [`STORE-LISTING.md`](./STORE-LISTING.md)）
- [x] 隐私政策全文（[`PRIVACY-POLICY.md`](./PRIVACY-POLICY.md) 与可托管的 [`privacy-policy.html`](./privacy-policy.html)）
- [x] 权限使用说明、数据安全说明、年龄分级建议、审核测试说明（见 `STORE-LISTING.md`）
- [x] 开源许可说明（[`THIRD-PARTY-NOTICES.md`](./THIRD-PARTY-NOTICES.md)）

### 3.2 需要在真机/模拟器上截取

应用截图必须来自真实运行界面（无设备时无法代生成）。建议每个设备类型 3–5 张：

| 设备类型 | 建议分辨率 | 建议页面 |
|---|---|---|
| 手机 | 1080×1920 / 1080×2340（同组同比例） | 首页来源列表、目录浏览网格、图片查看、视频播放、设置 |
| 平板 / 折叠屏 | 2560×1600 或 1600×2560 | 分栏浏览、3–4 列网格、音频播放页 |
| PC / 2in1 | 1920×1080 及以上 | 左侧来源栏 + 右侧内容、右键菜单、窗口缩放 |
| 智慧屏 | 1920×1080（16:9） | 大卡片首页、焦点态、全屏播放 |

截图要求：浅色模式统一、隐藏系统导航杂物、不出现私人路径/账号/服务器地址。

已截取（`design/screenshots/`，模拟器真机截图）：

| 文件 | 设备 | 内容 |
|---|---|---|
| `phone_check5.png` | 手机 1280×2832 | 存储库首页（WebDAV 来源卡片） |
| `phone_browse3.png` | 手机 | 目录浏览（双列缩略图网格） |
| `phone_check2.png` | 手机 | IPTV 频道宫格 + 分类列表 |
| `phone_stream3.png` | 手机 | 流媒体地址输入 + 协议标签 |
| `phone_settings.png` / `phone_preview2.png` | 手机 | 设置页 / 文档预览 |
| `tv_home2.png` | 智慧屏 3840×2160 | 大屏侧边导航 + SMB 来源卡片（含方向键提示） |
| `phone_splash.png` / `tv_splash.jpeg` | 手机 / 智慧屏 | 冷启动增强启动页（番茄 logo 启动图） |

### 3.3 仍需在 AGC 后台补充

- [ ] 隐私政策公网 URL（把 `privacy-policy.html` 部署到可公开访问的 HTTPS 页面）
- [ ] 软件著作权证书 / ICP 备案（中国大陆上架按后台提示）
- [ ] 企业/开发者实名认证与收款/合同信息（账号侧）
- [ ] 应用截图（见 3.2）
- [ ] 宣传视频（可选）

## 4. 重新生成 / 替换图标

```bash
node scripts/design/gen_logo.mjs --verify
powershell -ExecutionPolicy Bypass -File scripts/design/brand_banners.ps1
```

改配色：编辑 `scripts/design/gen_logo.mjs` 顶部 `C` 配色对象；
改造型：编辑 `G` / `LEAVES` / `ANTENNAS` 几何常量。
生成后脚本会自动同步以下文件：

1. `AppScope/resources/base/media/app_icon.png` ← `logo_1024.png`
2. `entry/src/main/resources/base/media/app_icon.png` ← `logo_216.png`
3. `entry/src/main/resources/base/media/icon_foreground.png` / `icon_background.png` ← `layered/*`
