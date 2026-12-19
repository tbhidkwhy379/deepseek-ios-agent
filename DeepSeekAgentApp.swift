// SPDX-License-Identifier: GPL-3.0-or-later
// =============================================================================
//  DeepSeekAgentApp.swift  -  a tiny iPhone app = a web browser that only opens
//  chat.deepseek.com and runs the agent scripts (config/parser/deepseek/main.js)
//  inside it.
// -----------------------------------------------------------------------------
//  Why Swift is needed at all: a web page loaded from https:// is NOT allowed
//  to talk to http://127.0.0.1 (the bridge) directly. So the page asks this app
//  (message "daBridge") and the app talks to da_bridge.py for it.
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
//  Crash report: if the app crashes, it saves the reason (the signal, any
//  uncaught exception, and the last log messages) to a file. On the next
//  launch, the app shows that reason in a card on the screen.
//
//  Things you may want to edit are in the "SETTINGS" block right below.
// =============================================================================
import SwiftUI
import WebKit
import UIKit
import Darwin
import AVFoundation
import CoreLocation

// ----------------------------------------------------------------------------
//  SETTINGS
// ----------------------------------------------------------------------------
/// The page the app opens.
let START_URL = URL(string: "https://chat.deepseek.com/")!

/// Where da_bridge.py listens in the iSH app. KEEP IN SYNC with BRIDGE_URL in config.js.
/// 127.0.0.1 = this iPhone (bridge running inside the iSH app).
let BRIDGE_URL = "http://127.0.0.1:8765"

/// Where the in-app Python bridge listens (da_bridge.py started by this app with
/// Python 3 built into the app; it runs /py code). KEEP IN SYNC with da_bridge.py.
let INAPP_BRIDGE_URL = "http://127.0.0.1:8766"

/// The only bridge addresses the web page may use (safety: a web page cannot
/// make this app call anything else).
let ALLOWED_PATHS: Set<String> = ["/run", "/cancel", "/health", "/file", "/clear"]

/// The agent scripts, injected in THIS order (each is a file in the app bundle).
let SCRIPT_FILES = ["config", "parser", "deepseek", "main"]

/// Private JavaScript world for the agent scripts. The page's own JavaScript
/// cannot see them, and they cannot see the page's variables.
let AGENT_WORLD_NAME = "deepseek-agent"

/// The active web view (used to send updater progress to the page).
weak var daActiveWebView: WKWebView?

/// A normal iPhone Safari user agent. Some site checks (and DeepSeek's AWS
/// WAF check) look at this string.
///
/// Since iOS 26, Safari no longer puts the real iOS version in the string.
/// It puts a fixed value ("18_7") there, and the real version goes in
/// "Version/". For example, Safari on iOS 27.2 sends:
///   Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1
/// WebKit keeps that fixed value (Quirks.cpp, frozenVersion) and says it will
/// not change again. So on iOS 26 and newer the app sends the same parts.
func safariUserAgent() -> String {
    let version = UIDevice.current.systemVersion                       // for example "27.2"
    let parts = version.split(separator: ".").map(String.init)
    let major = parts.first ?? "18"
    let minor = parts.count > 1 ? parts[1] : "0"
    let osToken: String
    let safariVersion: String
    if let majorNumber = Int(major), majorNumber >= 26 {
        osToken = "18_7"
        safariVersion = "\(major).\(minor)"
    } else {
        osToken = version.replacingOccurrences(of: ".", with: "_")
        safariVersion = "\(major).0"
    }
    return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osToken) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(safariVersion) Mobile/15E148 Safari/604.1"
}

// ----------------------------------------------------------------------------
//  Crash report: if the app crashes, it writes the reason to a file. On the
//  next launch, the app shows that reason on the screen.
// ----------------------------------------------------------------------------
private let crashLogPath: String = {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return dir.appendingPathComponent("last_crash.txt").path
}()

private let stderrLogPath: String = {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory())
    return dir.appendingPathComponent("last_stderr.log").path
}()

/// C copy of the crash file path, so the signal handler can use it safely.
private let crashPathC: UnsafeMutablePointer<CChar>? = strdup(crashLogPath)

/// Writes a fixed text without building a new String (safe during a crash).
private func daWriteStatic(_ fd: Int32, _ text: StaticString) {
    text.withUTF8Buffer { buffer in
        if let base = buffer.baseAddress {
            _ = write(fd, base, buffer.count)
        }
    }
}

