// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  LoginPersistence.swift  -  saves the DeepSeek web login (cookies and local
//  storage) securely, so an IPA update does not force the user to log in again.
// -----------------------------------------------------------------------------
//  Primary store: iOS Keychain (generic password). Fallback: a private file in
//  Application Support with mode 0600, for sideloaders without a Keychain
//  entitlement (for example LiveContainer).
//  The data is restored into the web view's cookie store before the first load,
//  and local storage is restored by a script injected at document start.
// =============================================================================

import Foundation
import WebKit
import UIKit
import Security

// --------------------------------------------------------------------------- 
//  Secure store for the saved login (Keychain + file fallback)
// ---------------------------------------------------------------------------
enum DeepSeekLoginStore {
    private static let account = "deepseek-login"
    private static var service: String {
        (Bundle.main.bundleIdentifier ?? "com.deepseekagent.app") + ".login"
    }
    private static var fallbackURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("deepseek-login.bin")
    }

    private struct Payload: Codable {
        let cookies: Data
        let localStorage: [String: String]
    }

    /// Loads the saved login, or nil if nothing is saved.
    static func load() -> (cookies: [HTTPCookie], localStorage: [String: String])? {
        var data: Data?
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let d = item as? Data {
            data = d
        }
        if data == nil, let d = try? Data(contentsOf: fallbackURL) {
            data = d
        }
        guard let d = data,
              let payload = try? JSONDecoder().decode(Payload.self, from: d),
              let cookies = try? NSKeyedUnarchiver.unarchiveTopLevelObjectWithData(payload.cookies) as? [HTTPCookie] else {
            return nil
        }
        return (cookies, payload.localStorage)
    }

    /// Saves the login. Overwrites any previous value.
    static func save(cookies: [HTTPCookie], localStorage: [String: String]) {
        guard let cookiesData = try? NSKeyedArchiver.archivedData(withRootObject: cookies,
                                                                 requiringSecureCoding: false) else { return }
        let payload = Payload(cookies: cookiesData, localStorage: localStorage)
        guard let data = try? JSONEncoder().encode(payload) else { return }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        if SecItemAdd(addQuery as CFDictionary, nil) != errSecSuccess {
            // LiveContainer / missing entitlement: fall back to a private file.
            try? FileManager.default.createDirectory(at: fallbackURL.deletingLastPathComponent(),
                                                      withIntermediateDirectories: true)
            try? data.write(to: fallbackURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: fallbackURL.path)
        }
    }

    /// Removes any saved login.
    static func clear() {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)
        try? FileManager.default.removeItem(at: fallbackURL)
    }
}

// --------------------------------------------------------------------------- 
//  Convenience helpers used by the app and the web view
// ---------------------------------------------------------------------------
enum DeepSeekLoginPersistence {
    /// Restores saved cookies into the given data store, then calls completion.
    static func restoreCookies(into dataStore: WKWebsiteDataStore,
                              completion: @escaping () -> Void) {
        guard let saved = DeepSeekLoginStore.load(), !saved.cookies.isEmpty else {
            completion()
            return
        }
        let store = dataStore.httpCookieStore
        let group = DispatchGroup()
        for cookie in saved.cookies {
            group.enter()
            store.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main) { completion() }
    }

    /// A user script that restores saved local storage before the page runs.
    static func localStorageRestoreScript() -> String? {
        guard let saved = DeepSeekLoginStore.load(), !saved.localStorage.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: saved.localStorage),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return """
        (function(){
          try {
            var items = \(json);
            for (var k in items) {
              if (Object.prototype.hasOwnProperty.call(items, k)) {
                window.localStorage.setItem(k, items[k]);
              }
            }
          } catch (e) {}
        })();
        """
    }

    /// Saves the current DeepSeek login (cookies + local storage).
    static func save(from webView: WKWebView) {
        guard let host = webView.url?.host, host.contains("deepseek") else { return }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { cookies in
            DispatchQueue.main.async {
                let relevant = cookies.filter { $0.domain.lowercased().contains("deepseek") }
                webView.evaluateJavaScript("JSON.stringify(Object.assign({}, window.localStorage))") { result, _ in
                    var localStorage: [String: String] = [:]
                    if let str = result as? String,
                       let data = str.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                        localStorage = obj
                    }
                    DeepSeekLoginStore.save(cookies: relevant, localStorage: localStorage)
                }
            }
        }
    }

    /// Saves using the active web view, if any.
    static func saveNow() {
        if let webView = daActiveWebView {
            save(from: webView)
        }
    }

    /// Starts automatic saving on background and on a timer.
    static func startObserving() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            saveNow()
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            saveNow()
        }
        Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            saveNow()
        }
    }
}
