import Foundation

extension PersistentManifestLoader {
    /// 缓存命中与下载完成共用同一写入逻辑。每次加载只解析一次存储，
    /// 避免共享加载器长期持有旧的注册项，或同一次加载跨两个存储读写。
    struct CacheWriter {
        private let store: ManifestCacheManaging

        init(store: ManifestCacheManaging = ServiceLocator.manifest) {
            self.store = store
        }

        func record(_ manifest: WebManifest, html: String, cacheID: String) {
            let previous = store.getManifest(for: cacheID) ?? Manifest()
            let now = Date()
            let entry = Manifest(
                resources: manifest.resources,
                version: manifest.version,
                lastUpdated: now,
                appid: manifest.appid,
                name: manifest.name,
                icon: manifest.icon,
                isPinned: previous.isPinned,
                isFavorite: previous.isFavorite,
                lastAccessed: now,
                accessCount: (previous.accessCount ?? 0) + 1
            )
            store.saveManifest(entry, for: cacheID)
            store.saveHTML(html, for: cacheID)
        }
    }
}