/// Signal handler. It runs during the crash, so it uses only simple C calls.
private func daCrashSignalHandler(_ sig: Int32, _ info: UnsafeMutablePointer<siginfo_t>?, _ context: UnsafeMutableRawPointer?) {
    if let path = crashPathC {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            switch sig {
            case SIGABRT: daWriteStatic(fd, "Crash: SIGABRT (abort or fatal error, signal 6)\n")
            case SIGSEGV: daWriteStatic(fd, "Crash: SIGSEGV (bad memory access, signal 11)\n")
            case SIGBUS:  daWriteStatic(fd, "Crash: SIGBUS (bus error, signal 10)\n")
            case SIGILL:  daWriteStatic(fd, "Crash: SIGILL (illegal instruction, signal 4)\n")
            case SIGFPE:  daWriteStatic(fd, "Crash: SIGFPE (math error, signal 8)\n")
            case SIGTRAP: daWriteStatic(fd, "Crash: SIGTRAP (trap or Swift runtime error, signal 5)\n")
            default:      daWriteStatic(fd, "Crash: unknown signal\n")
            }
            close(fd)
        }
    }
    // Let the app end in the normal way after we saved the reason.
    signal(sig, SIG_DFL)
    raise(sig)
}

/// Uncaught Objective-C exception handler (for example, from UIKit or WebKit).
private func daCrashExceptionHandler(_ exception: NSException) {
    var text = "Crash: \(exception.name.rawValue)\n"
    if let reason = exception.reason, !reason.isEmpty { text += "Reason: \(reason)\n" }
    let frames = exception.callStackSymbols.prefix(10).joined(separator: "\n")
    if !frames.isEmpty { text += "Stack:\n\(frames)\n" }
    try? text.write(toFile: crashLogPath, atomically: true, encoding: .utf8)
}

enum CrashReporter {
    private static var pendingReport: String?

    /// Call once at launch, before any screen is shown.
    static func install() {
        // Read the report from the previous run first: the new log files start now.
        var parts: [String] = []
        if let crash = readText(crashLogPath) { parts.append(crash) }
        let messages = tail(readText(stderrLogPath), 900)
        if !messages.isEmpty {
            parts.append("Last messages (system logs may be included):\n" + messages)
        }
        if !parts.isEmpty { pendingReport = parts.joined(separator: "\n\n") }
        try? FileManager.default.removeItem(atPath: crashLogPath)

        // Make the C path string before a crash can happen.
        _ = crashPathC

        NSSetUncaughtExceptionHandler(daCrashExceptionHandler)
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = daCrashSignalHandler
            action.sa_flags = SA_SIGINFO
            sigemptyset(&action.sa_mask)
            sigaction(sig, &action, nil)
        }

        // Keep the last log messages of this run. A Swift fatal error prints its
        // message here just before the crash.
        _ = stderrLogPath.withCString { freopen($0, "w", stderr) }
        _ = setvbuf(stderr, nil, _IONBF, 0)
    }

    /// The crash report from the previous run, if any. Can be read once.
    static func takeReport() -> String? {
        let report = pendingReport
        pendingReport = nil
        return report
    }

    /// User closed the report: delete the old files so they are not shown again.
    static func clear() {
        try? FileManager.default.removeItem(atPath: crashLogPath)
        if let handle = FileHandle(forWritingAtPath: stderrLogPath) {
            try? handle.truncate(atOffset: 0)
            try? handle.close()
        }
    }

    private static func readText(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private static func tail(_ text: String?, _ limit: Int) -> String {
        guard let text = text else { return "" }
        return text.count <= limit ? text : String(text.suffix(limit))
    }
}

// ----------------------------------------------------------------------------
//  BackgroundKeeper: keeps the app awake in the background.
// ----------------------------------------------------------------------------
//  iOS pauses an app when it goes to the background. The app can stay awake
//  in two ways, and the user chooses one in the agent settings (gear button):
//   - "audio": play a silent sound in a loop (audio background mode).
//   - "location": keep reading the phone's location (location background mode).
//  The choice is saved, so it starts again on the next launch.
//  The page is told the choice so the agent does not pause itself while the
//  app is hidden.
final class BackgroundKeeper: NSObject, CLLocationManagerDelegate {
    static let shared = BackgroundKeeper()
    static let modeKey = "daBackgroundMode"

