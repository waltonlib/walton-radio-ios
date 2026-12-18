// 版本變更紀錄：
// 20261218_v01 - 重新產出：全螢幕 WKWebView 線上載入 walton電台、文件開始前注入 window.__WALTON_NATIVE_IOS__、
//                JS Bridge（play / stop / setEQ / setGain / fadeOutStop / setIdleTimerDisabled / reload）、
//                原生狀態與方向盤按鍵回報 window.onNativeRadioEvent、alert／confirm／prompt 原生對話框（prompt 加「複製」鈕）、
//                啟動與重新整理時只清 HTTP 快取（保留 localStorage 設定）、背景時暫停／播放鍵的原生後備處理

import UIKit
import WebKit

final class WebViewController: UIViewController {

    static let startURLString = "https://waltonlib.github.io/webradio/"
    private let bridgeName = "waltonRadio"
    /// 按下播放鍵後，網頁若在此秒數內沒有送出 play 指令（背景時 JS 可能被暫停），改由原生端直接重播最後一台
    private let nativePlayFallbackDelay: TimeInterval = 1.5

    private var webView: WKWebView!
    private var nativePlayFallback: DispatchWorkItem?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    // MARK: - 生命週期

    override func loadView() {
        let contentController = WKUserContentController()
        let flagScript = WKUserScript(
            source: "window.__WALTON_NATIVE_IOS__ = true;",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(flagScript)
        contentController.add(WeakScriptMessageHandler(target: self), name: bridgeName)

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never   // 安全區由網頁 CSS env(safe-area-inset-*) 處理
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        if #available(iOS 16.4, *) {
            webView.isInspectable = true   // 方便日後用 Mac Safari 除錯（無 Mac 時不影響）
        }
        self.webView = webView
        view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        RadioAudioEngine.shared.delegate = self
        NowPlayingManager.shared.onRemoteCommand = { [weak self] command in
            self?.handleRemoteCommand(command)
        }
        clearHTTPCache { [weak self] in
            self?.loadStartPage()
        }
    }

    // MARK: - 載入與快取

