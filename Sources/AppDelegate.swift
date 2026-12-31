import UIKit
import WebKit

// 巡检助手 —— WebView 外壳 + 原生网络桥
// JS 侧所有请求都通过 window.webkit.messageHandlers.api 发出去，
// 由原生 URLSession 执行，避免网页跨域限制。

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = RootController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

final class RootController: UIViewController {
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    private var webView: WKWebView!
    /* 这几项同时写进手机本地存储，网页缓存被清也不丢。
       记忆数据、收藏、定时这些必须一起存，否则清一次缓存全白填。 */
    private let prefKeys = ["fp.cfg", "fp.sess", "fp.drafts", "fp.book",
                            "fp.mem", "fp.memFp", "fp.favTasks", "fp.timers",
                            "fp.auto", "fp.done", "fp.awake"]

    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 90
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private func prefsScript() -> String {
        var dict: [String: String] = [:]
        for k in prefKeys {
            if let v = UserDefaults.standard.string(forKey: "pref." + k), !v.isEmpty { dict[k] = v }
        }
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [])) ?? Data("{}".utf8)
        let s = String(data: data, encoding: .utf8) ?? "{}"
        return "window.__prefs = \(s);"
    }

    override func loadView() {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.add(self, name: "api")
        cfg.userContentController.add(self, name: "store")
        cfg.userContentController.addUserScript(
            WKUserScript(source: prefsScript(),
                         injectionTime: .atDocumentStart,
                         forMainFrameOnly: true)
        )

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.backgroundColor = UIColor(red: 0.043, green: 0.071, blue: 0.125, alpha: 1)
        wv.isOpaque = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.bounces = false
        wv.translatesAutoresizingMaskIntoConstraints = false
        webView = wv

        /* 网页从安全区顶端开始，状态栏（时间/信号/电量）不会压在标题栏上；
           底部同理，提交按钮不会被 home 横条挡住。 */
        let root = UIView()
        root.backgroundColor = UIColor(red: 0.043, green: 0.071, blue: 0.125, alpha: 1)
        root.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            wv.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            wv.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if UserDefaults.standard.string(forKey: "pref.fp.awake") == "true" {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        guard let url = Bundle.main.url(forResource: "index", withExtension: "html") else {
            NSLog("index.html not found in bundle")
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }
}

extension RootController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "store" {
            if let b = message.body as? [String: Any],
               let k = b["key"] as? String,
               let v = b["value"] as? String,
               prefKeys.contains(k) {
                if v.isEmpty {
                    UserDefaults.standard.removeObject(forKey: "pref." + k)
                } else {
                    UserDefaults.standard.set(v, forKey: "pref." + k)
                }
                /* 定时要准，屏幕不能自己锁上：由页面上的开关控制 */
                if k == "fp.awake" {
                    let on = (v == "true" || v == "1")
                    DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = on }
                }
            }
            return
        }
        guard message.name == "api",
              let info = message.body as? [String: Any],
              let id = info["id"] as? String,
              let urlStr = info["url"] as? String,
              let url = URL(string: urlStr) else { return }

        let method = (info["method"] as? String) ?? "GET"
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30

        if let hs = info["headers"] as? [String: String] {
            for (k, v) in hs { req.setValue(v, forHTTPHeaderField: k) }
        }
        if let b64 = info["bodyBase64"] as? String, let data = Data(base64Encoded: b64) {
            req.httpBody = data
        } else if let body = info["body"] as? String, !body.isEmpty {
            req.httpBody = body.data(using: .utf8)
        }

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var out: [String: Any] = ["id": id]
            out["status"] = code
            /* 关键：成功与否由这里给，网页端据此判断，缺了会被一律当成失败 */
            out["ok"] = (err == nil && code > 0)
            if let d = data, !d.isEmpty {
                out["body"] = String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self)
            } else {
                out["body"] = ""
            }
            if let e = err {
                out["ok"] = false
                out["error"] = e.localizedDescription
            }
            guard JSONSerialization.isValidJSONObject(out),
                  let json = try? JSONSerialization.data(withJSONObject: out),
                  let js = String(data: json, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                self.webView.evaluateJavaScript("window.__apiReply(\(js));", completionHandler: nil)
            }
        }.resume()
    }
}
