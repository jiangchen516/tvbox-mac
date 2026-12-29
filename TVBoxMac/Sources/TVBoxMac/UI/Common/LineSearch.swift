// LineSearch.swift — 在后台找能播的线路，影片播放器和直播共用
import Foundation
import TVBoxMacCore

/// 找到的线路已经由它自己的播放器加载好，换过去以前先留着；不要了必须停掉，否则会一直在后台下载
@MainActor
final class LineSearch<Found: Sendable> {
    private let discard: @MainActor @Sendable (Found) -> Void
    private var search: Task<Found?, Never>?
    private var spare: Found?

    init(discard: @escaping @MainActor @Sendable (Found) -> Void) { self.discard = discard }

    /// 同时检查几条线路，返回能播的那条；已经在找就等那次的结果。参数见 LineCheck.firstPlayable
    func find<Line: Sendable>(
        among lines: [Line], atOnce: Int = 4, headStart: TimeInterval = 1,
        check: @escaping @Sendable (Line) async throws -> Found,
        onFailure: @escaping @MainActor @Sendable (Line, Error) -> Void
    ) async -> Found? {
        if let search { return await search.value }
        let task = Task { [discard] () -> Found? in
            let found = await LineCheck.firstPlayable(among: lines, atOnce: atOnce, headStart: headStart,
                                                      check: check, onFailure: onFailure, discard: discard)
            guard !Task.isCancelled else {
                if let found { discard(found) }
                return nil
            }
            spare = found
            return found
        }
        search = task
        return await task.value
    }

    /// 找到的线路用上了，以后由播放器管
    func handOver() { spare = nil }

    func stop() {
        search?.cancel()
        search = nil
        if let spare { discard(spare) }
        spare = nil
    }
}
