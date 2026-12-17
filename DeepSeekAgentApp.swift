// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  DeepSeekAgentApp.swift  -  a tiny iPhone app = a web browser that only opens
//  chat.deepseek.com and runs the agent scripts (config/parser/deepseek/main.js)
//  inside it.
// -----------------------------------------------------------------------------
//  Why Swift is needed at all: a web page loaded from https:// is NOT allowed
//  to talk to http://127.0.0.1 (the bridge) directly. So the page asks this app
//  (message "zsBridge") and the app talks to bridge.py for it.
//
//  The app never shows a silent white screen:
//   - While the page loads, it shows a dark "Loading" card.
//   - chat.deepseek.com uses an AWS WAF security check (a blank page that
//     reloads itself after a few seconds). The app shows a "Checking your
//     browser" card for it and retries if the check gets stuck.
//   - If loading fails, it shows the error and a Retry button.
//   - If WebKit draws a blank page (known iOS 26 problem), it reloads by itself.
//   - If the web process is killed by iOS, it reloads by itself.
//   - If the page is still blank, it shows a Reload button.
//
//  The agent scripts are added only after a real chat.deepseek.com page has
//  loaded, so they never change DeepSeek's security-check page.
//
//  Things you may want to edit are in the "SETTINGS" block right below.
// =============================================================================
import SwiftUI
import WebKit
import UIKit

// ----------------------------------------------------------------------------
//  SETTINGS
// ----------------------------------------------------------------------------
/// The page the app opens.
let START_URL = URL(string: "https://chat.deepseek.com/")!

/// Where bridge.py listens. KEEP IN SYNC with BRIDGE_URL in config.js.
/// 127.0.0.1 = this iPhone (bridge running inside the iSH app).
let BRIDGE_URL = "http://127.0.0.1:8765"

/// The only bridge addresses the web page may use (safety: a web page cannot
/// make this app call anything else).
let ALLOWED_PATHS: Set<String> = ["/run", "/cancel", "/health"]

/// The agent scripts, injected in THIS order (each is a file in the app bundle).
let SCRIPT_FILES = ["config", "parser", "deepseek", "main"]

/// Private JavaScript world for the agent scripts. The page's own JavaScript
/// cannot see them, and they cannot see the page's variables.
let AGENT_WORLD_NAME = "deepseek-agent"

/// A normal iPhone Safari user agent, with the real iOS version. Some site
/// checks (and DeepSeek's AWS WAF check) look at this string.
func safariUserAgent() -> String {
    let version = UIDevice.current.systemVersion                       // for example "26.5"
    let underscored = version.replacingOccurrences(of: ".", with: "_") // "26_5"
    let major = version.split(separator: ".").first.map(String.init) ?? "18"
    return "Mozilla/5.0 (iPhone; CPU iPhone OS \(underscored) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(major).0 Mobile/15E148 Safari/604.1"
}

// ----------------------------------------------------------------------------
//  App entry point
// ----------------------------------------------------------------------------
@main
struct DeepSeekAgentApp: App {
    var body: some Scene {
        WindowGroup {
            AgentScreen()
        }
    }
}

// ----------------------------------------------------------------------------
//  Receives {path, body} from the web page, calls bridge.py, returns its text.
// ----------------------------------------------------------------------------
@MainActor
final class BridgeHandler: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let dict = message.body as? [String: Any],
              let path = dict["path"] as? String,
              ALLOWED_PATHS.contains(path),
              let url = URL(string: BRIDGE_URL + path) else {
            replyHandler(nil, "bad bridge request")
            return
        }
        let body = dict["body"] as? [String: Any] ?? [:]
        // Wait a bit longer than the command's own timeout (bridge.py enforces that one).
        let commandTimeout = (body["timeout"] as? NSNumber)?.doubleValue ?? 120
        var request = URLRequest(url: url)
        request.timeoutInterval = commandTimeout + 30
        request.setValue("1", forHTTPHeaderField: "X-ZS-Agent")   // required by bridge.py
        if path == "/health" {
            request.httpMethod = "GET"
        } else {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        URLSession.shared.dataTask(with: request) { data, _, error in
            // Newer iOS SDKs want the reply to be sent from the main thread.
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            let failure = error.map { "bridge unreachable: \($0.localizedDescription)" }
            Task { @MainActor in
                if let failure = failure {
                    replyHandler(nil, failure)
                } else {
                    replyHandler(text, nil)
                }
            }
        }.resume()
    }
}