    private var player: AVAudioPlayer?
    private let locationManager = CLLocationManager()
    private var mode = "off"
    private var pendingLocationReply: (([String: Any]) -> Void)?

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.allowsBackgroundLocationUpdates = false
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)),
                                               name: AVAudioSession.interruptionNotification, object: nil)
    }

    /// Start the saved background mode (called once at launch).
    func restore() {
        let saved = UserDefaults.standard.string(forKey: BackgroundKeeper.modeKey) ?? "off"
        mode = "off"
        switch saved {
        case "audio":
            if startAudio() == nil {
                mode = "audio"
            } else {
                UserDefaults.standard.set("off", forKey: BackgroundKeeper.modeKey)
            }
        case "location":
            mode = "location"
            let auth = locationManager.authorizationStatus
            if auth == .authorizedWhenInUse || auth == .authorizedAlways {
                startLocationUpdates()
            } else if auth == .notDetermined {
                locationManager.requestAlwaysAuthorization()
            } else {
                mode = "off"
                UserDefaults.standard.set("off", forKey: BackgroundKeeper.modeKey)
            }
        default:
            UserDefaults.standard.set("off", forKey: BackgroundKeeper.modeKey)
        }
    }

    /// Current state for the settings panel.
    var state: [String: Any] {
        let auth: String
        switch locationManager.authorizationStatus {
        case .authorizedAlways: auth = "always"
        case .authorizedWhenInUse: auth = "whenInUse"
        case .denied: auth = "denied"
        case .restricted: auth = "restricted"
        case .notDetermined: auth = "notDetermined"
        @unknown default: auth = "unknown"
        }
        return [
            "mode": mode,
            "locationPermission": auth,
            "locationServices": CLLocationManager.locationServicesEnabled()
        ]
    }

    /// Change the background mode. Calls completion with the new state and a message.
    func setMode(_ wanted: String, completion: @escaping ([String: Any]) -> Void) {
        let newMode = ["off", "audio", "location"].contains(wanted) ? wanted : "off"
        if let pending = pendingLocationReply {
            pendingLocationReply = nil
            var old = state
            old["message"] = "Background mode changed."
            pending(old)
        }
        switch newMode {
        case "audio":
            stopLocation()
            if let error = startAudio() {
                mode = "off"
                UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
                var reply = state
                reply["error"] = error
                reply["message"] = "Could not start silent audio: \(error)"
                completion(reply)
            } else {
                mode = "audio"
                UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
                var reply = state
                reply["message"] = "Silent audio is on. The app can keep running in the background."
                completion(reply)
            }
        case "location":
            stopAudio()
            guard CLLocationManager.locationServicesEnabled() else {
                stopLocation()
                mode = "off"
                UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
                var reply = state
                reply["error"] = "Location services are off"
                reply["message"] = "Location services are off. Turn them on in Settings > Privacy & Security > Location Services, or choose silent audio."
                completion(reply)
                return
            }
            let auth = locationManager.authorizationStatus
            if auth == .denied || auth == .restricted {
                stopLocation()
                mode = "off"
                UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
                var reply = state
                reply["error"] = "Location permission is denied"
                reply["message"] = "Location permission is denied. Allow location for DeepSeek Agent in the Settings app, or choose silent audio."
                completion(reply)
                return
            }
            mode = "location"
            UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
            if auth == .notDetermined {
                pendingLocationReply = completion
                locationManager.requestAlwaysAuthorization()
                return
            }
            startLocationUpdates()
            var reply = state
            reply["message"] = "Location is on. The app can keep running in the background. iOS shows a blue location arrow."
            completion(reply)
        default:
            stopLocation()
            stopAudio()
            mode = "off"
            UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
            var reply = state
            reply["message"] = "Background mode is off."
            completion(reply)
        }
    }

    // MARK: Silent audio

    private func startAudio() -> String? {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let data = BackgroundKeeper.silentWAV(seconds: 1)
            let player = try AVAudioPlayer(data: data)
            player.numberOfLoops = -1
            player.volume = 0.01
            player.prepareToPlay()
            guard player.play() else { return "the silent audio player did not start" }
            self.player = player
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func stopAudio() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    @objc private func audioInterrupted(_ note: Notification) {
        guard mode == "audio",
              let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.mode == "audio" else { return }
            _ = self.startAudio()
        }
    }

    /// A one-second WAV file filled with zero samples (silence).
    private static func silentWAV(seconds: Int) -> Data {
        let sampleRate = 44100
        let channels = 1
        let bits = 16
        let dataSize = sampleRate * seconds * channels * bits / 8
        var data = Data()
        func put(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func put32(_ value: UInt32) {
            var x = value.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        func put16(_ value: UInt16) {
            var x = value.littleEndian
            withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
        }
        put("RIFF"); put32(UInt32(36 + dataSize)); put("WAVE")
        put("fmt "); put32(16); put16(1); put16(UInt16(channels)); put32(UInt32(sampleRate))
        put32(UInt32(sampleRate * channels * bits / 8)); put16(UInt16(channels * bits / 8)); put16(UInt16(bits))
        put("data"); put32(UInt32(dataSize))
        data.append(Data(count: dataSize))
        return data
    }

    // MARK: Location

    private func startLocationUpdates() {
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.startUpdatingLocation()
    }

    private func stopLocation() {
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = manager.authorizationStatus
        if auth == .authorizedWhenInUse || auth == .authorizedAlways {
            guard mode == "location" else { return }
            startLocationUpdates()
            if let completion = pendingLocationReply {
                pendingLocationReply = nil
                DispatchQueue.main.async {
                    var reply = self.state
                    reply["message"] = "Location is on. The app can keep running in the background. iOS shows a blue location arrow."
                    completion(reply)
                }
            }
        } else if auth == .denied || auth == .restricted {
            if mode == "location" {
                stopLocation()
                mode = "off"
                UserDefaults.standard.set(mode, forKey: BackgroundKeeper.modeKey)
            }
            if let completion = pendingLocationReply {
                pendingLocationReply = nil
                DispatchQueue.main.async {
                    var reply = self.state
                    reply["error"] = "Location permission is denied"
                    reply["message"] = "Location permission is denied. Allow location for DeepSeek Agent in the Settings app, or choose silent audio."
                    completion(reply)
                }
            }
        }
    }
}

// ----------------------------------------------------------------------------
//  AntiDimKeeper: keeps the screen awake while the app is active.
// ----------------------------------------------------------------------------
final class AntiDimKeeper: NSObject {
    static let shared = AntiDimKeeper()
    static let key = "daKeepScreenAwake"
    private var enabled = true
    private var started = false

    var isEnabled: Bool { enabled }

    func start() {
        guard !started else { return }
        started = true
        if UserDefaults.standard.object(forKey: AntiDimKeeper.key) != nil {
            enabled = UserDefaults.standard.bool(forKey: AntiDimKeeper.key)
        }
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(update), name: UIApplication.didBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(update), name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(update), name: UIApplication.willTerminateNotification, object: nil)
        update()
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: AntiDimKeeper.key)
        update()
    }

    @objc private func update() {
        let active = UIApplication.shared.applicationState != .background
        UIApplication.shared.isIdleTimerDisabled = enabled && active
    }
}

