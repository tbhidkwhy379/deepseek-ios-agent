// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  LinuxRuntimeManager.swift  -  runs embedded iSH (Alpine Linux) in the app.
// -----------------------------------------------------------------------------
//  - Copies the bundled Alpine rootfs (built by scripts/build_rootfs.sh) into
//    the app's Application Support folder on first launch.
//  - Boots the vendored iSH kernel with ISHHost and an inlined da_bridge.py.
//  - Mounts Documents/workspace as /workspace, so the Linux shell, the app's
//    Files folder and the Python bridge all share one working directory.
//  - Streams console output into `log` for the Runtime log view in the agent
//    settings panel, and exposes runShell(command:) for shell commands.
//  - Keeps the GitHub access token in the iOS Keychain and sends it only to
//    the local bridge (which uses it for /github and hides it from output).
// =============================================================================
import Foundation
import Combine
import Security
import UIKit

// ---------------------------------------------------------------------------
//  GitHub token storage (iOS Keychain)
// ---------------------------------------------------------------------------
enum GitHubTokenStore {
    private static let account = "access-token"
    private static var service: String {
        (Bundle.main.bundleIdentifier ?? "com.deepseekagent.app") + ".github"
    }
    private static var fallbackURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("github-token.txt")
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let token = String(data: data, encoding: .utf8), !token.isEmpty {
            return token
        }
        // LiveContainer or a missing Keychain entitlement: use a private file.
        if let data = try? Data(contentsOf: fallbackURL),
           let token = String(data: data, encoding: .utf8), !token.isEmpty {
            return token
        }
        return nil
    }

    static func save(_ token: String?) {
        SecItemDelete(baseQuery as CFDictionary)
        let value = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = value, !value.isEmpty, let data = value.data(using: .utf8) {
            var query = baseQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            if SecItemAdd(query as CFDictionary, nil) != errSecSuccess {
                try? FileManager.default.createDirectory(at: fallbackURL.deletingLastPathComponent(),
                                                          withIntermediateDirectories: true)
                try? data.write(to: fallbackURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL.path)
            }
        } else {
            try? FileManager.default.removeItem(at: fallbackURL)
        }
    }
}

// ---------------------------------------------------------------------------
//  Linux runtime manager
// ---------------------------------------------------------------------------
final class LinuxRuntimeManager: ObservableObject {
    static let shared = LinuxRuntimeManager()

    enum State: Equatable {
        case idle
        case preparing
        case booting
        case ready
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "Not started"
            case .preparing: return "Preparing Alpine Linux files…"
            case .booting: return "Booting Alpine Linux… (first start installs packages)"
            case .ready: return "Linux ready"
            case .failed(let reason): return "Linux failed: \(reason)"
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var log: String = ""

    private let maxLogCharacters = 48_000
    private var started = false
    private var healthPollsLeft = 0
    private var observers: [NSObjectProtocol] = []
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTaskGeneration = 0
    private var wasInBackground = false
    private var socketsSaved = false
    private var backgroundWatchdog: Timer?
    private var watchdogGeneration = 0
    private var recoveryInFlight = false
    private var recoveryWaiters: [([String: Any]) -> Void] = []
    private var recoveryAttempt = 0
    private var recoveryGeneration = 0
    private var events: [String] = []

    /// Adds one timestamped lifecycle event for the Copy diagnostics button.
    private func note(_ event: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        events.append("\(formatter.string(from: Date())) \(event)")
        if events.count > 120 { events.removeFirst(events.count - 120) }
    }