// ----------------------------------------------------------------------------
//  What the screen is doing right now
// ----------------------------------------------------------------------------
enum LoadPhase: Equatable {
    case loading                    // dark "Loading chat.deepseek.com…" card
    case checking                   // DeepSeek's security check is running
    case ready                      // real page is visible
    case slow                       // still loading after 25 s: bottom hint card
    case failed(String)             // page could not load: error + Retry button
    case stuck(title: String, message: String)   // blank / stuck: Reload button
}

// ----------------------------------------------------------------------------
//  Watches the web view: loading state, errors, security check, dead web
//  process, blank page. Also adds the agent scripts after a real page loads.
// ----------------------------------------------------------------------------
final class AgentController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var phase: LoadPhase = .loading

    weak var webView: WKWebView?
    private var slowTimer: DispatchWorkItem?
    private var wafTimer: DispatchWorkItem?
    private var blankWork: DispatchWorkItem?
    private var wafChallenge = false      // current page is DeepSeek's WAF check
    private var wafReloads = 0            // automatic retries of the WAF check
    private var autoReloads = 0           // automatic reloads of a blank page
    private var blankChecks = 0           // extra looks before a blank reload
    private let maxAutoReloads = 2

    /// All four agent scripts joined into one function wrapper. Built once.
    private static let agentSource: String = {
        var source = "(function(){\n"
        for name in SCRIPT_FILES {
            if let fileURL = Bundle.main.url(forResource: name, withExtension: "js"),
               let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                source += "\n;\n" + text
            } else {
                source += "\nconsole.error('DeepSeek Agent: missing \(name).js in the app bundle');\n"
            }
        }
        source += "\n})();\n"
        return source
    }()

    func attach(_ view: WKWebView) {
        webView = view
    }

    /// Called once, right before the first load.
    func beginLoading() {
        armSlowTimer()
    }

    // MARK: Timers and actions

    private func armSlowTimer() {
        slowTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.phase == .loading else { return }
            self.phase = .slow
        }
        slowTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    /// DeepSeek's security check should reload the page in a few seconds. If it
    /// does not, try again; after the retries, show a Reload card.
    private func armWAFTimer() {
        wafTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.phase == .checking, self.wafChallenge else { return }
            if self.wafReloads < self.maxAutoReloads {
                self.wafReloads += 1
                self.loadStart()
            } else {
                self.phase = .stuck(title: "Security check did not finish",
                                    message: "DeepSeek's security check is stuck. Tap Reload to try again. If it still fails, open DeepSeek in Safari to check your connection.")
            }
        }
        wafTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }

    private func cancelTimers() {
        slowTimer?.cancel()
        wafTimer?.cancel()
        blankWork?.cancel()
    }

    /// User tapped "Retry" or "Reload": start again from the start page.
    func retry() {
        wafReloads = 0
        autoReloads = 0
        blankChecks = 0
        loadStart()
    }

    private func loadStart() {
        guard let view = webView else { return }
        cancelTimers()
        wafChallenge = false
        if phase != .loading { phase = .loading }
        armSlowTimer()
        view.load(URLRequest(url: START_URL))
    }

    func openInSafari() {
        UIApplication.shared.open(START_URL)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            let action = (http.value(forHTTPHeaderField: "x-amzn-waf-action") ?? "").lowercased()
            if action == "challenge" {
                // AWS WAF security check: the answer is a blank page that solves
                // the check in JavaScript and then reloads itself. Show our card
                // instead of the blank page. A "captcha" answer shows a puzzle
                // that the user must see, so it is not covered.
                wafChallenge = true
                slowTimer?.cancel()
                blankWork?.cancel()
                if phase != .checking { phase = .checking }
                armWAFTimer()
            } else {
                if wafChallenge { wafReloads = 0 }
                wafChallenge = false
                wafTimer?.cancel()
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        cancelTimers()
        wafChallenge = false
        blankChecks = 0
        if phase != .loading { phase = .loading }
        armSlowTimer()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        slowTimer?.cancel()
        if wafChallenge {
            // The security check page finished loading. Keep the card; the page
            // will reload by itself when the check is done.
            if phase != .checking { phase = .checking }
            armWAFTimer()
            return
        }
        if phase != .ready { phase = .ready }
        injectAgent(into: webView)
        // Known iOS 26 problem: a freshly loaded WKWebView can stay blank until
        // it is loaded again. Look at the picture a moment later.
        scheduleBlankCheck(for: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // iOS killed the web process (low memory). Show the loading card and reload.
        cancelTimers()
        wafChallenge = false
        if phase != .loading { phase = .loading }
        armSlowTimer()
        webView.reload()
    }

    // target="_blank" links and window.open(): open them in this same web view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    private func handleFailure(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }   // frame load interrupted
        cancelTimers()
        wafChallenge = false
        phase = .failed(error.localizedDescription)
    }

    // MARK: Agent scripts

    /// Add the agent scripts to a real chat.deepseek.com page. This runs after the
    /// page has loaded, never on DeepSeek's security-check page.
    private func injectAgent(into view: WKWebView) {
        guard let host = view.url?.host, host == "deepseek.com" || host.hasSuffix(".deepseek.com") else { return }
        let world = WKContentWorld.world(name: AGENT_WORLD_NAME)
        view.evaluateJavaScript(AgentController.agentSource, in: nil, in: world) { _, error in
            if let error = error {
                print("DeepSeek Agent: script injection failed: \(error)")
            }
        }
    }

    // MARK: Blank page check

    private func scheduleBlankCheck(for webView: WKWebView, delay: Double = 3.0) {
        blankWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak webView] in
            guard let self = self, let view = webView, self.phase == .ready else { return }
            self.checkIfBlank(view)
        }
        blankWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkIfBlank(_ view: WKWebView) {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let options = WKSnapshotConfiguration()
        options.rect = view.bounds
        view.takeSnapshot(with: options) { [weak self, weak view] image, _ in
            DispatchQueue.main.async {
                guard let self = self, let view = view, let image = image else { return }
                guard self.phase == .ready else { return }
                if !AgentController.isBlank(image) {
                    // A normal picture: the page is fine.
                    self.autoReloads = 0
                    self.blankChecks = 0
                    return
                }
                // The picture is one flat colour. Ask the page if it has any text yet.
                view.evaluateJavaScript("(document.body && document.body.innerText || '').trim().length") { result, _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.phase == .ready else { return }
                        let textLength = (result as? NSNumber)?.intValue ?? -1
                        if textLength == 0 && self.blankChecks < 2 {
                            // Empty page that may still be starting (a slow phone or
                            // a slow network). Look again in a moment; do not reload yet.
                            self.blankChecks += 1
                            self.scheduleBlankCheck(for: view, delay: 2.5)
                            return
                        }
                        // Text exists but is not painted (WebKit freeze), or the page
                        // is still empty: a fresh load usually fixes it.
                        if self.autoReloads < self.maxAutoReloads {
                            self.autoReloads += 1
                            self.blankChecks = 0
                            if self.phase != .loading { self.phase = .loading }
                            self.armSlowTimer()
                            view.reload()
                        } else {
                            self.phase = .stuck(title: "The page stayed blank",
                                                message: "WebKit did not draw the page. Tap Reload to try again. If it stays blank, open DeepSeek in Safari to check that the app is not the cause.")
                        }
                    }
                }
            }
        }
    }

    /// A picture with one flat colour means nothing was drawn.
    private static func isBlank(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return false }
        let w = 16, h = 16
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var minLum = 255
        var maxLum = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let lum = (Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114) / 1000
            if lum < minLum { minLum = lum }
            if lum > maxLum { maxLum = lum }
        }
        return (maxLum - minLum) <= 6
    }
}

