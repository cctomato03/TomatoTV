# 阶段交付说明（v1.0.0）

对应 `HarmonyOS-NEXT-Development.md` §19.7 的"每阶段交付：实现说明、验证设备/API、未完成项、风险"。

## 1. 本次交付范围

按产品文档的阶段划分，本次交付覆盖 **阶段 1–4 的完整闭环 + 阶段 5 的 AVPlayer 通用格式 + 阶段 7 的工程化/发布**：

| 阶段 | 内容 | 状态 |
|---|---|---|
| 阶段 1 工程骨架 | Stage 工程、`com.cctomato.tv`、四设备类型、`Navigation`、主题 Token、断点布局、首页/设置空壳 | ✅ 完成 |
| 阶段 2 本机与浏览 | Picker + 持久化 URI、FileKinds/FileEntry/LocalFileSystem、来源卡片、浏览列表/网格、排序、面包屑、加载/空/错误、目录历史与滚动恢复 | ✅ 完成 |
| 阶段 3 远程来源 | WebDAV 完整、FTP + 隐式 FTPS、SMB2.1（纯 ArkTS + NTLMv2）、加密凭据、测试连接、编辑/删除、远程缓存与清理 | ✅ 完成（仅显式 FTPS 除外） |
| 阶段 4 预览 | 文本、图片（元数据与作者链接规则）、文件信息/系统打开方式；PDF/DOCX/XLSX/PPTX 应用内离线渲染（pdf.js / docx-preview / SheetJS / pptx-preview） | ✅ 完成 |
| 阶段 5 媒体 | 媒体类型路由分离、AVPlayer 通用格式、视频手势/倍速/音轨字幕菜单、音频播放列表/封面/歌词/后台、M2TS PCR 时长已接入播放器、遥控器按键 | ⚠️ 部分（全格式原生引擎与真正轨道切换受 SDK 限制） |
| 阶段 6 多设备 | 断点布局、大屏分栏、焦点可达、TV 强制布局开关、智慧屏手机扫码填写参数（局域网 HTTP 服务 + Canvas 二维码 + 字段回显） | ✅ 完成 |
| 阶段 7 稳定性与发布 | 生命周期释放、CI 构建、Release 分发、文档 | ✅ 完成 |

## 2. 实现说明要点

### 2.1 工程与外壳

- `pages/Index.ets`：唯一入口页面，`Navigation` + `NavPathStack`，按断点切换 `Stack` / `Split`；
  `@Builder pageMap` 作为路由表，页面均以 `NavDestination` 为根。
- 断点：`<600vp` 单栏、`600–840vp` 三列、`>840vp` 四列分栏、`≥960vp` 或"强制大屏布局"按智慧屏 5 列。
- 视觉 Token 全部在 `resources/base/element/{color,float}.json` 与 `resources/dark/.../color.json`，
  代码里只引用 `$r('app.color.*')` / `$r('app.float.*')`。

### 2.2 数据层

- `FileSystemClient`（list/stat/openStream/readRange/testConnection/close）统一四种来源。
- `FileRepository` 按来源 id 缓存 client，来源保存/删除时 `invalidate`。
- `RemoteCache`：`cacheDir/remote/<sourceId>/<sha256(path)>/{data,meta.json}` + `index.json`，
  支持统计、清理全部、LRU 上限清理、分块下载。
- 密码走 `SecretStore`（Asset Store Kit），配置 JSON 里不落明文；日志经 `Logger.redact` 脱敏。

### 2.3 浏览体验

- 进入目录先清空并显示 `LoadingProgress` + "正在读取目录…"；下拉刷新保留旧内容并显示顶部进度条。
- 目录历史最多 32 层快照（path + entries + 首可见索引 + 面包屑），返回时用 `Scroller.scrollToIndex` 恢复。
- 空目录 / 错误 / 权限不足三种状态分别有独立 UI；错误文案统一走 `FsErrorText`（对应文档 §13）。

### 2.4 媒体

