// 版本變更紀錄：
// 20261218_v01 - 重新產出：VLCMediaPlayer 封裝（全 12 台含 HLS .m3u8 與轉址台連續解碼）、10 段 EQ、本台前級＋EQ 餘裕補償、
//                -20dB 降音改為「全部併入 preAmplification」精準換算（不再同時壓低 volume，修正衰減大於 UI 顯示的問題）、
//                0.3 秒淡入、指定秒數淡出停止、中文網址自動編碼、背景斷流時由原生端代為重連、delegate 狀態回報

import Foundation
import UIKit
import AVFoundation
import MobileVLCKit

protocol RadioAudioEngineDelegate: AnyObject {
    /// state：buffering | playing | paused | error（與網頁端 window.onNativeRadioEvent 規格一致）
    func radioEngine(_ engine: RadioAudioEngine, didChangeState state: String, reason: String?)
}

struct RadioPlayRequest {
    let url: String
    let title: String
    let sub: String
}

final class RadioAudioEngine: NSObject {

    static let shared = RadioAudioEngine()

    weak var delegate: RadioAudioEngineDelegate?

    // MARK: - 參數

    /// 降音幅度（與網頁端 UI「-20dB」一致）
    private let attenuationDb: Double = -20
    /// libVLC 前級可調範圍
    private let vlcPreampRange: ClosedRange<Double> = -20...20
    private let fadeInDuration: TimeInterval = 0.3
    /// 網路緩衝毫秒數（數值越大越不易斷音，但切台出聲越慢）
    private let networkCachingMs = 2000
    private let maxBackgroundRetries = 6

    // MARK: - 狀態

    private var player: VLCMediaPlayer?
    private(set) var currentRequest: RadioPlayRequest?
    private(set) var eqLabel = "原音"
    private(set) var isAttMuted = false
    private var eqGains = [Double](repeating: 0, count: 10)
    private var preampDb: Double = 0
    private var headroomDb: Double = 0

    private var isStopRequested = true
    private var hasConfirmedPlaying = false
    private var shouldResumeAfterInterruption = false

    /// 淡入淡出倍率 0...1（乘在 VLC 音量上）
    private var volumeScale: Double = 1.0
    private var fadeTimer: Timer?
    private var reconnectWork: DispatchWorkItem?
    private var backgroundRetryCount = 0

    /// 已確認出聲
    var isPlaying: Bool { hasConfirmedPlaying && !isStopRequested }
    /// 正在連線或播放中（尚未被要求停止）
    var isActive: Bool { !isStopRequested && player != nil }

    private override init() {
        super.init()
    }

    // MARK: - 對外指令（皆在主執行緒呼叫）

    func play(_ request: RadioPlayRequest, eqLabel: String, gains: [Double],
              preampDb: Double, headroomDb: Double, isAttMuted: Bool) {
        self.eqLabel = eqLabel
        self.eqGains = Self.normalizedGains(gains)
        self.preampDb = preampDb
        self.headroomDb = headroomDb
        self.isAttMuted = isAttMuted
        backgroundRetryCount = 0
        shouldResumeAfterInterruption = false
        startStream(request)
    }

    func stop() {
        isStopRequested = true
        hasConfirmedPlaying = false
        shouldResumeAfterInterruption = false
        cancelFade()
        cancelReconnect()
        teardownPlayer()
        NowPlayingManager.shared.setPlaying(false)
    }

    func setEQ(label: String, gains: [Double], headroomDb: Double) {
        eqLabel = label
        eqGains = Self.normalizedGains(gains)
        self.headroomDb = headroomDb
        applyEqualizer()
        NowPlayingManager.shared.updateAudioTags(eqLabel: eqLabel, isAttMuted: isAttMuted)
    }

    func setGain(preampDb: Double, headroomDb: Double, isAttMuted: Bool) {
        self.preampDb = preampDb
        self.headroomDb = headroomDb
        self.isAttMuted = isAttMuted
        applyOutputGain()
        NowPlayingManager.shared.updateAudioTags(eqLabel: eqLabel, isAttMuted: isAttMuted)
    }