// ----------------------------------------------------------------------------
//  The screen: web view + status cards on top
// ----------------------------------------------------------------------------
struct AgentScreen: View {
    @StateObject private var controller = AgentController()

    private let bg = Color(red: 0.07, green: 0.09, blue: 0.14)
    private let card = Color(red: 0.11, green: 0.14, blue: 0.20)

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            AgentWebView(controller: controller)
            switch controller.phase {
            case .ready:
                EmptyView()
            case .loading:
                loadingCard
            case .checking:
                checkingCard
            case .slow:
                slowCard
            case .failed(let message):
                problemCard(title: "Could not open DeepSeek",
                            message: message,
                            primary: "Retry")
            case .stuck(let title, let message):
                problemCard(title: title, message: message, primary: "Reload")
            }
        }
    }

    private var loadingCard: some View {
        cardFrame {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.3)
            Text("Loading chat.deepseek.com…")
                .font(.system(size: 15))
                .foregroundColor(.white.opacity(0.75))
        }
    }

    private var checkingCard: some View {
        cardFrame {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.3)
            Text("Checking your browser with DeepSeek…")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            Text("This is DeepSeek's security check. It takes a few seconds.")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.6))
                .multilineTextAlignment(.center)
        }
    }

    private func cardFrame<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 14) {
            Text("DeepSeek Agent")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.white)
            content()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(bg)
    }

    private var slowCard: some View {
        VStack {
            Spacer()
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Still loading…")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                }
                Text("Check your internet connection. DeepSeek can also be slow or blocked on some networks.")
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    actionButton("Reload", primary: false) { controller.retry() }
                    actionButton("Open in Safari", primary: false) { controller.openInSafari() }
                }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16).fill(card))
            .padding()
        }
    }

    private func problemCard(title: String, message: String, primary: String) -> some View {
        VStack(spacing: 14) {
            Text("DeepSeek Agent")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(0.6))
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            VStack(spacing: 10) {
                actionButton(primary, primary: true) { controller.retry() }
                actionButton("Open in Safari", primary: false) { controller.openInSafari() }
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(bg)
    }

    private func actionButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white)
                .frame(minWidth: 150)
                .padding(.vertical, 12)
                .padding(.horizontal, 18)
                .background(RoundedRectangle(cornerRadius: 12)
                    .fill(primary ? Color(red: 0.04, green: 0.52, blue: 1.0) : Color.white.opacity(0.15)))
        }
        .buttonStyle(.plain)
    }
}

// ----------------------------------------------------------------------------
//  The web view
// ----------------------------------------------------------------------------
struct AgentWebView: UIViewRepresentable {
    let controller: AgentController

    func makeUIView(context: Context) -> WKWebView {
        // A private world for our scripts: the DeepSeek page's own JavaScript
        // cannot see them or call the bridge. The scripts are added later, in
        // controller.injectAgent(), after a real page has loaded.
        let world = WKContentWorld.world(name: AGENT_WORLD_NAME)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()   // keeps you logged in
        config.allowsInlineMediaPlayback = true
        config.userContentController.addScriptMessageHandler(BridgeHandler(), contentWorld: world, name: "zsBridge")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = safariUserAgent()
        webView.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.14, alpha: 1.0)
        webView.isOpaque = true
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = controller
        webView.uiDelegate = controller
        if #available(iOS 16.4, *) { webView.isInspectable = true }   // Safari Web Inspector from a Mac
        controller.attach(webView)
        controller.beginLoading()
        webView.load(URLRequest(url: START_URL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