- 按扩展名在进入页面前就确定 `mediaType` 并路由到视频/音频/图片/文本/文档页，不存在"先开通用播放器再切换"。
- 视频：`XComponent(SURFACE)` + `AVPlayer`，4 秒无操作淡出控制栏，左右滑动按比例 seek，倍速 0.5–3x。
- 音频：当前目录音频构成播放列表，切歌立即清空旧标题/封面/歌词；异步元数据与歌词任务用 token 校验，
  旧任务不会覆盖新曲；`AVSession` + `audioPlayback` 后台模式支持锁屏控制。
- M2TS/TS：`MpegTsDuration` 实现 188/192 包检测与 PCR 首尾差值算法，只读头尾（最多 64MB）。

## 3. 验证情况

| 项 | 情况 |
|---|---|
| 编译验证 | ✅ 使用 **OpenHarmony SDK 5.0.0 Release（API 12）** 完整编译通过，产出 `entry-default-unsigned.hap`（约 3.9MB，含离线文档渲染资源） |
| 单元测试 | ✅ 37 项断言（25 逻辑 + 12 SMB/NTLM）与 4 个文档预览页的无头浏览器渲染测试全部通过 |
| 真机 / 模拟器验证 | ❌ 本次开发环境没有 DevEco Studio 与 HarmonyOS 设备，未做真机运行验证 |
| CI 验证 | ✅ GitHub Actions 使用同一套脚本复现编译 |

> 需要注意的是：OpenHarmony SDK 与 HarmonyOS SDK 的 API 集合高度重叠（`@kit.*` 均可用），
> 编译通过说明 ArkTS 语法与 API 使用正确，但**不能替代真机行为验证**。

## 4. 未完成项（按优先级）

1. 显式 FTPS（AUTH TLS / STARTTLS）：SDK 无法在明文连接上升级 TLS。
2. SMB 端到端认证的真机/NAS 验证（本机 Windows 服务端因 NTLM 加固策略无法完成验证）。
3. SMB 3.x（AES-CMAC 签名与加密）与 Kerberos。
4. 远程音视频流式播放的真机验证（本机回环 HTTP 代理已实现，见 DEVIATIONS §6）。
5. 全格式原生播放引擎（FFmpeg + XComponent + AudioRenderer）与真正的音轨/字幕切换。
6. 智慧屏方向键自定义焦点映射的真机走查。
7. ArkTS 单元测试与 UI 测试工程。

## 4.1 v1.2.0 增量

| 项 | 说明 |
|---|---|
| 文档预览 | 新增 `rawfile/viewer/{pdf,docx,sheet}` 离线渲染资源与 `DocumentWebView` 容器；PDF/DOCX/XLSX 应用内预览，字节经 `onInterceptRequest` 注入，无外发请求 |
| M2TS 时长 | `MpegTsDuration` 修正尾窗同步相位对齐与末包边界；`VideoPlayerPage` 在系统时长缺失时回退 PCR 结果 |
| 遥控器 | 视频/音频页 `onKeyEvent`（播放暂停、±10s seek、上下切歌），首页与浏览页 `defaultFocus` |
| 测试 | 新增 `test/unit` + `scripts/test/run-unit.mjs`，24 项断言；CI 增加单元测试 job 并作为 Release 前置 |

## 4.2 v1.3.0 增量

| 项 | 说明 |
|---|---|
| 远程流式播放 | 新增 `MediaStreamServer`（127.0.0.1 只读 HTTP + Range/206/416），视频按需读远程片段，不整文件下载；播放失败自动回退缓存 |
| Range 逻辑 | 抽出 `RangeHeader` 纯逻辑并对齐 `a-b` / `a-` / `-n` / 越界 / 非法头，纳入单元测试 |
| 音频 | 保持缓存播放（体积小、起播稳定），等待真机验证后再切流式 |

## 4.3 v1.4.0 增量

| 项 | 说明 |
|---|---|
| PPTX 预览 | 新增 `rawfile/viewer/pptx`（pptx-preview UMD），`DocPreviewPage` 支持 PPTX；四个预览页均有无头浏览器集成测试 |
| SMB | 新增 `data/smb/`（SmbCrypto / Ntlm / Smb2Codec / Smb2Client），SMB2.1 + NTLMv2 + HMAC-SHA256 签名，接入 FileSystemClient；本机冒烟验证完成 NEGOTIATE |
| FTPS | 隐式 TLS（990）通过 TLSSocket 打通控制与数据通道；显式 AUTH TLS 仍不支持 |
| 测试 | 新增 `test/unit/smb.test.ts`（12 项，含 MS-NLMP 官方 NTLMv2 向量）、`scripts/test/run-viewer.mjs`（四页渲染）、`scripts/test/run-smb-smoke.mjs`（协议冒烟），CI 增加浏览器集成测试步骤 |