// ----------------------------------------------------------------------------
//  Updater: checks the latest GitHub Release, downloads updates with URLSession,
//  hot-updates bridge/JS files in Application Support, and opens a sideloader.
//  It never writes inside the user's workspace folder.
// ----------------------------------------------------------------------------
final class Updater: NSObject, URLSessionDownloadDelegate {
    static let shared = Updater()
    static let repo = "tbhidkwhy379/deepseek-ios-agent"
    static let apiLatest = "https://api.github.com/repos/\(Updater.repo)/releases/latest"
    static let rawBase = "https://raw.githubusercontent.com/\(Updater.repo)/main/"

    private(set) var progress: Double = 0
    private var downloadDestination: URL?
    private var downloadCompletion: (([String: Any]) -> Void)?
    private var downloadFinished = false
    private var urlSession: URLSession?

    /// Application Support/Updates: atomic overrides for bridge and JS files.
    static var overrideDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func overrideFile(_ name: String) -> URL? {
        let url = overrideDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func versionIsNewer(_ latest: String, than current: String) -> Bool {
        let a = latest.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func presentJS(_ js: String) {
        DispatchQueue.main.async {
            daActiveWebView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func check(completion: @escaping ([String: Any]) -> Void) {
        guard let url = URL(string: Updater.apiLatest) else {
            completion(["ok": false, "error": "bad update URL"])
            return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("DeepSeekAgent", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        URLSession.shared.dataTask(with: request) { data, _, error in
            let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
            if let error = error {
                completion(["ok": false, "error": error.localizedDescription, "current": current])
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                completion(["ok": false, "error": "could not read the latest release", "current": current])
                return
            }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            let assets = json["assets"] as? [[String: Any]] ?? []
            let ipa = assets.first { (($0["name"] as? String) ?? "").lowercased().hasSuffix(".ipa") }
            let ipaURL = ipa?["browser_download_url"] as? String ?? ""
            let result: [String: Any] = [
                "ok": true,
                "current": current,
                "latest": latest,
                "hasUpdate": Updater.versionIsNewer(latest, than: current),
                "notes": json["body"] as? String ?? "",
                "ipaURL": ipaURL,
                "pageURL": json["html_url"] as? String ?? "",
                "published": json["published_at"] as? String ?? "",
            ]
            completion(result)
        }.resume()
    }

    /// Called once when a real page is ready. Shows the update panel if one exists.
    private var announced = false
    func checkAndNotify() {
        guard !announced else { return }
        announced = true
        check { result in
            guard (result["ok"] as? Bool) == true, (result["hasUpdate"] as? Bool) == true else { return }
            if let data = try? JSONSerialization.data(withJSONObject: result),
               let text = String(data: data, encoding: .utf8) {
                Updater.presentJS("window.__daUpdateAvailable && window.__daUpdateAvailable(\(text));")
            }
        }
    }

    /// Downloads the latest .ipa and hot-updates bridge/JS files in Application Support.
    func downloadLatest(completion: @escaping ([String: Any]) -> Void) {
        check { [weak self] info in
            guard let self = self, (info["ok"] as? Bool) == true else {
                completion(info)
                return
            }
            guard let urlString = info["ipaURL"] as? String, let url = URL(string: urlString), !urlString.isEmpty else {
                completion(["ok": false, "error": "The latest release has no .ipa asset."])
                return
            }
            let version = info["latest"] as? String ?? "latest"
            let dest = Updater.overrideDirectory.appendingPathComponent("DeepSeekAgent-\(version).ipa")
            self.downloadDestination = dest
            self.downloadFinished = false
            self.progress = 0
            self.downloadCompletion = { result in
                self.downloadCompletion = nil
                self.hotUpdateAssets { hotCount in
                    var out = result
                    out["version"] = version
                    out["notes"] = info["notes"] ?? ""
                    out["ipaURL"] = urlString
                    out["hotUpdated"] = hotCount
                    completion(out)
                }
            }
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.urlSession = session
            session.downloadTask(with: url).resume()
        }
    }

    private func hotUpdateAssets(completion: @escaping (Int) -> Void) {
        let names = ["da_bridge.py", "config.js", "parser.js", "deepseek.js", "main.js"]
        let group = DispatchGroup()
        var updated = 0
        let lock = NSLock()
        for name in names {
            guard let url = URL(string: Updater.rawBase + name) else { continue }
            group.enter()
            URLSession.shared.dataTask(with: url) { data, response, error in
                defer { group.leave() }
                guard error == nil, let data = data, data.count > 30,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
                let dest = Updater.overrideDirectory.appendingPathComponent(name)
                do {
                    try data.write(to: dest, options: .atomic)
                    lock.lock(); updated += 1; lock.unlock()
                } catch {}
            }.resume()
        }
        group.notify(queue: .main) { completion(updated) }
    }

    /// Downloads one file for the /download command into Documents/workspace.
    func downloadFile(urlString: String, destination: String?, completion: @escaping ([String: Any]) -> Void) {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            completion(["ok": false, "error": "only http:// or https:// URLs are allowed"])
            return
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let workspace = docs.appendingPathComponent("workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let rawName = destination?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (rawName?.isEmpty == false ? rawName! : (url.lastPathComponent.isEmpty ? "download.bin" : url.lastPathComponent))
        let target = workspace.appendingPathComponent(name)
        let rootReal = workspace.standardizedFileURL.path
        guard target.standardizedFileURL.path.hasPrefix(rootReal + "/") else {
            completion(["ok": false, "error": "download path is outside the workspace"])
            return
        }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        URLSession.shared.downloadTask(with: url) { temp, _, error in
            if let error = error {
                completion(["ok": false, "error": error.localizedDescription])
                return
            }
            guard let temp = temp else {
                completion(["ok": false, "error": "download failed"])
                return
            }
            do {
                let data = try Data(contentsOf: temp)
                try data.write(to: target, options: .atomic)
                completion(["ok": true, "path": name, "bytes": data.count])
            } catch {
                completion(["ok": false, "error": error.localizedDescription])
            }
        }.resume()
    }

    func openInstaller(filePath: String, ipaURL: String, completion: @escaping ([String: Any]) -> Void) {
        let encoded = ipaURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ipaURL
        let schemes = ["altstore://install?url=\(encoded)", "sidestore://install?url=\(encoded)"]
        DispatchQueue.main.async {
            for text in schemes {
                if let url = URL(string: text), UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url, options: [:]) { ok in
                        completion(["ok": ok, "message": ok ? "Handed off to your sideloader." : "The sideloader did not open."])
                    }
                    return
                }
            }
            // Fallback: share the downloaded .ipa with any installed app, including TrollStore.
            let file = URL(fileURLWithPath: filePath)
            if FileManager.default.fileExists(atPath: file.path) {
                let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                if let top = Updater.topViewController() {
                    top.present(sheet, animated: true)
                    completion(["ok": true, "message": "No sideloader link was available, so the .ipa share sheet is open."])
                    return
                }
            }
            if let url = URL(string: ipaURL) {
                UIApplication.shared.open(url, options: [:]) { ok in
                    completion(["ok": ok, "message": ok ? "Opened the .ipa download page." : "Could not open the .ipa."])
                }
            } else {
                completion(["ok": false, "error": "No .ipa file is available yet."])
            }
        }
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    // MARK: URLSessionDownloadDelegate
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress = min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        let pct = Int(progress * 100)
        Updater.presentJS("window.__daUpdateProgress && window.__daUpdateProgress(\(pct));")
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !downloadFinished, let dest = downloadDestination else { return }
        downloadFinished = true
        var result: [String: Any] = ["ok": true, "filePath": dest.path]
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: dest)
            result["bytes"] = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.intValue ?? 0
        } catch {
            result = ["ok": false, "error": error.localizedDescription]
        }
        progress = 1.0
        Updater.presentJS("window.__daUpdateProgress && window.__daUpdateProgress(100);")
        let completion = downloadCompletion
        DispatchQueue.main.async { completion?(result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error, !downloadFinished {
            downloadFinished = true
            let completion = downloadCompletion
            DispatchQueue.main.async { completion?(["ok": false, "error": error.localizedDescription]) }
        }
        if downloadFinished { urlSession = nil }
    }
}

// ----------------------------------------------------------------------------
//  Receives background-mode requests from the agent settings panel.
// ----------------------------------------------------------------------------
final class NativeHandler: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let dict = message.body as? [String: Any],
              let action = dict["action"] as? String else {
            replyHandler(nil, "bad native request")
            return
        }
        DispatchQueue.main.async {
            switch action {
            case "getBackground":
                replyHandler(BackgroundKeeper.shared.state, nil)
            case "setBackground":
                let wanted = dict["mode"] as? String ?? "off"
                BackgroundKeeper.shared.setMode(wanted) { reply in
                    DispatchQueue.main.async { replyHandler(reply, nil) }
                }
            case "getTokenStatus":
                replyHandler(["saved": LinuxRuntimeManager.shared.hasGitHubToken()], nil)
            case "setToken":
                let token = dict["token"] as? String ?? ""
                LinuxRuntimeManager.shared.setGitHubToken(token) { message in
                    DispatchQueue.main.async {
                        replyHandler(["ok": true,
                                      "saved": LinuxRuntimeManager.shared.hasGitHubToken(),
                                      "message": message], nil)
                    }
                }
            case "runtimeStatus":
                replyHandler(LinuxRuntimeManager.shared.status(), nil)
            case "getAntiDim":
                replyHandler(["enabled": AntiDimKeeper.shared.isEnabled], nil)
            case "setAntiDim":
                let on = (dict["enabled"] as? Bool) ?? true
                AntiDimKeeper.shared.setEnabled(on)
                replyHandler(["enabled": on, "message": on ? "Screen will stay awake while the app is open." : "Screen may dim normally."], nil)
            case "checkUpdates":
                Updater.shared.check { reply in
                    DispatchQueue.main.async { replyHandler(reply, nil) }
                }
            case "downloadUpdate":
                Updater.shared.downloadLatest { reply in
                    DispatchQueue.main.async { replyHandler(reply, nil) }
                }
            case "updateProgress":
                replyHandler(["progress": Int(Updater.shared.progress * 100)], nil)
            case "openInstaller":
                let path = dict["filePath"] as? String ?? ""
                let ipa = dict["ipaURL"] as? String ?? ""
                Updater.shared.openInstaller(filePath: path, ipaURL: ipa) { reply in
                    DispatchQueue.main.async { replyHandler(reply, nil) }
                }
            case "downloadFile":
                let url = dict["url"] as? String ?? ""
                let dest = dict["destination"] as? String
                Updater.shared.downloadFile(urlString: url, destination: dest) { reply in
                    DispatchQueue.main.async { replyHandler(reply, nil) }
                }
            default:
                replyHandler(nil, "unknown native request")
            }
        }
    }
}

// ----------------------------------------------------------------------------
//  App entry point
// ----------------------------------------------------------------------------
@main
struct DeepSeekAgentApp: App {
    init() {
        CrashReporter.install()
        AntiDimKeeper.shared.start()
        // Boot the embedded Alpine Linux (iSH) runtime in the background.
        LinuxRuntimeManager.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            AgentScreen()
        }
    }
}

// ----------------------------------------------------------------------------
//  The in-app Python bridge
// ----------------------------------------------------------------------------
//  iOS does not let an app start other programs, so the app carries its own
//  Python 3 (BeeWare Python-Apple-support) and starts da_bridge.py inside itself.
//  That in-app bridge answers on 127.0.0.1:8766 and runs /py code directly in
//  this Python. The full shell (/linux, /node, /github) still needs da_bridge.py
//  in the iSH app (127.0.0.1:8765).
//
//  The iSH bridge is always tried first. Python starts only when it is needed
//  (the first time the iSH bridge does not answer), so a Python problem cannot
//  break the app or the DeepSeek page.
final class InAppBridge {
    static let shared = InAppBridge()

    private enum State { case idle, starting, ready, failed(String) }
    private let lock = NSLock()
    private var state: State = .idle
    private var waiters: [(Bool, String?) -> Void] = []

    /// Makes sure the in-app bridge is running. Calls completion on the main thread.
    func ensureStarted(completion: @escaping (Bool, String?) -> Void) {
        lock.lock()
        switch state {
        case .ready:
            lock.unlock()
            DispatchQueue.main.async { completion(true, nil) }
        case .failed(let reason):
            lock.unlock()
            DispatchQueue.main.async { completion(false, reason) }
        case .starting:
            waiters.append(completion)
            lock.unlock()
        case .idle:
            state = .starting
            waiters.append(completion)
            lock.unlock()
            start()
        }
    }

    /// Is the in-app bridge already running? (Does not start it.)
    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .ready = state { return true }
        return false
    }

    private func finish(_ ok: Bool, _ reason: String?) {
        lock.lock()
        guard case .starting = state else { lock.unlock(); return }
        state = ok ? .ready : .failed(reason ?? "the in-app Python bridge did not start")
        let list = waiters
        waiters = []
        lock.unlock()
        DispatchQueue.main.async { for waiter in list { waiter(ok, reason) } }
    }

    private func start() {
        guard let resources = Bundle.main.resourcePath else { finish(false, "no app resources"); return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? NSTemporaryDirectory()
        let workspace = (docs as NSString).appendingPathComponent("workspace")
        try? FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        let overridePath = Updater.overrideFile("da_bridge.py")?.path
        let bridgePath = overridePath ?? (resources as NSString).appendingPathComponent("da_bridge.py")
        guard FileManager.default.fileExists(atPath: bridgePath) else {
            finish(false, "da_bridge.py is missing in the app")
            return
        }
        // Python runs on its own thread and serves HTTP until it stops.
        Thread.detachNewThread { [weak self] in
            let rc = da_python_start(resources, workspace, 8766)
            let raw = String(cString: da_python_last_error())
            let message = raw.isEmpty ? "Python stopped with code \(rc)" : raw
            NSLog("DeepSeek Agent: in-app Python bridge stopped: %@", message)
            self?.finish(false, message)
        }
        // Wait until the bridge answers (or about 12 seconds pass).
        pollHealth(attemptsLeft: 40)
    }

    private func pollHealth(attemptsLeft: Int) {
        lock.lock()
        switch state {
        case .ready, .failed:
            lock.unlock()
            return
        default:
            lock.unlock()
        }
        guard attemptsLeft > 0, let url = URL(string: INAPP_BRIDGE_URL + "/health") else {
            finish(false, "the in-app Python bridge did not answer in time")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.0
        request.setValue("1", forHTTPHeaderField: "X-DA-Agent")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            if error == nil, let data = data, let text = String(data: data, encoding: .utf8), text.contains("\"ok\"") {
                self?.finish(true, nil)
            } else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    self?.pollHealth(attemptsLeft: attemptsLeft - 1)
                }
            }
        }.resume()
    }
}