    private func loadStartPage() {
        guard var components = URLComponents(string: Self.startURLString) else { return }
        components.queryItems = [
            URLQueryItem(name: "app", value: "ios"),
            URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))
        ]
        guard let url = components.url else { return }
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    /// 只清除磁碟與記憶體 HTTP 快取，確保 app.js / style.css 取得最新版；localStorage（電台清單、EQ、靜默設定）不受影響
    private func clearHTTPCache(completion: @escaping () -> Void) {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async(execute: completion)
        }
    }

    // MARK: - JS ➔ Swift

    fileprivate func handleBridgeMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let cmd = dict["cmd"] as? String else { return }
        let engine = RadioAudioEngine.shared

        switch cmd {
        case "play":
            nativePlayFallback?.cancel()
            guard let url = dict["url"] as? String, !url.isEmpty else {
                sendState("error", reason: "缺少串流網址")
                return
            }
            let request = RadioPlayRequest(
                url: url,
                title: (dict["title"] as? String) ?? "walton電台",
                sub: (dict["sub"] as? String) ?? ""
            )
            let eqLabel = (dict["eqLabel"] as? String) ?? "原音"
            let isAttMuted = Self.bool(dict["isAttMuted"])
            NowPlayingManager.shared.update(title: request.title, sub: request.sub,
                                            eqLabel: eqLabel, isAttMuted: isAttMuted, isPlaying: false)
            engine.play(request,
                        eqLabel: eqLabel,
                        gains: Self.numbers(dict["eqGains"]),
                        preampDb: Self.number(dict["preampDb"]) ?? 0,
                        headroomDb: Self.number(dict["headroomDb"]) ?? 0,
                        isAttMuted: isAttMuted)

        case "stop":
            engine.stop()

        case "setEQ":
            engine.setEQ(label: (dict["eqLabel"] as? String) ?? engine.eqLabel,
                         gains: Self.numbers(dict["gains"]),
                         headroomDb: Self.number(dict["headroomDb"]) ?? 0)

        case "setGain":
            engine.setGain(preampDb: Self.number(dict["preampDb"]) ?? 0,
                           headroomDb: Self.number(dict["headroomDb"]) ?? 0,
                           isAttMuted: Self.bool(dict["isAttMuted"]))

        case "fadeOutStop":
            engine.fadeOutStop(duration: Self.number(dict["durationSec"]) ?? 5)

        case "setIdleTimerDisabled":
            UIApplication.shared.isIdleTimerDisabled = Self.bool(dict["disabled"])

        case "reload":
            engine.stop()
            clearHTTPCache { [weak self] in
                self?.loadStartPage()
            }

        default:
            NSLog("[WaltonRadio] 未知的 Bridge 指令：\(cmd)")
        }
    }

    // MARK: - Swift ➔ JS

    private func sendToWeb(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.onNativeRadioEvent && window.onNativeRadioEvent(\(json));"
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    private func sendState(_ state: String, reason: String?) {
        var payload: [String: Any] = ["type": "state", "state": state]
        if let reason { payload["reason"] = reason }
        sendToWeb(payload)
    }

    /// 方向盤／CarPlay／鎖定畫面按鍵
    private func handleRemoteCommand(_ command: String) {
        let engine = RadioAudioEngine.shared
        var effective = command
        if command == "togglePlay" {
            effective = engine.isActive ? "pause" : "play"
        }

        switch effective {
        case "pause":
            // 先在原生端立即停止，背景時即使網頁 JS 被暫停也能馬上停聲
            nativePlayFallback?.cancel()
            engine.stop()
            sendToWeb(["type": "remoteCommand", "command": "pause"])

        case "play":
            sendToWeb(["type": "remoteCommand", "command": "play"])
            nativePlayFallback?.cancel()
            let work = DispatchWorkItem {
                if !engine.isActive { engine.resumeLastStation() }
            }
            nativePlayFallback = work
            DispatchQueue.main.asyncAfter(deadline: .now() + nativePlayFallbackDelay, execute: work)

        default:
            // nextTrack / prevTrack 交由網頁端 stepChannelByScanRule() 套用最愛輪播規則
            sendToWeb(["type": "remoteCommand", "command": effective])
        }
    }

    // MARK: - 工具

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func numbers(_ value: Any?) -> [Double] {
        (value as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
    }

    private static func bool(_ value: Any?) -> Bool {
        (value as? NSNumber)?.boolValue ?? false
    }

    /// 安全地顯示對話框：若畫面上已有其他對話框或尚未顯示，直接回傳預設結果，避免 WebKit 因未呼叫 completionHandler 而閃退
    private func presentSafely(_ alert: UIAlertController, fallback: () -> Void) {
        guard view.window != nil, presentedViewController == nil else {
            fallback()
            return
        }
        present(alert, animated: true)
    }
}

// MARK: - RadioAudioEngineDelegate

extension WebViewController: RadioAudioEngineDelegate {
    func radioEngine(_ engine: RadioAudioEngine, didChangeState state: String, reason: String?) {
        if Thread.isMainThread {
            sendState(state, reason: reason)
        } else {
            DispatchQueue.main.async { [weak self] in self?.sendState(state, reason: reason) }
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadFailure(error)
    }

    /// 網頁行程被系統回收（記憶體不足）時自動重新載入；原生播放不受影響
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadStartPage()
    }

    private func showLoadFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        let alert = UIAlertController(title: "無法載入 walton電台",
                                      message: "請確認網路連線後再試一次。\n（\(nsError.localizedDescription)）",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "重試", style: .default) { [weak self] _ in
            self?.loadStartPage()
        })
        presentSafely(alert) {}
    }
}

// MARK: - WKUIDelegate（alert / confirm / prompt）

extension WebViewController: WKUIDelegate {

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "確定", style: .default) { _ in completionHandler() })
        presentSafely(alert) { completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "確定", style: .default) { _ in completionHandler(true) })
        presentSafely(alert) { completionHandler(false) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = defaultText
            field.clearButtonMode = .whileEditing
        }
        // 「複製設定備份碼」會以 prompt 顯示長 JSON，提供一鍵複製
        if let text = defaultText, !text.isEmpty {
            alert.addAction(UIAlertAction(title: "複製", style: .default) { [weak alert] _ in
                let current = alert?.textFields?.first?.text ?? text
                UIPasteboard.general.string = current
                completionHandler(current)
            })
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "確定", style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        presentSafely(alert) { completionHandler(nil) }
    }
}

// MARK: - 避免 WKUserContentController 強參照造成記憶體循環

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebViewController?

    init(target: WebViewController) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.handleBridgeMessage(message.body)
    }
}
