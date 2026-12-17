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
//   - If loading fails, it shows the error and a Retry button.
//   - If WebKit draws a blank page (known iOS 26 problem), it reloads by itself.
//   - If the web process is killed by iOS, it reloads by itself.
//   - If the page is still blank after 2 reloads, it shows a Reload button.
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

/// Makes DeepSeek see a normal iPhone Safari instead of a bare "embedded web view".
let USER_AGENT = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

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
    case loading              // show the dark loading card
    case ready                // page is drawn; show the web page only
    case slow                 // still loading after 25 s: show a small hint card
    case failed(String)       // page could not load: show the error + Retry
    case blank                // page is still blank after reloads: show Reload
}

// ----------------------------------------------------------------------------
//  Watches the web view: loading state, errors, dead web process, blank page.
// ----------------------------------------------------------------------------
final class AgentController: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var phase: LoadPhase = .loading

    weak var webView: WKWebView?
    private var slowTimer: DispatchWorkItem?
    private var blankCheckWork: DispatchWorkItem?
    private var autoReloads = 0
    private let maxAutoReloads = 2

    func attach(_ view: WKWebView) {
        webView = view
    }

    /// Called once, right before the first load.
    func beginLoading() {
        armSlowTimer()
    }

    private func armSlowTimer() {
        slowTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.phase == .loading else { return }
            self.phase = .slow
        }
        slowTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func cancelTimers() {
        slowTimer?.cancel()
        blankCheckWork?.cancel()
    }

    /// User tapped "Retry": go back to the start page.
    func retry() {
        guard let view = webView else { return }
        cancelTimers()
        autoReloads = 0
        phase = .loading
        armSlowTimer()
        view.load(URLRequest(url: START_URL))
    }

    /// User tapped "Reload": a fresh navigation clears a blank page.
    func reloadNow() {
        guard let view = webView else { return }
        cancelTimers()
        phase = .loading
        armSlowTimer()
        view.reload()
    }

    func openInSafari() {
        UIApplication.shared.open(START_URL)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if phase != .loading {
            phase = .loading
        }
        armSlowTimer()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        slowTimer?.cancel()
        if phase != .ready {
            phase = .ready
        }
        // Known iOS 26 problem: a freshly loaded WKWebView can stay blank until
        // it is loaded again. Look at the picture a moment later and reload if
        // nothing was drawn.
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
        phase = .loading
        armSlowTimer()
        webView.reload()
    }

    private func handleFailure(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }   // frame load interrupted
        slowTimer?.cancel()
        phase = .failed(error.localizedDescription)
    }

    private func scheduleBlankCheck(for webView: WKWebView) {
        blankCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak webView] in
            guard let self = self, let view = webView, self.phase == .ready else { return }
            self.checkIfBlank(view)
        }
        blankCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    private func checkIfBlank(_ view: WKWebView) {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let options = WKSnapshotConfiguration()
        options.rect = view.bounds
        view.takeSnapshot(with: options) { [weak self, weak view] image, error in
            DispatchQueue.main.async {
                guard let self = self, let view = view, error == nil, let image = image else { return }
                guard self.phase == .ready else { return }
                guard AgentController.isBlank(image) else {
                    self.autoReloads = 0
                    return
                }
                if self.autoReloads < self.maxAutoReloads {
                    self.autoReloads += 1
                    self.phase = .loading
                    self.armSlowTimer()
                    view.reload()
                } else {
                    self.phase = .blank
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
            case .slow:
                slowCard
            case .failed(let message):
                problemCard(title: "Could not open DeepSeek",
                            message: message,
                            primary: "Retry")
            case .blank:
                problemCard(title: "The page stayed blank",
                            message: "WebKit did not draw the page. Tap Reload to try again. If it stays blank, open DeepSeek in Safari to check that the app is not the cause.",
                            primary: "Reload")
            }
        }
    }

    private var loadingCard: some View {
        VStack(spacing: 14) {
            Text("DeepSeek Agent")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.white)
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.3)
            Text("Loading chat.deepseek.com…")
                .font(.system(size: 15))
                .foregroundColor(.white.opacity(0.75))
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
                    actionButton("Reload", primary: false) { controller.reloadNow() }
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
        // A private "world" for our scripts: the DeepSeek page's own JavaScript
        // cannot see them or call the bridge.
        let world = WKContentWorld.world(name: "deepseek-agent")

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore.default()   // keeps you logged in
        config.allowsInlineMediaPlayback = true

        let userContent = config.userContentController
        userContent.addScriptMessageHandler(BridgeHandler(), contentWorld: world, name: "zsBridge")

        // Join the four script files into one script and inject it into the page.
        var source = ""
        for name in SCRIPT_FILES {
            if let fileURL = Bundle.main.url(forResource: name, withExtension: "js"),
               let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                source += "\n;\n" + text
            } else {
                source += "\nconsole.error('DeepSeek Agent: missing \(name).js in the app bundle');\n"
            }
        }
        userContent.addUserScript(WKUserScript(source: source,
                                               injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true,
                                               in: world))

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = USER_AGENT
        webView.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.14, alpha: 1.0)
        webView.isOpaque = true
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = controller
        if #available(iOS 16.4, *) { webView.isInspectable = true }   // Safari Web Inspector from a Mac
        controller.attach(webView)
        controller.beginLoading()
        webView.load(URLRequest(url: START_URL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