// ----------------------------------------------------------------------------
//  Receives {path, body} from the web page, calls da_bridge.py, returns its text.
//  (Called on the main thread; every reply goes back on the main thread.)
// ----------------------------------------------------------------------------
final class BridgeHandler: NSObject, WKScriptMessageHandlerWithReply {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let dict = message.body as? [String: Any],
              let path = dict["path"] as? String,
              ALLOWED_PATHS.contains(path) else {
            replyHandler(nil, "bad bridge request")
            return
        }
        let body = dict["body"] as? [String: Any] ?? [:]
        // 1. The iSH bridge (port 8765) has all tools: try it first.
        send(path: path, body: body, baseURL: BRIDGE_URL) { [weak self] text, failure in
            if failure == nil {
                replyHandler(text, nil)
                return
            }
            // 2. No iSH bridge: use the in-app Python bridge (port 8766).
            if path == "/cancel" {
                // Nothing to cancel in the app: do not start Python for this.
                if InAppBridge.shared.isReady {
                    self?.send(path: path, body: body, baseURL: INAPP_BRIDGE_URL) { text2, failure2 in
                        if failure2 == nil { replyHandler(text2, nil) } else { replyHandler("nothing running", nil) }
                    }
                } else {
                    replyHandler("nothing running", nil)
                }
                return
            }
            InAppBridge.shared.ensureStarted { [weak self] ok, reason in
                guard ok else {
                    let inApp = reason.map { " (in-app Python: \($0))" } ?? ""
                    replyHandler(nil, (failure ?? "bridge unreachable") + inApp)
                    return
                }
                self?.send(path: path, body: body, baseURL: INAPP_BRIDGE_URL) { text2, failure2 in
                    if let failure2 = failure2 {
                        replyHandler(nil, "bridge unreachable: \(failure2)")
                    } else {
                        replyHandler(text2, nil)
                    }
                }
            }
        }
    }

    /// Sends one request to a bridge. Calls completion on the main thread.
    private func send(path: String, body: [String: Any], baseURL: String,
                      completion: @escaping (String?, String?) -> Void) {
        guard let url = URL(string: baseURL + path) else {
            completion(nil, "bad bridge request")
            return
        }
        // Wait a bit longer than the command's own timeout (da_bridge.py enforces that one).
        let commandTimeout = (body["timeout"] as? NSNumber)?.doubleValue ?? 120
        var request = URLRequest(url: url)
        request.timeoutInterval = commandTimeout + 30
        request.setValue("1", forHTTPHeaderField: "X-DA-Agent")   // required by da_bridge.py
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
            DispatchQueue.main.async {
                if let failure = failure {
                    completion(nil, failure)
                } else {
                    completion(text, nil)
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

    /// All four agent scripts joined into one function wrapper. Updated
    /// hot-fix copies in Application Support/Updates win over the bundle.
    private static func loadAgentSource() -> String {
        var source = "(function(){\n"
        for name in SCRIPT_FILES {
            let file = Updater.overrideFile("\(name).js")
                ?? Bundle.main.url(forResource: name, withExtension: "js")
            if let fileURL = file, let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                source += "\n;\n" + text
            } else {
                source += "\nconsole.error('DeepSeek Agent: missing \(name).js in the app bundle');\n"
            }
        }
        source += "\n})();\n"
        return source
    }
    private static let agentSource: String = loadAgentSource()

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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Updater.shared.checkAndNotify() }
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
        view.evaluateJavaScript(AgentController.agentSource, in: nil, in: world) { result in
            if case .failure(let error) = result {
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
        view.takeSnapshot(with: options) { [weak self, weak view] image, error in
            DispatchQueue.main.async {
                // No picture, or a snapshot error: do not guess. A wrong guess
                // would reload a page that is fine.
                guard let self = self, let view = view, let image = image, error == nil else { return }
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
                        guard self.phase == .ready else { return }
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

    /// A picture with one flat colour means nothing was drawn. A fully
    /// transparent picture means the snapshot failed (WebKit can return one),
    /// so it is not a blank page.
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
        var maxAlpha = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if Int(pixels[i + 3]) > maxAlpha { maxAlpha = Int(pixels[i + 3]) }
            let lum = (Int(pixels[i]) * 299 + Int(pixels[i + 1]) * 587 + Int(pixels[i + 2]) * 114) / 1000
            if lum < minLum { minLum = lum }
            if lum > maxLum { maxLum = lum }
        }
        if maxAlpha == 0 { return false }
        return (maxLum - minLum) <= 6
    }
}

// ----------------------------------------------------------------------------
//  The screen: web view + status cards on top
// ----------------------------------------------------------------------------
struct AgentScreen: View {
    @StateObject private var controller = AgentController()
    @State private var crashReport: String?
    @State private var crashCopied = false
    @State private var backgroundRestored = false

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
            if let report = crashReport {
                crashCard(report)
            }
        }
        .onAppear {
            if !backgroundRestored {
                backgroundRestored = true
                BackgroundKeeper.shared.restore()
            }
            if crashReport == nil {
                crashReport = CrashReporter.takeReport()
            }
        }
    }

    private func crashCard(_ report: String) -> some View {
        VStack(spacing: 14) {
            Text("DeepSeek Agent")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(0.6))
            Text("The app closed last time")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
            Text("This is what it reported:")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.8))
            ScrollView {
                Text(report)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 260)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.35)))
            VStack(spacing: 10) {
                actionButton(crashCopied ? "Copied" : "Copy report", primary: true) {
                    UIPasteboard.general.string = report
                    crashCopied = true
                }
                actionButton("Close", primary: false) {
                    CrashReporter.clear()
                    crashReport = nil
                    crashCopied = false
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(bg)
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
        config.userContentController.addScriptMessageHandler(BridgeHandler(), contentWorld: world, name: "daBridge")
        config.userContentController.addScriptMessageHandler(NativeHandler(), contentWorld: world, name: "daNative")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = safariUserAgent()
        webView.backgroundColor = UIColor(red: 0.07, green: 0.09, blue: 0.14, alpha: 1.0)
        webView.isOpaque = true
        webView.allowsBackForwardNavigationGestures = true
        webView.navigationDelegate = controller
        webView.uiDelegate = controller
        if #available(iOS 16.4, *) { webView.isInspectable = true }   // Safari Web Inspector from a Mac
        daActiveWebView = webView
        controller.attach(webView)
        controller.beginLoading()
        webView.load(URLRequest(url: START_URL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
