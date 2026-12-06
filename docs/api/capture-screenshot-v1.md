# Capture Screenshot v1 — `captureScreenshot`（截取当前网页或整个手机屏幕 + 宿主标注 + 端侧压缩）

状态：SDK 协议版本 `1`，由 `getCapabilities().actions.captureScreenshot.protocol` 暴露。宿主未放行时该字段为 `undefined`，页面必须回退到自己的方案（例如让用户手动截图），**不要**靠 UA 判断。

用途：页面里「截图反馈」这类入口——用户点一下，拿到一张图，可先标注（马赛克、画笔、框选、文字，支持双指缩放）再交给页面上传。截图、标注、压缩都在原生侧完成，页面只拿到一个短期文件地址。

`scope` 决定截什么（1.5.10 起）：

| scope | 内容 | 权限 |
|---|---|---|
| `screen`（推荐用于反馈） | Drel 应用当前完整界面（所有窗口，原生分辨率渲染） | 首次可能触发系统的 Screen Recording 授权；拒绝或不可用时自动回退为应用窗口截图 |
| `page`（默认，行为与 1.5.9 及之前一致） | 仅调用页面的 WebView 内容 | 无系统权限门 |

`"screen"` 不包含系统状态栏（状态栏由系统绘制，不属于任何 App 窗口）；要连状态栏一起截，请走系统截图。

## 能力检测

```js
const caps = await BarkBridge.call('getCapabilities')
const capture = caps.data?.actions?.captureScreenshot
// {
//   supported: true,            // 宿主 allowlist 放行
//   declared: true,             // 应用 manifest 声明了 fileExport
//   capability: 'fileExport',   // 复用「导出文件」授权，不涉及任何 iOS 系统权限
//   appPermission: 'granted' | 'notDetermined' | 'unavailable',
//   systemPermission: 'granted',  // 没有系统权限门，恒为 granted
//   requiresUserGesture: true,
//   protocol: '1',
//   formats: ['webp', 'jpeg', 'png'],   // webp 仅在宿主接入 WebP 编码器时出现
//   maxDimensionChoices: [0, 1280, 1920, 2560],
//   defaultFormat: 'webp',
//   annotates: true
// }
```

## 调用

```js
const result = await BarkBridge.call('captureScreenshot', {
  scope: 'screen',         // 'screen' = 整个手机屏幕（1.5.10 起，推荐反馈用）；'page' = 仅当前网页（默认）
  edit: true,              // 默认 true：截图后进宿主的标注界面；false 直接返回
  format: 'webp',          // 'webp'（默认）| 'jpeg' | 'png'
  quality: 1.0,            // 0–1。webp/png 的 1.0 = 无损；png 只接受 1.0
  maxDimension: 0,         // 最长边像素上限：1280 | 1920 | 2560 | 0（原始像素，默认）
  reason: '截图反馈界面问题'  // 可选，授权面板展示
})
```

必须在用户点击等手势之后调用；没有手势会被拒绝（403 `PERMISSION_DENIED`，面板不会出现）。

成功（`resolve({ success: true, data })`）：

```js
{
  id: '<32 hex token>',
  url: 'wbk-blob://<token>/<token>.webp',   // 用 fetch 取，10 分钟后过期
  name: 'screenshot.webp', mime: 'image/webp', size: 71000,
  width: 1179, height: 2556,
  format: 'webp', lossless: true,
  expiresAt: 1796300000000                  // 毫秒时间戳
}
```

用户在标注界面取消：`data: { status: 'cancelled' }`（Promise 仍 resolve）。

图片**不会**以 base64 内联在响应里；`fetch(result.data.url)` 得到 `Blob`，再按页面上传普通图片的方式处理即可。

### 格式与默认值

| format | 无损 | 典型体积（iPhone 13 UI 截图，1179×2556） | 说明 |
|---|---|---|---|
| `webp`（默认） | `quality: 1.0` 时逐像素无损 | 约 71 KB | iOS 系统编码器不能写 WebP，由 SDK 自带的 libwebp 编码；UI 截图大面积纯色，无损比有损更小 |
| `jpeg` | 否 | 约 170–310 KB（q85） | 接收端不支持 WebP 时的兜底 |
| `png` | 是 | 约 250–310 KB | 原始像素，体积最大 |

`heic` 不提供：主流聊天上传端不接受，且没有比 WebP 更小的理由。

### 内存

- `page`：截图由 WebKit 在网页进程渲染（`WKWebView.takeSnapshot`），主线程不参与；只截网页内容，不含原生导航栏和键盘。
- `screen`：主线程把活动场景的所有可见窗口画进一张原生分辨率的图；系统状态栏不在内。
- 截图按可视区的**点**尺寸向 WebKit 请求（`snapshotWidth` 的单位是点），由 WebKit 按屏幕倍率出原生像素：3× 设备上 393×600pt 的面板得到 1179×1800。1.5.8 及之前把点尺寸又乘了一次倍率再交给 WebKit，返回的是 9 倍面积（3537×5400，约 1900 万像素）。
- `maxDimension` 是像素上限：设置后按比例换算成点再去截图，返回的最长边像素不超过它；不会先截全尺寸再缩。
- 编码时同一时刻只有一份 RGBA 缓冲（`宽×高×4` 字节），编码完成后立即释放，只保留压缩后的 `Data`。
- 标注界面拿到的是降采样后的图，不需要处理全分辨率。

## 错误码

| code | error | 触发 |
|---|---|---|
| 400 | INVALID_PARAMS | 参数越界/未知（`fields` 列出字段名，例如 `format: 'heic'`） |
| 403 | PERMISSION_DENIED | 用户拒绝、能力被撤销，或调用时没有用户手势 |
| 404 | SOURCE_UNAVAILABLE | 当前没有可截图的网页视图（尺寸为 0） |
| 415 | DECODE_FAILED | 截图失败或图片无法读取 |
| 422 | ENCODE_UNSUPPORTED | 请求 `webp` 但宿主没有接入 WebP 编码器（`format` 给出格式名） |
| 500 | IO_ERROR | 临时文件读写失败 |
| 503 | BLOB_STORE_FULL | 512 MiB 配额用尽 |

## 宿主侧实现要点

- 能力归类：`captureScreenshot` → `fileExport`，走和其他受保护能力完全相同的授权链（品牌面板 → 账本 → 可撤销）。它**不是**「声明即用」的动作：即便 manifest 声明了 `fileExport`，第一次使用仍会弹授权面板。
- 宿主通过 `WebBridgeHostCapabilityPolicy.nativeActionAllowlist` 放行 `captureScreenshot`。
- 标注编辑器由宿主提供：`(handler as? WebCaptureHandler)?.annotationEditor = { image, finish in … }`。`finish(nil)` 表示用户取消。不设置时 `edit` 参数被忽略，直接返回截图。
- WebP 编码：Podfile 里 `pod 'WebBridgeKit/Capture'` 且 `pod 'libwebp', '~> 1.6', :modular_headers => true`（libwebp 没有 module map，Swift 需要 module）。不接入时 `formats` 只有 `jpeg`、`png`。包体增量实测（arm64 真机、Release、dead-strip）：只链接编码器 +347 KB，压缩下载约 +144 KB；解码走系统 ImageIO，不额外链接 libwebp 的解码器。