## 4.4 v1.4.1 增量（真机反馈修复）

| 问题 | 处理 |
|---|---|
| WebDAV 图片加载不出来 | 根因是"裸沙箱路径交给 `Image()`" + 缓存可能被 0 字节条目污染。改为：缓存文件 → `createPixelMap` 解码 → `Image(pixelMap)`；`RemoteCache.download` 增加完整性校验与失败清理；`readRange` 兼容字符串返回 |
| SMB 提示"服务端返回异常" | 一致性测试抓出三个协议 bug（SESSION_SETUP blob 偏移、READ DataOffset、NTLM 标志），并补了请求超时、枚举防死循环、错误信息带命令+状态码 |
| 已有存储缺少修改入口 | 来源卡片新增显式"编辑"按钮（长按仍出菜单）；移除了长按直接弹删除的旧行为；内置来源不可删除 |
| 测试 | 新增 `npm run test:smb`（SMB2 一致性，自带服务端）与 `npm run test:webdav`（WebDAV 一致性），均进 CI |

## 4.5 v1.5.0 增量（品牌与上架素材）

| 项 | 说明 |
|---|---|
| LOGO | 新设计"Q 版番茄 + 双天线"标志，矢量源 `design/logo/logo.svg` + 24 个尺寸 PNG（32–1024）+ 分层图标 + 商店素材 |
| 鸿蒙分层图标 | 新增 foreground/background 与 `layered_image.json`，`module.json5` 的 ability icon 指向 `$media:layered_image` |
| 智慧屏素材 | 1280×720 / 640×360 / 320×180 横版 banner |
| 上架文档 | `docs/LOGO-AND-STORE-ASSETS.md`：素材清单、AGC 上架检查表、必须在真机截取的截图规格、隐私政策要点 |
| 生成脚本 | `scripts/design/gen_logo.mjs`（零依赖生成 PNG/SVG，含 `--verify` 颜色自检） |

## 4.6 v1.5.1 增量（第二轮真机反馈）

| 问题 | 处理 |
|---|---|
| 目录里图片不显示缩略图，必须点进去才看得到 | 新增 `ThumbnailService`（内存缓存 + LRU + 并发 2），列表行/网格单元进入即异步加载 192px 缩略图 |
| 图片轮播左右切换"图不变"、页码索引不对 | 像素按路径缓存 + 预解码相邻图 + 未命中时显式加载态；Swiper index 只做初始页，之后由 onChange 驱动 |
| SMB `STATUS_INVALID_PARAMETER @SESSION_SETUP` | 第二个 SESSION_SETUP 的 header SessionId 之前发的是 0，改为服务端分配的会话 id（PreviousSessionId 保持 0）；并用本机 Windows 服务端验证：错误从 INVALID_PARAMETER 变为 LOGON_FAILURE（凭据假），证明报文已被接受 |

## 4.7 v1.6.0 增量（第三轮真机反馈）

| 问题 | 处理 |
|---|---|
| 图片查看器进入后一直转圈，滑一下才出图 | 根因是 ForEach 子项不随父组件普通 Map 变化重绘；改为每张图独立 `ImageSlide` 组件（@State PixelMap）+ 共享 `ImageMemoryCache`（LRU + 并发去重） |
| 查看器需要"打开链接"且不要限制 URL | 右下角新增链接按钮：EXIF 链接优先，否则打开图片在来源上的 URL（webdav/ftp/smb scheme），不做白名单，交系统分发；信息弹层里也显示并可打开 |
| 底部指示器多余 | 去掉 Swiper 圆点，只保留"当前 / 总数"数字 |
| SMB `STATUS_INVALID_PARAMETER @CREATE` | 根因：CREATE（56 字节固定体）打开共享根时名字为空、请求体不足 StructureSize 声明的 57 字节；QUERY_INFO 同理（40 < 41）。补齐 padding 后用 Docker 起的真实 Samba 4.12 全流程验证通过 |