    /// 睡眠定時：在指定秒數內平滑淡出後停止
    func fadeOutStop(duration: Double) {
        guard isPlaying else {
            stop()
            return
        }
        cancelReconnect()
        runFade(to: 0, duration: max(0.1, duration)) { [weak self] in
            self?.stop()
        }
    }

    /// 原生端遠端按鍵後備：網頁未回應時，重新播放最後一台
    @discardableResult
    func resumeLastStation() -> Bool {
        guard let request = currentRequest else { return false }
        backgroundRetryCount = 0
        startStream(request)
        return true
    }

    // MARK: - 系統事件（由 AppDelegate 呼叫）

    func pauseForInterruption() {
        guard isActive else { return }
        shouldResumeAfterInterruption = true
        isStopRequested = true
        hasConfirmedPlaying = false
        cancelFade()
        cancelReconnect()
        teardownPlayer()
        NowPlayingManager.shared.setPlaying(false)
        report("paused", "來電或其他 App 使用音訊，已暫停")
    }

    func resumeAfterInterruption() {
        guard shouldResumeAfterInterruption, let request = currentRequest else { return }
        shouldResumeAfterInterruption = false
        backgroundRetryCount = 0
        startStream(request)
    }

    func clearInterruptionResume() {
        shouldResumeAfterInterruption = false
    }

    func stopForRouteLoss(reason: String = "藍牙／CarPlay 已斷線，自動停止播放") {
        guard isActive || shouldResumeAfterInterruption else { return }
        stop()
        report("paused", reason)
    }

    // MARK: - 串流

    private func startStream(_ request: RadioPlayRequest) {
        cancelFade()
        cancelReconnect()
        teardownPlayer()

        currentRequest = request
        guard let url = Self.makeStreamURL(request.url) else {
            isStopRequested = true
            report("error", "串流網址格式錯誤")
            return
        }

        isStopRequested = false
        hasConfirmedPlaying = false
        activateAudioSession()

        let media = VLCMedia(url: url)
        media.addOption(":network-caching=\(networkCachingMs)")
        media.addOption(":http-reconnect")
        media.addOption(":no-video")

        let newPlayer = VLCMediaPlayer()
        newPlayer.delegate = self
        newPlayer.media = media
        player = newPlayer

        // 先以靜音起播，確認出聲後再 0.3 秒淡入，避免切台爆音
        volumeScale = 0
        applyEqualizer()
        newPlayer.play()
        report("buffering", nil)
    }

