import UIKit
import WebKit

final class WebController: UIViewController, WKNavigationDelegate, WKUIDelegate {

    private var webView: WKWebView!
    private let bridge = Bridge()

    override var preferredStatusBarStyle: UIStatusBarStyle {
        traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let appearance = UserDefaults.standard.string(forKey: "pipi.appearance") ?? "system"
        applyAppearance(appearance)
        bridge.onAppearance = { [weak self] mode in self?.applyAppearance(mode) }
        bridge.onShareFiles = { [weak self] urls in self?.presentShareSheet(urls: urls) }
        bridge.onSharePicker = { [weak self] urls in self?.presentSharePicker(urls: urls) }
        view.backgroundColor = UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(red: 0.082, green: 0.071, blue: 0.063, alpha: 1)
            }
            return UIColor(red: 0.99, green: 0.97, blue: 0.94, alpha: 1)
        }

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.setURLSchemeHandler(LocalAudioScheme(), forURLScheme: LocalAudioScheme.scheme)

        let ucc = WKUserContentController()
        ucc.add(bridge, name: Bridge.name)
        let initialMode = ["light", "dark"].contains(appearance) ? appearance : "system"
        ucc.addUserScript(WKUserScript(source: "window.__pipiNativePlayback = true; window.__pipiAppearance = '\(initialMode)';",
                                      injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController = ucc

        // 关掉长按选择和弹出菜单，像个原生 app
        let css = """
        (function(){
          var s=document.createElement('style');
          s.textContent='*{-webkit-touch-callout:none;-webkit-user-select:none;'+
            'user-select:none;-webkit-tap-highlight-color:transparent;}';
          document.addEventListener('DOMContentLoaded',function(){document.head.appendChild(s);});
        })();
        """
        let script = WKUserScript(source: css, injectionTime: .atDocumentStart,
                                  forMainFrameOnly: true)
        ucc.addUserScript(script)

        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        bridge.webView = webView

        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        loadUI()
    }

    private func presentShareSheet(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let presenter = presentedViewController ?? self
        let vc = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
                                    width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presenter.present(vc, animated: true)
    }

    private func presentSharePicker(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let presenter = presentedViewController ?? self
        let sheet = UIAlertController(title: "选择要分享的歌曲文件", message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "分享全部（\(urls.count) 首）", style: .default) { [weak self] _ in
            self?.presentShareSheet(urls: urls)
        })
        for url in urls.prefix(20) {
            let name = url.deletingPathExtension().lastPathComponent
            sheet.addAction(UIAlertAction(title: name, style: .default) { [weak self] _ in
                self?.presentShareSheet(urls: [url])
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY,
                                    width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    private func applyAppearance(_ mode: String) {
        UserDefaults.standard.set(mode, forKey: "pipi.appearance")
        let style: UIUserInterfaceStyle = mode == "dark" ? .dark : mode == "light" ? .light : .unspecified
        overrideUserInterfaceStyle = style
        webView?.overrideUserInterfaceStyle = style
        setNeedsStatusBarAppearanceUpdate()
    }

    private func loadUI() {
        guard let dir = Bundle.main.url(forResource: "index", withExtension: "html",
                                        subdirectory: "Web") else {
            // 有些打包方式会把 Web 目录拍平，兜个底
            if let flat = Bundle.main.url(forResource: "index", withExtension: "html") {
                webView.loadFileURL(flat, allowingReadAccessTo: flat.deletingLastPathComponent())
            }
            return
        }
        webView.loadFileURL(dir, allowingReadAccessTo: dir.deletingLastPathComponent())
    }

    // 页面里的外链走系统浏览器
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if url.scheme == "http" || url.scheme == "https" {
            if navigationAction.navigationType == .linkActivated {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // 恢复播放时不要弹「需要用户手势」
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("document.body.classList.add('ios');", completionHandler: nil)
    }
}