## 4.8 v1.7.0 增量（第四轮真机反馈）

| 问题 | 处理 |
|---|---|
| SMB 视频放不出、音频要等很久 | 音频改为与视频一致走 Range 流式；SMB 侧做读句柄复用、512KB 分块、按长度算 CreditCharge、MessageId 序列号前进、STATUS_END_OF_FILE 视为结束；HTTP 代理单次响应上限 8MB。实测真实 Samba 顺序读 64–69 MB/s、seek 15ms/4 次 |
| 图片顺序与列表不一致 | 查看器改用与浏览页相同的 `FileSorter` + 当前排序方式 |
| 图片"链接"应是作者字段里的链接 | 只从 EXIF 的"作者"（空则"版权"）里提取 URL 打开，不再回退到图片自身 URL |
| 存储编辑/删除入口 | 改为列表项**左滑**显示"编辑 / 删除"（`swipeAction`），卡片上不再常驻按钮；内置来源不可删除 |

## 4.9 v1.7.1 增量（第五轮真机反馈）

| 问题 | 处理 |
|---|---|
| 双击/双指缩放后图片跳到上一张 | Swiper 的 `.index()` 之前绑定可变状态，重建时被重新应用；改为 `$$this.index` 双向绑定 |
| 图片链接按钮不显示 | 元数据改从"文件字节"建 ImageSource（路径方式对缓存文件/Picker URI 不可靠），字段扩展为 作者→版权→描述，并输出日志 |
| 视频只有声音没有画面 | Surface 绑定改为用时现取（initialized/prepared 各取一次）+ XComponent 重建时 `reattachSurface()` 重新绑定；prepared 时打印尺寸与绑定状态 |
| 音频没有直接播放 | 音频走流式；流式失败自动回退整文件缓存重播，并打印实际来源 |

## 4.10 v1.8.0 增量（第六轮真机反馈）

| 问题 | 处理 |
|---|---|
| 所有视频都提示"无法解码"但有声音 | AVPlayer 的错误不再一律当致命：已进入 prepared/playing 的错误只记日志；页面仅在"未开始播放且进度为 0"时显示错误遮罩。容器视频轨不支持时表现为"有声无画"而不是整段失败 |
| 视频不要缓存到本地 | 去掉视频的"整文件缓存回退"，全程在线 Range 播放 |
| 图片链接按钮不显示 | 按钮改为**常显**，点击时再判断作者信息是否有链接，没有则提示；点击时会重新读一次元数据 |
| 本地存储没有权限 | 启动时为每个本机来源调用 `fileShare.activatePermission()`（持久化授权在重启后需要重新激活）；权限不足时错误页提供「重新选择目录」入口并说明原因 |

## 4.11 v1.8.1 增量（第七轮真机反馈）

| 问题 | 处理 |
|---|---|
| 远程视频仍然只有声音没有画面 | 根因是 SurfaceId 在设置 url 之前绑定，且 initialized 时被跳过；改为在 initialized 状态下绑定 Surface 后再 prepare，取不到 id 时 100ms 重试，确保起播前完成绑定 |
| 打开视频应自动横屏 | 视频页进入时 `setPreferredOrientation(LANDSCAPE)`，退出恢复 `UNSPECIFIED`；智慧屏/2in1 跳过 |
| 视频与音频应分开处理 | 现有架构已分离：视频 `VideoPlayerPage + VideoEngine`（XComponent Surface），音频 `AudioPlayerPage + AudioEngine`（AVSession 后台），各自独立播放器实例与页面路由 |
| 画面黑屏排查手段 | 新增 `videoSizeChange` 与 `startRenderFrame` 日志，可区分“Surface 未绑定”“取流失败”“视频轨编码不支持” |

## 4.12 v1.8.2 增量（第八轮真机反馈）

