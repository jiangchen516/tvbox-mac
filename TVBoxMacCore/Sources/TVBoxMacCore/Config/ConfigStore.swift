// ConfigStore.swift — 用户导入配置列表的持久化
import Foundation

/// 持久化目录可注入，便于测试（默认 App Support/TVBoxMac/）
public actor ConfigStore {
    private let fileURL: URL

    public init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TVBoxMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("configs.json")
    }

    public struct StoredEntry: Codable, Sendable, Identifiable {
        public var loaded: LoadedConfig
        public var addedAt: Date
        public var enabledAt: Date?   // 最近一次从停用变成启用；空的是加这个字段之前就启用的，算最早
        public var id: String { loaded.id }
        public init(loaded: LoadedConfig, addedAt: Date = .now, enabledAt: Date? = nil) {
            self.loaded = loaded
            self.addedAt = addedAt
            self.enabledAt = enabledAt
        }
    }

    public func load() -> [StoredEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([StoredEntry].self, from: data)) ?? []
    }

    public func save(_ entries: [StoredEntry]) throws {
        let data = try JSONEncoder().encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    @discardableResult
    public func add(_ loaded: LoadedConfig) throws -> [StoredEntry] {
        var entries = load()
        // 同 id 覆盖
        let old = entries.first { $0.id == loaded.id && $0.loaded.enabled }
        entries.removeAll { $0.id == loaded.id }
        entries.append(StoredEntry(loaded: loaded, enabledAt: old == nil ? .now : old?.enabledAt))
        try save(entries)
        return entries
    }

    /// 刷新完成后只替换内容。刷新要几秒，期间用户可能已经删掉或停用它：删掉的不写回，启用状态以当前为准。
    /// - Returns: 配置是否还在
    public func updateContent(of loaded: LoadedConfig, to config: TVBoxConfig) throws -> Bool {
        var entries = load()
        guard let i = entries.firstIndex(where: { $0.id == loaded.id }) else { return false }
        entries[i].loaded.config = config
        try save(entries)
        return true
    }

    @discardableResult
    public func remove(id: String) throws -> [StoredEntry] {
        var entries = load()
        entries.removeAll { $0.id == id }
        try save(entries)
        return entries
    }

    @discardableResult
    public func setEnabled(id: String, enabled: Bool) throws -> [StoredEntry] {
        var entries = load()
        if let i = entries.firstIndex(where: { $0.id == id }) {
            if enabled, !entries[i].loaded.enabled { entries[i].enabledAt = .now }
            entries[i].loaded.enabled = enabled
        }
        try save(entries)
        return entries
    }

    /// 不同配置里的源常用同一个 key。同时启用时，后启用的那份加上后缀，否则分类、缓存、历史、收藏和
    /// 安卓里的实例都会串到一起。先启用的保持原样，已有的历史才对得上
    public static func separatingDuplicates(_ entries: [StoredEntry]) -> [StoredEntry] {
        var result = entries
        var used = Set<String>()
        let order = entries.indices.filter { entries[$0].loaded.enabled }.sorted {
            (entries[$0].enabledAt ?? .distantPast, $0) < (entries[$1].enabledAt ?? .distantPast, $1)
        }
        for i in order {
            let mark = "@" + stableHash(entries[i].id).prefix(8)
            for j in entries[i].loaded.config.sites.indices {
                let id = entries[i].loaded.config.sites[j].id
                var suffix = "", copy = 1
                while !used.insert(id + suffix).inserted {
                    suffix = copy == 1 ? mark : "\(mark)-\(copy)"
                    copy += 1
                }
                result[i].loaded.config.sites[j].idSuffix = suffix
            }
        }
        return result
    }
}

extension Sequence where Element == Site {
    /// 按历史、收藏里记下的 id 找源。同名的两份配置停用一份后，剩下那份不再带后缀，所以找不到时去掉后缀再找
    public func site(withID id: String) -> Site? {
        let plain = id.replacingOccurrences(of: #"@[0-9a-f]{8}(-\d+)?$"#, with: "", options: .regularExpression)
        return first { $0.id == id } ?? first { $0.id == plain }
    }
}