    private func teardownPlayer() {
        guard let oldPlayer = player else { return }
        oldPlayer.delegate = nil
        player = nil
        // VLC 的 stop 為同步呼叫，網路卡住時可能耗時數秒；移到背景執行緒避免畫面凍結
        DispatchQueue.global(qos: .userInitiated).async {
            oldPlayer.stop()
        }
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
        } catch {
            NSLog("[WaltonRadio] AVAudioSession 啟用失敗：\(error.localizedDescription)")
        }
    }

    private func confirmPlaying() {
        guard !hasConfirmedPlaying, !isStopRequested else { return }
        hasConfirmedPlaying = true
        backgroundRetryCount = 0
        applyEqualizer()
        runFade(to: 1, duration: fadeInDuration, completion: nil)
        report("playing", nil)
        NowPlayingManager.shared.setPlaying(true)
    }

    private func handleStreamFailure(reason: String) {
        guard !isStopRequested else { return }
        let wasPlaying = hasConfirmedPlaying
        hasConfirmedPlaying = false
        cancelFade()
        report("error", reason)

        // App 在背景時，WebView 內的 JS 重連計時器可能被系統暫停，改由原生端代為重連
        let inBackground = UIApplication.shared.applicationState != .active
        if inBackground, let request = currentRequest, backgroundRetryCount < maxBackgroundRetries {
            backgroundRetryCount += 1
            scheduleReconnect(request, delay: wasPlaying ? 3 : 6)
        }
    }

    private func scheduleReconnect(_ request: RadioPlayRequest, delay: TimeInterval) {
        cancelReconnect()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopRequested else { return }
            self.startStream(request)
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelReconnect() {
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    // MARK: - EQ 與增益

    private func applyEqualizer() {
        guard let p = player else { return }
        p.equalizerEnabled = true
        let bandCount = Int(p.numberOfBands)
        for i in 0..<min(bandCount, eqGains.count) {
            p.setAmplification(CGFloat(eqGains[i]), forBand: UInt32(i))
        }
        applyOutputGain()
    }

    /// 總增益 = 本台前級 + EQ 餘裕補償 +（降音時 -20dB）
    /// 全部優先放進 libVLC 前級（單位就是 dB，衰減量精準等於 UI 顯示值）；
    /// 只有總和低於 -20dB 時，超出的部分才改由 VLC 音量補足。
    private func applyOutputGain() {
        guard let p = player else { return }
        let totalDb = preampDb + headroomDb + (isAttMuted ? attenuationDb : 0)
        let preamp = min(max(totalDb, vlcPreampRange.lowerBound), vlcPreampRange.upperBound)
        let remainderDb = totalDb - preamp   // 正常情況為 0；只有低於 -20dB 時為負值

        p.preAmplification = CGFloat(preamp)

        // VLC 軟體音量為三次方曲線（音量 v 對應振幅 v³），故以立方根換算剩餘衰減
        let remainderAmplitude = pow(10.0, remainderDb / 20.0)
        let volumeFloat = cbrt(remainderAmplitude) * volumeScale
        p.audio?.volume = Int32((volumeFloat * 100).rounded())
    }

    private func runFade(to target: Double, duration: TimeInterval, completion: (() -> Void)?) {
        cancelFade()
        let start = volumeScale
        let steps = max(1, Int((duration / 0.05).rounded()))
        var step = 0
        let timer = Timer(timeInterval: duration / Double(steps), repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            step += 1
            let progress = min(1.0, Double(step) / Double(steps))
            self.volumeScale = start + (target - start) * progress
            self.applyOutputGain()
            if step >= steps {
                t.invalidate()
                self.fadeTimer = nil
                completion?()
            }
        }
        fadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func cancelFade() {
        fadeTimer?.invalidate()
        fadeTimer = nil
    }

    // MARK: - 工具

    private func report(_ state: String, _ reason: String?) {
        delegate?.radioEngine(self, didChangeState: state, reason: reason)
    }

    private static func normalizedGains(_ gains: [Double]) -> [Double] {
        var result = gains.map { min(max($0, -20), 20) }
        if result.count < 10 { result += [Double](repeating: 0, count: 10 - result.count) }
        return Array(result.prefix(10))
    }

    /// 中廣三台網址含中文參數（?id=中廣音樂網），iOS 15/16 的 URL(string:) 不會自動編碼，需先轉成 %XX
    static func makeStreamURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.allSatisfy({ $0.isASCII }), let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        var allowed = CharacterSet.urlQueryAllowed.union(.urlPathAllowed)
        allowed.insert(charactersIn: "%#")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: encoded), url.scheme != nil else { return nil }
        return url
    }
}

// MARK: - VLCMediaPlayerDelegate

extension RadioAudioEngine: VLCMediaPlayerDelegate {

    func mediaPlayerStateChanged(_ aNotification: Notification) {
        let sender = aNotification.object as? VLCMediaPlayer
        DispatchQueue.main.async { [weak self] in
            guard let self, let p = self.player, sender == nil || sender === p else { return }
            guard !self.isStopRequested else { return }

            switch p.state {
            case .playing:
                self.confirmPlaying()
            case .opening, .buffering:
                if !self.hasConfirmedPlaying { self.report("buffering", nil) }
            case .error:
                self.handleStreamFailure(reason: "串流連線失敗")
            case .ended, .stopped:
                self.handleStreamFailure(reason: "串流已中斷")
            default:
                break
            }
        }
    }

    /// 部分電台 VLC 會一直停在 buffering 狀態，但時間軸已在走，視同已出聲
    func mediaPlayerTimeChanged(_ aNotification: Notification) {
        let sender = aNotification.object as? VLCMediaPlayer
        DispatchQueue.main.async { [weak self] in
            guard let self, let p = self.player, sender == nil || sender === p else { return }
            if !self.hasConfirmedPlaying { self.confirmPlaying() }
        }
    }
}
