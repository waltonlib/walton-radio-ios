// 版本變更紀錄：
// 20261218_v01 - 重新產出：AVAudioSession (.playback)、來電/Siri 中斷暫停與恢復、藍牙/CarPlay/耳機斷線自動停播、
//                音訊服務重置後重新設定、啟動時註冊方向盤遠端按鍵

import UIKit
import AVFoundation

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        configureAudioSession()
        observeAudioSessionNotifications()
        NowPlayingManager.shared.configureRemoteCommands()

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = .black
        window.rootViewController = WebViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    // MARK: - 音訊工作階段

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
        } catch {
            NSLog("[WaltonRadio] AVAudioSession setCategory 失敗：\(error.localizedDescription)")
        }
    }

    private func observeAudioSessionNotifications() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        center.addObserver(self, selector: #selector(handleInterruption(_:)),
                           name: AVAudioSession.interruptionNotification, object: session)
        center.addObserver(self, selector: #selector(handleRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification, object: session)
        center.addObserver(self, selector: #selector(handleMediaServicesReset(_:)),
                           name: AVAudioSession.mediaServicesWereResetNotification, object: session)
    }

    /// 來電、Siri、鬧鐘等中斷：開始時暫停，結束且系統允許時自動恢復
    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        DispatchQueue.main.async {
            let engine = RadioAudioEngine.shared
            switch type {
            case .began:
                engine.pauseForInterruption()
            case .ended:
                let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                if options.contains(.shouldResume) {
                    engine.resumeAfterInterruption()
                } else {
                    engine.clearInterruptionResume()
                }
            @unknown default:
                break
            }
        }
    }

    /// 藍牙、CarPlay、有線耳機等外部輸出斷線時自動停播，避免聲音突然改從手機喇叭放出
    @objc private func handleRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason),
              reason == .oldDeviceUnavailable else { return }

        let externalPorts: [AVAudioSession.Port] = [
            .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio, .headphones, .airPlay, .usbAudio
        ]
        let previousRoute = info[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        let wasExternal = previousRoute?.outputs.contains { externalPorts.contains($0.portType) } ?? true
        guard wasExternal else { return }

        DispatchQueue.main.async {
            RadioAudioEngine.shared.stopForRouteLoss()
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        DispatchQueue.main.async {
            self.configureAudioSession()
            RadioAudioEngine.shared.stopForRouteLoss(reason: "系統音訊服務重置，已停止播放")
        }
    }
}
