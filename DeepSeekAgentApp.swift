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
//  Things you may want to edit are in the "SETTINGS" block right below.
// =============================================================================
import SwiftUI
import WebKit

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
let USER_AGENT_SUFFIX = "Version/17.0 Mobile/15E148 Safari/604.1"

// ----------------------------------------------------------------------------
//  App entry point
// ----------------------------------------------------------------------------
@main
struct DeepSeekAgentApp: App {
    var body: some Scene {
        WindowGroup {
            AgentWebView()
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
//  The web view
// ----------------------------------------------------------------------------
struct AgentWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        // A private "world" for our scripts: the DeepSeek page's own JavaScript
        // cannot see them or call the bridge.
        let world = WKContentWorld.world(name: "deepseek-agent")

        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = USER_AGENT_SUFFIX
        config.websiteDataStore = WKWebsiteDataStore.default()   // keeps you logged in
        config.allowsInlineMediaPlayback = true

        let controller = config.userContentController
        controller.addScriptMessageHandler(BridgeHandler(), contentWorld: world, name: "zsBridge")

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
        controller.addUserScript(WKUserScript(source: source,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true,
                                              in: world))

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        if #available(iOS 16.4, *) { webView.isInspectable = true }   // Safari Web Inspector from a Mac
        webView.load(URLRequest(url: START_URL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