| 问题 | 处理 |
|---|---|
| 视频画面比例不对 | AVPlayer 默认 `VIDEO_SCALE_TYPE_FIT` 会拉伸铺满窗口；改为 `VIDEO_SCALE_TYPE_SCALED_ASPECT` 保持原始比例并留黑边。真机截图逐像素验证：16:9 视频在 2760×1256 窗口中左右各 351px 黑边，有效画面 2058×1158 |
| 中间三个按钮点击没反应 | 原因是 `centerBar` 与底部进度条同处 Stack 底部、被后绘制的 `bottomBar` 覆盖；去掉中间悬浮按钮，改为唯一的底部工具栏 |
| 倍速按钮统一到底部工具栏 | 工具栏顺序：进度条 → 时间 → [快退 / 播放暂停 / 快进 / 倍速 / 音轨 / 字幕]，六个按钮统一 78×38，工具栏顶部就是进度条 |
| 需要音轨与内嵌字幕选择 | `VideoEngine` 在 prepared 后读取 `getTrackDescription()`，音轨/字幕菜单显示编码与语言，选择调用 `selectTrack()`、「关闭字幕」调用 `deselectTrack()`，并用 `trackChange` 同步选中态。真机验证 4 条音轨与 2 条内嵌字幕均可切换 |

## 4.13 v1.9.0 增量（第九轮真机反馈）

| 问题 | 处理 |
|---|---|
| 图片重复打开会再次请求 | 退出查看器不再清空像素缓存，缩略图也不再随浏览页销毁清空；像素按 `来源id|路径` LRU 6 张。真机验证重开同一张远程图片，WebDAV 服务端没有收到任何 GET |
| 图片信息不显示 / 读不到作者 URL | 元数据改为从本地缓存文件 fd 建 ImageSource，尺寸 + 四个文本字段逐个读取、逐个 catch（作者/版权/描述/备注）；不再因某个字段缺失导致全部失败。信息面板已显示尺寸、格式、大小、作者与链接 |
| 链接图标不在红圈中间 | 根因是 Button 的 `.align(BottomEnd)` 作用在内容上；改为外层 Stack 定位、按钮内容居中。真机像素校验偏差 0.36px；按钮同时回到右下角 |
| 本地存储读不出文件列表 | Picker 返回 `file://docs/...` URI，而 `fileIo.listFile/stat` 只认沙箱路径；`LocalFileSystem` 统一用 `fileUri.FileUri(uri).path` 转换。真机选择 Download 后成功列出 20 项 |
| 不需要默认内置的应用目录 | 移除 `builtin_local` 的创建，旧版本写入的内置来源在启动时自动删除；本机来源由用户自行选择目录创建 |
| 音频点开要等很久才播放 | 根因一：音频播放句柄 `size=0`，流式代理对 Range 返回 416；已补 `stat` 并把真实大小写入播放列表。根因二：歌词为空被当成流式失败触发整文件回退；新增 `playbackError` 区分播放器错误。真机验证 m4a/FLAC 均直接流式起播，无 416、无回退 |
| 音频播放列表与切歌 | 当前目录全部音频组成播放列表，从点击的那首开始；左右方向键（及上下）和界面左右箭头都切上一首/下一首，自动连播正常 |

## 5. 风险

| 风险 | 影响 | 缓解 |
|---|---|---|
| Picker URI 与 fileIo 的兼容性未真机验证 | 本机目录可能无法列举 | 已提供应用私有目录作为兜底来源；`LocalFileSystem` 内聚了路径处理，便于按真机结果调整 |
| 系统 Symbol 名称在更低 API 版本可能不存在 | 图标缺失 | 图标集中在 `components/Symbols.ets`，替换成本低 |
| 远程媒体需整文件缓存 | 大文件起播慢 | 缓存可复用；后续改 `dataSrc` 流式 |
| OpenHarmony SDK 构建产物的 deviceTypes 为 `default/tablet` | 产物不能直接装到 HarmonyOS NEXT 手机 | 交付说明中明确：安装请用 DevEco + 自己的签名重新构建 |
| SMB 端到端认证未在真实服务端验证 | 首次连接 NAS 可能需要调试（NTLM 加固、共享名、域） | 提供 `npm run test:smb` 冒烟脚本与详细日志；纯 ArkTS 协议栈便于按真机日志修正 |
| V1 状态管理与文档约定的 V2 不一致 | 后续迁移成本 | 已记录迁移方案，模型层与数据层不受影响 |
