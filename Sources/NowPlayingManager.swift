// 版本變更紀錄：
// 20261218_v01 - 重新產出：MPNowPlayingInfoCenter 顯示電台名稱／頻率／EQ／降音狀態（直播模式）、
//                MPRemoteCommandCenter 方向盤上一首／下一首／播放／暫停，關閉不適用直播的快轉與進度拖曳

import Foundation
import UIKit
import MediaPlayer

final class NowPlayingManager {

    static let shared = NowPlayingManager()

    /// 遠端按鍵事件：nextTrack | prevTrack | play | pause | togglePlay
    var onRemoteCommand: ((String) -> Void)?

    private var isConfigured = false
    private var title = "walton電台"
    private var sub = ""
    private var eqLabel = "原音"
    private var isAttMuted = false
    private var isPlaying = false

    private init() {}

    func configureRemoteCommands() {
        guard !isConfigured else { return }
        isConfigured = true
        UIApplication.shared.beginReceivingRemoteControlEvents()

        let center = MPRemoteCommandCenter.shared()

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.emit("nextTrack")
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.emit("prevTrack")
            return .success
        }
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            self?.emit("play")
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            self?.emit("pause")
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.emit("togglePlay")
            return .success
        }

        // 直播串流不支援的功能一律關閉，CarPlay「播放中」畫面才會顯示上一首／下一首鍵
        center.stopCommand.isEnabled = false
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
        center.changePlaybackPositionCommand.isEnabled = false
        center.changePlaybackRateCommand.isEnabled = false
    }

    /// 切台時更新整組資訊
    func update(title: String, sub: String, eqLabel: String, isAttMuted: Bool, isPlaying: Bool) {
        self.title = title
        self.sub = sub
        self.eqLabel = eqLabel
        self.isAttMuted = isAttMuted
        self.isPlaying = isPlaying
        publish()
    }

    /// 只更新 EQ／降音標籤
    func updateAudioTags(eqLabel: String, isAttMuted: Bool) {
        self.eqLabel = eqLabel
        self.isAttMuted = isAttMuted
        publish()
    }

    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        publish()
    }

    private func publish() {
        var album = "原生EQ:\(eqLabel)"
        if isAttMuted { album += " • 降音-20dB" }
        let artist = sub.isEmpty ? "walton電台" : "\(sub) • walton電台"

        let info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func emit(_ command: String) {
        if Thread.isMainThread {
            onRemoteCommand?(command)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onRemoteCommand?(command) }
        }
    }
}