    private init() {
        da_ish_set_log_handler { [weak self] text in
            self?.appendLog(text ?? "")
        }
        da_ish_set_exit_handler { [weak self] code in
            guard let self = self else { return }
            if case .failed = self.state { return }
            self.state = .failed("Linux stopped with code \(code). Reopen the app to try again.")
            self.appendLog("\n[linux] The guest stopped. Reopen the app to start it again.\n")
        }
        // iOS removes the app's listening sockets only when it suspends the
        // app. Keep the whole runtime alive in the background while iOS allows
        // it, and with location mode keep it alive with no time limit.
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.appDidEnterBackground()
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                        object: nil, queue: .main) { [weak self] _ in
            self?.appDidReturnToForeground()
        })
    }

    // MARK: - Background / foreground lifecycle

    private var backgroundMode: String {
        UserDefaults.standard.string(forKey: "daBackgroundMode") ?? "off"
    }

    private func appDidEnterBackground() {
        guard !wasInBackground else { return }
        wasInBackground = true
        // Do not suspend iSH here. Keep the whole app and bridge running.
        // Location mode keeps the app alive with no time limit. Without it,
        // iOS gives us a short background time; save sockets only when it ends.
        beginBackgroundTask()
        startBackgroundWatchdog()
        if backgroundMode == "location" {
            note("background entered (mode: \(backgroundMode))")
            appendLog("[linux] App in background. Location mode keeps the app and bridge running.\n")
        } else {
            note("background entered (mode: off)")
            appendLog("[linux] App in background. Keeping the app and bridge alive while iOS allows it.\n")
        }
    }

    private func appDidReturnToForeground() {
        guard wasInBackground else { return }
        wasInBackground = false
        stopBackgroundWatchdog()
        endBackgroundTask()
        if socketsSaved {
            da_ish_on_resume()
            socketsSaved = false
            note("foreground returned; sockets reopened")
        } else {
            note("foreground returned")
        }
        appendLog("[linux] App is back. Checking the bridge…\n")
        recoverBridge { _ in }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTaskGeneration &+= 1
        let generation = backgroundTaskGeneration
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DeepSeekAgentRuntime") { [weak self] in
            DispatchQueue.main.async { self?.backgroundTimeExpired(generation: generation) }
        }
    }

    private func backgroundTimeExpired(generation: Int) {
        guard generation == backgroundTaskGeneration, backgroundTask != .invalid else { return }
        endBackgroundTask()
        // Location updates keep the app alive after the short background task
        // ends, so do not suspend iSH in that mode.
        guard wasInBackground, backgroundMode != "location", da_ish_is_running() else { return }
        stopBackgroundWatchdog()
        cancelRecovery()
        note("background time expired")
        if !socketsSaved {
            da_ish_on_suspend()
            socketsSaved = true
            note("bridge sockets saved")
            appendLog("[linux] Background time ended. Bridge sockets saved until the app returns.\n")
        }
    }

    private func endBackgroundTask() {
        backgroundTaskGeneration &+= 1
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    /// Checks the bridge while the app is in the background. If the bridge
    /// stops answering, reopen iSH sockets and recover it without waiting for
    /// the app to return to the foreground.
    private func startBackgroundWatchdog() {
        stopBackgroundWatchdog()
        let generation = watchdogGeneration
        let timer = Timer(timeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.checkBridgeInBackground(generation: generation)
        }
        RunLoop.main.add(timer, forMode: .common)
        backgroundWatchdog = timer
    }

    private func stopBackgroundWatchdog() {
        watchdogGeneration &+= 1
        backgroundWatchdog?.invalidate()
        backgroundWatchdog = nil
    }

    private func checkBridgeInBackground(generation: Int) {
        guard wasInBackground, generation == watchdogGeneration, da_ish_is_running() else { return }
        probeHealth { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self, !ok,
                      self.wasInBackground,
                      generation == self.watchdogGeneration,
                      da_ish_is_running() else { return }
                self.note("watchdog: bridge probe failed")
                if self.socketsSaved {
                    da_ish_on_resume()
                    self.socketsSaved = false
                    self.note("watchdog: sockets reopened")
                }
                self.recoverBridge { _ in }
            }
        }
    }

    /// Checks the embedded bridge and tries to recover it after backgrounding.
    /// Runs one recovery at a time on the main thread, so a late watchdog
    /// probe cannot resume sockets after the app suspended them.
    func recoverBridge(completion: @escaping ([String: Any]) -> Void) {
        if Thread.isMainThread {
            requestRecovery(completion: completion)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.requestRecovery(completion: completion)
            }
        }
    }

    private func requestRecovery(completion: @escaping ([String: Any]) -> Void) {
        recoveryWaiters.append(completion)
        guard !recoveryInFlight else { return }
        recoveryInFlight = true
        recoveryAttempt = 0
        recoveryGeneration &+= 1
        note("recovery requested")
        attemptRecovery(generation: recoveryGeneration)
    }

    private func attemptRecovery(generation: Int) {
        guard recoveryInFlight, generation == recoveryGeneration else { return }
        probeHealth { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self, self.recoveryInFlight,
                      generation == self.recoveryGeneration else { return }
                if ok {
                    let message = self.recoveryAttempt == 0
                        ? "Bridge is ready again on 127.0.0.1:8765."
                        : "Bridge recovered on 127.0.0.1:8765."
                    self.note("recovery ok\(self.recoveryAttempt > 0 ? " after retries" : "") (attempt \(self.recoveryAttempt))")
                    self.markBridgeReadyIfNeeded(message)
                    self.finishRecovery(ok: true)
                    return
                }
                if self.recoveryAttempt >= 4 {
                    if da_ish_is_running() {
                        da_ish_on_resume()
                    }
                    self.note("recovery failed after \(self.recoveryAttempt) retries")
                    self.finishRecovery(ok: false)
                    return
                }
                self.recoveryAttempt += 1
                self.note("recovery retry \(self.recoveryAttempt): reopening sockets")
                if da_ish_is_running() {
                    da_ish_on_resume()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    self?.attemptRecovery(generation: generation)
                }
            }
        }
    }

    private func finishRecovery(ok: Bool) {
        recoveryInFlight = false
        let waiters = recoveryWaiters
        recoveryWaiters = []
        let reply: [String: Any] = ["ok": ok, "state": state.label, "log": log]
        for waiter in waiters { waiter(reply) }
    }

    private func cancelRecovery() {
        if recoveryInFlight { note("recovery cancelled") }
        recoveryGeneration &+= 1
        recoveryInFlight = false
        let waiters = recoveryWaiters
        recoveryWaiters = []
        let reply: [String: Any] = ["ok": false, "state": state.label, "log": log]
        for waiter in waiters { waiter(reply) }
    }

    private func markBridgeReadyIfNeeded(_ message: String) {
        guard da_ish_is_running() else { return }
        if state != .ready {
            state = .ready
            appendLogOnMain("[linux] \(message)\n")
            pushSavedToken()
        }
    }

    private func probeHealth(completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: BRIDGE_URL + "/health") else {
            completion(false)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        request.setValue("1", forHTTPHeaderField: "X-DA-Agent")
        URLSession.shared.dataTask(with: request) { data, _, error in
            if error == nil, let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["ok"] as? Bool) == true {
                completion(true)
            } else {
                completion(false)
            }
        }.resume()
    }

    /// Host folder shared with the Linux guest at /workspace and with Files.
    var workspaceURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("workspace", isDirectory: true)
    }

    /// Host folder that holds meta.db and data/ for the fakefs root.
    var rootfsURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("ISH", isDirectory: true)
            .appendingPathComponent("rootfs", isDirectory: true)
    }

    /// Starts the Linux runtime once. Safe to call more than once.
    func start() {
        DispatchQueue.main.async {
            guard !self.started else { return }
            self.started = true
            self.state = .preparing
            self.appendLog("[linux] Preparing embedded iSH (Alpine Linux)…\n")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.boot()
            }
        }
    }

    // MARK: - Preparation

    private func boot() {
        do {
            try prepareRootfs()
        } catch {
            finish(.failed(error.localizedDescription), log: "[linux] \(error.localizedDescription)\n")
            return
        }

        let bridgeURL = DAUpdater.overrideFile("da_bridge.py")
            ?? Bundle.main.url(forResource: "da_bridge", withExtension: "py")
        guard let bridgeURL = bridgeURL,
              let bridgeSource = try? String(contentsOf: bridgeURL, encoding: .utf8) else {
            finish(.failed("da_bridge.py is missing from the app bundle"), log: "")
            return
        }

        let workspace = workspaceURL
        let dataPath = rootfsURL.appendingPathComponent("data", isDirectory: true).path
        let command = makeBootCommand(bridgeSource: bridgeSource)

        appendLog("[linux] Booting iSH kernel…\n")
        let rc: Int32 = dataPath.withCString { dataC in
            workspace.path.withCString { workspaceC in
                command.withCString { commandC in
                    da_ish_start(dataC, workspaceC, commandC)
                }
            }
        }
        guard rc == 0 else {
            let reason = String(cString: da_ish_last_error())
            finish(.failed(reason.isEmpty ? "iSH kernel did not start (code \(rc))" : reason), log: "")
            return
        }

        DispatchQueue.main.async {
            guard case .preparing = self.state else { return }
            self.state = .booting
        }
        healthPollsLeft = 1800   // 30 minutes at 1 s: first apk install can be slow
        pollHealth()
    }

    private func prepareRootfs() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workspaceURL, withIntermediateDirectories: true)

        let dataURL = rootfsURL.appendingPathComponent("data", isDirectory: true)
        let metaURL = rootfsURL.appendingPathComponent("meta.db")
        if fm.fileExists(atPath: metaURL.path) && fm.fileExists(atPath: dataURL.path) {
            return
        }

        // The build workflow bundles ish-rootfs/base (meta.db + data/) as a folder reference.
        let resources = Bundle.main.resourceURL ?? URL(fileURLWithPath: Bundle.main.bundlePath)
        let bundled = resources.appendingPathComponent("ish-rootfs", isDirectory: true)
            .appendingPathComponent("base", isDirectory: true)
        guard fm.fileExists(atPath: bundled.appendingPathComponent("meta.db").path),
              fm.fileExists(atPath: bundled.appendingPathComponent("data").path) else {
            throw NSError(domain: "LinuxRuntime", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The Alpine rootfs is missing from this build. Run scripts/build_rootfs.sh before building the app."
            ])
        }

        let parent = rootfsURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent("rootfs.copying", isDirectory: true)
        try? fm.removeItem(at: staging)
        try? fm.removeItem(at: rootfsURL)
        try fm.copyItem(at: bundled, to: staging)
        try fm.moveItem(at: staging, to: rootfsURL)
    }

    /// The shell command passed to `/bin/sh -c`. The complete da_bridge.py source
    /// is inlined in a heredoc, so the runtime never looks for da_bridge.py on disk.
    private func makeBootCommand(bridgeSource: String) -> String {
        let bridgeBase64 = Data(bridgeSource.utf8).base64EncodedString()
        var lines: [String] = []
        lines.append("export DA_WORKSPACE=/workspace DA_PORT=8765 DA_HOST=127.0.0.1")
        lines.append("export DA_GITHUB_TOKEN_FILE=/root/.github_token DA_EMBEDDED_ISH=1")
        lines.append("echo '[linux] Embedded iSH booted. Workspace: /workspace'")
        lines.append("if [ ! -f /root/.da_agent_ready ]; then")
        lines.append("  echo '[linux] First start: installing git, nodejs, npm, python3, py3-pip, ca-certificates, curl…'")
        lines.append("  tries=0")
        lines.append("  while [ \"$tries\" -lt 20 ]; do")
        lines.append("    if apk update && apk add --no-cache git nodejs npm python3 py3-pip ca-certificates curl; then")
        lines.append("      break")
        lines.append("    fi")
        lines.append("    tries=$((tries + 1))")
        lines.append("    echo \"[linux] apk failed (try $tries). Check the network; retry in 3 seconds…\"")
        lines.append("    sleep 3")
        lines.append("  done")
        lines.append("  if command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1 && command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then")
        lines.append("    # github-cli is optional and lives in the community repo; try it without failing the install")
        lines.append("    apk add --no-cache github-cli 2>/dev/null || true")
        lines.append("    touch /root/.da_agent_ready")
        lines.append("  fi")
        lines.append("fi")
        lines.append("mkdir -p /etc /root")
        lines.append("if /usr/bin/pip3 --version 2>/dev/null | awk '{split($2,a,\".\"); exit !(a[1]>=23)}'; then printf '[global]\\nbreak-system-packages = true\\n' > /etc/pip.conf; fi")
        lines.append("if [ -x /usr/bin/pip3 ] && [ ! -e /usr/bin/pip ]; then ln -sf /usr/bin/pip3 /usr/bin/pip; fi")
        lines.append("if ! grep -q '^nameserver' /etc/resolv.conf 2>/dev/null; then")
        lines.append("  printf 'nameserver 1.1.1.1\\nnameserver 8.8.8.8\\n' > /etc/resolv.conf")
        lines.append("fi")
        lines.append("if command -v python3 >/dev/null 2>&1; then")
        lines.append("  echo '[linux] Starting da_bridge.py on 127.0.0.1:8765…'")
        lines.append("  exec python3 -c \"import base64,sys; print('[linux] Python', sys.version.split()[0], 'started', flush=True); exec(compile(base64.b64decode('\(bridgeBase64)'),'da_bridge.py','exec'))\"")
        lines.append("fi")
        lines.append("echo '[linux] python3 is not installed yet. Keep the app open and connected, then reopen it.'")
        lines.append("while true; do sleep 60; done")
        return lines.joined(separator: "\n")
    }

    // MARK: - Health / readiness

    private func pollHealth() {
        guard state == .booting || state == .preparing else { return }
        guard healthPollsLeft > 0 else {
            finish(.failed("The Linux bridge did not answer in time. Look at Runtime log, then reopen the app."), log: "")
            return
        }
        healthPollsLeft -= 1

        guard let url = URL(string: BRIDGE_URL + "/health") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        request.setValue("1", forHTTPHeaderField: "X-DA-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self else { return }
            if error == nil, let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (json["ok"] as? Bool) == true {
                DispatchQueue.main.async {
                    guard self.state == .preparing || self.state == .booting else { return }
                    self.state = .ready
                    self.appendLog("[linux] Bridge is ready on 127.0.0.1:8765.\n")
                    self.pushSavedToken()
                }
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.pollHealth()
            }
        }.resume()
    }

    // MARK: - Runtime log

    private func appendLog(_ text: String) {
        if Thread.isMainThread {
            appendLogOnMain(text)
        } else {
            DispatchQueue.main.async { [weak self] in self?.appendLogOnMain(text) }
        }
    }

    private func appendLogOnMain(_ text: String) {
        // Also send boot messages to the system log so simulator tests and
        // device diagnostics can see them without opening the settings panel.
        NSLog("[linux] %@", text)
        log += text
        if log.count > maxLogCharacters {
            log = String(log.suffix(maxLogCharacters))
        }
    }

    private func finish(_ newState: State, log text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.state = newState
            if !text.isEmpty { self.appendLogOnMain(text) }
        }
    }

    // MARK: - Commands

    /// Runs one shell command in the Linux guest through the local bridge.
    /// The result is the same [EXIT_CODE]/[STDOUT]/[STDERR] text the agent uses.
    func runShell(command: String, timeout: Int = 120,
                  completion: @escaping (String) -> Void) {
        postJSON(baseURL: BRIDGE_URL, path: "/run",
                 body: ["cmd": "linux", "arg": command, "timeout": timeout],
                 timeout: TimeInterval(timeout + 30)) { text, error in
            if let error = error {
                completion("[EXIT_CODE]\n2\n[STDOUT]\n\n[STDERR]\nLinux bridge unavailable: \(error)\n")
            } else {
                completion(text ?? "")
            }
        }
    }

    // MARK: - Token

    /// Saves or clears the GitHub token, then sends it to whichever local bridge is up.
    func setGitHubToken(_ raw: String, completion: @escaping (String) -> Void) {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        GitHubTokenStore.save(token.isEmpty ? nil : token)
        let body = ["token": token]
        // Prefer the embedded iSH bridge (8765); also update the in-app bridge (8766).
        pushToken(body: body, baseURL: BRIDGE_URL) { [weak self] okPrimary in
            self?.pushToken(body: body, baseURL: INAPP_BRIDGE_URL) { okFallback in
                DispatchQueue.main.async {
                    if token.isEmpty {
                        completion("GitHub token cleared.")
                    } else if okPrimary || okFallback {
                        completion("GitHub token saved. /github can now use it.")
                    } else {
                        completion("GitHub token saved on this phone. It will be sent when the Linux bridge is ready.")
                    }
                }
            }
        }
    }

    func hasGitHubToken() -> Bool {
        return GitHubTokenStore.load() != nil
    }

    /// Sends the saved token to the Linux bridge after it becomes ready.
    private func pushSavedToken() {
        guard let token = GitHubTokenStore.load(), !token.isEmpty else { return }
        pushToken(body: ["token": token], baseURL: BRIDGE_URL) { _ in }
    }

    private func pushToken(body: [String: String], baseURL: String,
                           completion: @escaping (Bool) -> Void) {
        postJSON(baseURL: baseURL, path: "/token", body: body, timeout: 8) { _, error in
            completion(error == nil)
        }
    }

    private func postJSON(baseURL: String, path: String, body: [String: Any],
                          timeout: TimeInterval,
                          completion: @escaping (String?, String?) -> Void) {
        guard let url = URL(string: baseURL + path) else {
            completion(nil, "bad local bridge address")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("1", forHTTPHeaderField: "X-DA-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error = error {
                completion(nil, error.localizedDescription)
                return
            }
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            completion(text, nil)
        }.resume()
    }

    // MARK: - Status for the web UI

    func status() -> [String: Any] {
        let info = Bundle.main.infoDictionary
        return [
            "state": state.label,
            "log": log,
            "bridge": BRIDGE_URL,
            "workspace": workspaceURL.path,
            "running": da_ish_is_running(),
            "tokenSaved": hasGitHubToken(),
            "appVersion": info?["CFBundleShortVersionString"] as? String ?? "?",
            "build": info?["CFBundleVersion"] as? String ?? "?",
            "backgroundMode": backgroundMode,
            "inBackground": wasInBackground,
            "socketsSaved": socketsSaved,
            "watchdogActive": backgroundWatchdog != nil,
            "recoveryInFlight": recoveryInFlight,
            "events": events,
        ]
    }
}
