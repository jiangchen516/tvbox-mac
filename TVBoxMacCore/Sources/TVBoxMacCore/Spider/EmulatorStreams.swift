// EmulatorStreams.swift — 正在经模拟器传输的视频
import Foundation
import os

/// 有些源的视频全程经模拟器传输（播放列表、分片都由安卓里的代理给出）：放着、暂停着、下载着的时候都不能停掉模拟器
enum EmulatorStreams {
    private static let users = OSAllocatedUnfairLock(initialState: (now: Set<String>(), count: 0))

    /// - Parameters:
    ///   - user: 哪个播放器或下载任务
    ///   - url: 它现在用的地址；nil 表示用完了
    static func set(_ user: String, url: URL?) {
        let needed = url.map { ["127.0.0.1", "localhost"].contains($0.host) && $0.path.hasPrefix("/proxy") } ?? false
        users.withLock { users in
            if needed {
                users.now.insert(user)
                users.count += 1
            } else {
                users.now.remove(user)
            }
        }
    }

    static var isEmpty: Bool { users.withLock { $0.now.isEmpty } }
    /// 一共开始传过几次
    static var count: Int { users.withLock { $0.count } }
}
