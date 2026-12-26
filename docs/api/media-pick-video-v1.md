# Media Pick v1 — `pickVideo`（原生选视频 + 端侧导出压缩）

状态：SDK 第一片（issue dyyz1993/Drel#45）。协议版本 `1`，由 `getCapabilities().actions.pickVideo.protocol` 暴露；宿主不支持时该字段为 `undefined`，页面必须回退到 `<input type="file" accept="video/*">`，不要判断 UA。

## 能力检测

```js
const caps = await BarkBridge.call('getCapabilities')
const pick = caps.data?.actions?.pickVideo
// {
//   supported: true,
//   declared: true,
//   capability: 'photoLibrary',
//   appPermission: 'granted' | 'notDetermined' | 'unavailable',
//   systemPermission: 'granted' | 'denied' | 'notDetermined' | 'restricted' | 'notRequired' | 'unavailable',
//   requiresUserGesture: true,
//   protocol: '1',
//   maxCount: 1,
//   formats: ['mp4'],
//   presets: ['highest', 'p1080', 'p720']
// }
```

## 调用

新页面应使用能力查询返回的 `highest`、`p1080` 或 `p720`。解析器也接受旧版接口文档中的 `1080p` 与 `720p`，它们分别对应 `p1080` 和 `p720`。

```js
const result = await BarkBridge.call('pickVideo', {
  source: 'library',
  preset: 'p1080',
  maxFPS: 30,
  trimStart: 0,
  trimDuration: 60,
  format: 'mp4'
})
```

成功返回：

```js
{
  taskId: '…',
  files: [{
    id: '<32 hex token>',
    url: 'wbk-blob://<token>/<token>.mp4',
    name: '<token>.mp4',
    mime: 'video/mp4',
    size: 123456,
    duration: 59.9,
    width: 1920,
    height: 1080,
    fps: 29.97,
    bytesOriginal: 987654321,
    expiresAt: 1796300000000
  }]
}
```

用户取消返回 `data: { taskId, cancelled: true, files: [] }`。

进度事件：

```js
window.addEventListener('bark_onPickVideoProgress', event => {
  const { taskId, phase, progress } = event.detail
})
```

取消：

```js
await BarkBridge.call('pickVideo', { action: 'cancel', taskId: result.data.taskId })
```

## 输出与限制

- 输出固定为 MP4/H.264，音频轨道保留。
- `highest` 使用系统最高质量导出；`1080p` / `720p` 使用对应 AVAssetExport 预设。
- `maxFPS` 通过视频合成限制帧率；`trimStart` / `trimDuration` 控制裁剪。
- 结果复用 `WebBlobStore`：`Library/Caches/WebBridgeKit/blobs/<app-hash>/<task>/<token>.mp4`，TTL 10 分钟，总配额 512 MiB。
- `wbk-blob://` 支持分块、Range 请求和 `fetch`，但拒绝主框架导航。
- 页面应 `fetch(url) → Blob → FormData` 上传，不要把 URL 当持久地址。

## 错误码

| code | error | 触发 |
|---|---|---|
| 400 | INVALID_PARAMS | 参数越界或未知 |
| 403 | PERMISSION_DENIED | 用户或系统拒绝 photoLibrary |
| 404 | SOURCE_UNAVAILABLE | 当前设备不支持该来源 |
| 415 | DECODE_FAILED | AVAsset 无法读取视频轨 |
| 422 | ENCODE_UNSUPPORTED | 当前系统无法导出 MP4 |
| 499 | CANCELLED | 页面取消 / 会话结束 / 能力撤销 |
| 500 | IO_ERROR / EXPORT_FAILED | 文件读写或导出失败 |
| 503 | BLOB_STORE_FULL | 临时空间不足 |
