# Media Pick v1 — `pickImage`（原生选图/拍照 + 端侧压缩）

状态：SDK 第一片（issue dyyz1993/Drel#44）。协议版本 `1`，由 `getCapabilities().actions.pickImage.protocol` 暴露；宿主不支持时该字段为 `undefined`，页面必须回退到 `<input type="file" accept="image/*">`，**不要判断 UA**。

## 能力检测

```js
const caps = await BarkBridge.call('getCapabilities')
const pick = caps.data?.actions?.pickImage
// {
//   supported: true,            // 宿主 allowlist 放行
//   declared: true,             // 当前页面所在应用声明了 photoLibrary / camera
//   capability: 'photoLibrary', // 默认来源对应的能力
//   appPermission: 'granted' | 'notDetermined' | 'unavailable',
//   systemPermission: 'granted' | 'denied' | 'notDetermined' | 'restricted' | 'notRequired' | 'unavailable',
//   requiresUserGesture: true,
//   protocol: '1',
//   maxCount: 9,
//   formats: ['jpeg', 'png', 'heic', 'webp'],   // 运行时探测，设备相关
//   maxDimensionChoices: [0, 1280, 1920, 2560]
// }
```

`pickImage` 复用既有能力：`source: 'library'` → `photoLibrary`，`source: 'camera'` → `camera`。manifest 的 `capabilities` 必须包含对应能力，否则直接拒绝（规则同其他受保护能力）。授权流程：先弹 Drel 授权面板；`source: 'library'` 之后**没有系统层**——`photoLibrary` 在系统授权适配器里直接视为已授权（PHPicker 进程外运行，不需要相册权限，宿主也不得向 PhotoKit 请求），`source: 'camera'` 之后还有 iOS 相机权限；撤销与其它能力一致。

## 调用

```js
const result = await BarkBridge.call('pickImage', {
  source: 'library',        // 'camera' | 'library'（默认 library）
  maxCount: 1,              // 相册 1–9；相机固定 1
  quality: 0.8,             // 0–1，有损格式有效（PNG 忽略）
  maxDimension: 1920,       // 最长边像素上限：1280 | 1920 | 2560 | 0(原始)
  format: 'jpeg',           // jpeg | png | heic | webp
  stripLocation: true,      // 移除 GPS / IPTC 位置
  keepExif: false,          // 保留其余 EXIF（方向已烘焙进像素，Orientation 恒为 1）
  reason: '上传头像'         // 可选，授权面板展示
})
```

成功（`resolve({ success: true, data })`，下列字段在 `data` 里）：

```js
{
  taskId: '…',
  files: [{
    id: '<32 hex token>',
    url: 'wbk-blob://<token>/<token>.jpg',   // 用 fetch 取，不要当持久地址
    name: '<token>.jpg', mime: 'image/jpeg', size: 183421,
    width: 1920, height: 1440, bytesOriginal: 3482133,
    expiresAt: 1796300000000                   // 毫秒时间戳
  }]
}
```

用户取消：`data: { taskId, cancelled: true, files: [] }`。

进度事件（`window.BarkBridge.receiveEvent` → CustomEvent `bark_onPickImageProgress`）：`{ taskId, index, total, phase: 'picking' | 'compressing' | 'done' }`。

取消：`await BarkBridge.call('pickImage', { action: 'cancel', taskId: result.data.taskId })` —— 免手势、免授权；返回 `data: { taskId, status: 'cancelled' | 'idle' }`，原任务回调收到 499 `CANCELLED`，临时文件立即清理。

## 错误码

Promise 会 `reject(new Error(name))`，并附带 `error.code` 与 `error.payload`（原始响应）。

| code | error | 触发 |
|---|---|---|
| 400 | INVALID_PARAMS | 参数越界/未知（`fields` 列出字段名） |
| 403 | PERMISSION_DENIED | 用户或系统拒绝 photoLibrary / camera |
| 404 | SOURCE_UNAVAILABLE | `source: 'camera'` 但设备无相机（模拟器） |
| 415 | DECODE_FAILED | ImageIO 无法解码所选图片 |
| 422 | ENCODE_UNSUPPORTED | 设备不能编码请求的 `format` |
| 429 | TOO_MANY | `maxCount` > 9（`limit` 给出上限） |
| 499 | CANCELLED | 页面取消 / 会话结束 / 能力被撤销 |
| 500 | IO_ERROR | 临时文件读写失败 |
| 503 | BLOB_STORE_FULL | 512 MiB 配额用尽（逐出最旧后仍不足） |
| 504 | TIMEOUT | 原图下载（iCloud）超时 |

## 实现要点（宿主侧）

- 相册：`PHPickerConfiguration()`（`.images` / `.current`）不请求照片权限；不得传 `photoLibrary: .shared()`——那会触发 PhotoKit 的 TCC 授权检查，不带 `NSPhotoLibraryUsageDescription` 的宿主（Drel Store 包）会被系统直接杀掉（1.5.2 修复）；宿主侧的系统授权适配器同样不得对 `photoLibrary` 调用 `PHPhotoLibrary.requestAuthorization` / `authorizationStatus`——带提示的授权请求会在用户点「允许一次」后触发同样的 TCC 终止（1.5.3 修复）。`loadFileRepresentation` 的临时文件在回调返回前拷到任务临时目录。
- 降采样：`CGImageSourceCreateThumbnailAtIndex` + `kCGImageSourceThumbnailMaxPixelSize`，48 MP HEIC 只解码到目标尺寸；`kCGImageSourceThumbnailWithTransform` 烘焙方向。
- 编码：`CGImageDestination`，HEIC/WebP 以 `CGImageDestinationCopyTypeIdentifiers()` 运行时探测。
- 回传：`WebBlobStore`（`Library/Caches/WebBridgeKit/blobs/<app-hash>/<task>/<token>.<ext>`，TTL 10 min，总配额 512 MiB）+ `wbk-blob://` scheme handler（1 MiB 分块、支持 `Range`、`Access-Control-Allow-Origin: *`、拒绝主框架导航）。
- 生命周期：HTML 应用会话结束 / 能力撤销 / 用户取消 → 删除任务与会话 blob；取消走与 `audioLevel.stop` 相同的免手势免授权通道。
