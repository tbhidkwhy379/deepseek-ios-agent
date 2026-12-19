// SPDX-License-Identifier: GPL-3.0-or-later
// Protected updater core (DAUpdater). This file is immutable/non-replaceable:
// the agent denylist and the updater's own target filter both reject it.
import WebKit
import UIKit
import CryptoKit

final class DAUpdater: NSObject, URLSessionDownloadDelegate {
    static let shared = DAUpdater()
    static let repo = "tbhidkwhy379/deepseek-ios-agent"
    static let apiLatest = "https://api.github.com/repos/\(DAUpdater.repo)/releases/latest"
    static let rawBase = "https://raw.githubusercontent.com/\(DAUpdater.repo)/main/"
    static let manifestURL = "https://raw.githubusercontent.com/\(DAUpdater.repo)/main/update_manifest.json"

    private(set) var progress: Double = 0
    private var downloadDestination: URL?
    private var downloadCompletion: (([String: Any]) -> Void)?
    private var downloadFinished = false
    private var urlSession: URLSession?

    static var overrideDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent(".staging", isDirectory: true), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent(".backup", isDirectory: true), withIntermediateDirectories: true)
        return dir
    }

    static var stagingDirectory: URL {
        let dir = overrideDirectory.appendingPathComponent(".staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var backupDirectory: URL {
        let dir = overrideDirectory.appendingPathComponent(".backup", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func overrideFile(_ name: String) -> URL? {
        let url = overrideDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static let protectedUpdaterNames: [String] = [
        "updater.swift", "DAUpdater", "DeepSeekAgentApp.swift", "update_manifest.json"
    ]

    static func isProtectedUpdateTarget(_ relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("/") { return true }
        let normalized = (trimmed as NSString).standardizingPath
        if normalized == "." || normalized.hasPrefix("..") { return true }
        let lower = normalized.lowercased()
        let components = normalized.split(separator: "/").map { String($0).lowercased() }
        for name in protectedUpdaterNames {
            if lower == name.lowercased() || lower.hasSuffix("/" + name.lowercased()) || lower.contains(name.lowercased()) {
                return true
            }
        }
        for c in components {
            if c == "workspace" || c == "documents" || c == "rootfs" || c == "data" ||
               c == ".staging" || c == "staging" || c == ".backup" || c == "backup" ||
               c == "updates" {
                return true
            }
        }
        if lower.contains("application support/ish") { return true }
        return false
    }

    static func isInsideReplaceable(_ url: URL) -> Bool {
        let root = overrideDirectory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    static var currentBinaryVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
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

    static func sha256Hex(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(file: URL) -> String? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return sha256Hex(data: data)
    }

    private static func presentJS(_ js: String) {
        DispatchQueue.main.async {
            daActiveWebView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func fetchManifest(timeout: TimeInterval, completion: @escaping ([String: Any]?) -> Void) {
        guard let url = URL(string: DAUpdater.manifestURL) else { completion(nil); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil); return
            }
            completion(json)
        }.resume()
    }

    func check(completion: @escaping ([String: Any]) -> Void) {
        let current = DAUpdater.currentBinaryVersion
        fetchManifest(timeout: 10) { manifest in
            guard let url = URL(string: DAUpdater.apiLatest) else {
                completion(["ok": false, "error": "bad update URL", "current": current])
                return
            }
            var request = URLRequest(url: url)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("DeepSeekAgent", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 10
            URLSession.shared.dataTask(with: request) { data, _, error in
                let release: [String: Any]? = {
                    guard let data = data else { return nil }
                    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                }()
                let tag = release?["tag_name"] as? String ?? ""
                let latestRelease = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                let assets = release?["assets"] as? [[String: Any]] ?? []
                let ipa = assets.first { (($0["name"] as? String) ?? "").lowercased().hasSuffix(".ipa") }
                let ipaURL = ipa?["browser_download_url"] as? String ?? ""
                let notes = release?["body"] as? String ?? ""
                let pageURL = release?["html_url"] as? String ?? ""

                let minBinary = (manifest?["minBinaryVersion"] as? String) ?? latestRelease
                if DAUpdater.versionIsNewer(minBinary, than: current) {
                    let result: [String: Any] = [
                        "ok": true,
                        "current": current,
                        "latest": minBinary,
                        "hasUpdate": true,
                        "binaryUpdate": true,
                        "notes": notes,
                        "ipaURL": ipaURL,
                        "pageURL": pageURL,
                        "hotUpdated": 0,
                        "restartRequired": false,
                    ]
                    completion(result)
                    return
                }

                self.applyTier1(manifest: manifest, current: current, notes: notes, ipaURL: ipaURL, pageURL: pageURL, completion: completion)
            }.resume()
        }
    }

    private func applyTier1(manifest: [String: Any]?, current: String, notes: String, ipaURL: String, pageURL: String, completion: @escaping ([String: Any]) -> Void) {
        guard let manifest = manifest,
              let files = manifest["files"] as? [[String: Any]] else {
            completion(["ok": true, "current": current, "latest": current, "hasUpdate": false,
                        "binaryUpdate": false, "notes": notes, "ipaURL": ipaURL, "pageURL": pageURL,
                        "hotUpdated": 0, "restartRequired": false])
            return
        }

        let replaceable = DAUpdater.overrideDirectory
        var allowed: [[String: Any]] = []
        for entry in files {
            let rel = (entry["localRelPath"] as? String) ?? ""
            let remote = (entry["remotePath"] as? String) ?? rel
            if DAUpdater.isProtectedUpdateTarget(rel) || DAUpdater.isProtectedUpdateTarget(remote) {
                NSLog("DeepSeek Agent updater: skipping protected update target %@", rel)
                continue
            }
            let localURL = replaceable.appendingPathComponent(rel)
            guard DAUpdater.isInsideReplaceable(localURL) else {
                NSLog("DeepSeek Agent updater: skipping target outside replaceable dir %@", rel)
                continue
            }
            allowed.append(entry)
        }

        var swapped: [(URL, URL, Bool)] = []
        var hotCount = 0
        var restartRequired = false
        var failedError: String? = nil

        func rollback() {
            for (local, backup, hadOriginal) in swapped.reversed() {
                try? FileManager.default.removeItem(at: local)
                if hadOriginal && FileManager.default.fileExists(atPath: backup.path) {
                    try? FileManager.default.copyItem(at: backup, to: local)
                }
            }
        }

        func bundleURL(for rel: String) -> URL? {
            let name = (rel as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            return Bundle.main.url(forResource: base, withExtension: ext)
        }

        func finish() {
            if let err = failedError {
                rollback()
                completion(["ok": false, "error": err, "current": current, "latest": current,
                            "hasUpdate": false, "binaryUpdate": false, "notes": notes,
                            "ipaURL": ipaURL, "pageURL": pageURL, "hotUpdated": 0,
                            "restartRequired": false])
                return
            }
            if restartRequired {
                InAppBridge.shared.restart()
            }
            if hotCount > 0 {
                DispatchQueue.main.async {
                    daActiveWebView?.reload()
                }
            }
            completion(["ok": true, "current": current, "latest": current,
                        "hasUpdate": hotCount > 0, "binaryUpdate": false, "notes": notes,
                        "ipaURL": ipaURL, "pageURL": pageURL, "hotUpdated": hotCount,
                        "restartRequired": restartRequired])
        }

        func process(_ index: Int) {
            if index >= allowed.count { finish(); return }
            let entry = allowed[index]
            let rel = (entry["localRelPath"] as? String) ?? ""
            let remote = (entry["remotePath"] as? String) ?? rel
            let expectedSHA = ((entry["sha256"] as? String) ?? "").lowercased()
            let expectedSize = (entry["size"] as? NSNumber)?.intValue ?? 0
            let localURL = replaceable.appendingPathComponent(rel)

            let existingSHA: String? = {
                if FileManager.default.fileExists(atPath: localURL.path) {
                    return DAUpdater.sha256Hex(file: localURL)
                }
                if let bURL = bundleURL(for: rel) {
                    return DAUpdater.sha256Hex(file: bURL)
                }
                return nil
            }()
            if !expectedSHA.isEmpty, existingSHA == expectedSHA {
                process(index + 1)
                return
            }

            let remoteURLString = remote.hasPrefix("http") ? remote : (DAUpdater.rawBase + remote)
            guard let remoteURL = URL(string: remoteURLString) else {
                failedError = "bad remote URL for \(rel)"
                finish()
                return
            }

            URLSession.shared.dataTask(with: remoteURL) { data, response, error in
                if let error = error {
                    failedError = error.localizedDescription
                    finish()
                    return
                }
                guard let data = data, !data.isEmpty,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    failedError = "download failed for \(rel)"
                    finish()
                    return
                }
                if expectedSize > 0 && data.count != expectedSize {
                    failedError = "size mismatch for \(rel)"
                    finish()
                    return
                }
                let sha = DAUpdater.sha256Hex(data: data)
                if !expectedSHA.isEmpty && sha != expectedSHA {
                    failedError = "checksum mismatch for \(rel)"
                    finish()
                    return
                }

                let parent = localURL.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                let staged = DAUpdater.stagingDirectory.appendingPathComponent(rel)
                let stagedParent = staged.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: stagedParent, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: staged)
                do {
                    try data.write(to: staged, options: .atomic)
                } catch {
                    failedError = error.localizedDescription
                    finish()
                    return
                }

                let backup = DAUpdater.backupDirectory.appendingPathComponent(rel)
                let backupParent = backup.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: backupParent, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: backup)
                var hadOriginal = false
                if FileManager.default.fileExists(atPath: localURL.path) {
                    do {
                        try FileManager.default.copyItem(at: localURL, to: backup)
                        hadOriginal = true
                    } catch {
                        failedError = error.localizedDescription
                        finish()
                        return
                    }
                } else if let bURL = bundleURL(for: rel) {
                    try? FileManager.default.copyItem(at: bURL, to: backup)
                    hadOriginal = true
                }

                do {
                    if FileManager.default.fileExists(atPath: localURL.path) {
                        try FileManager.default.replaceItemAt(localURL, withItemAt: staged, backupItemName: nil)
                    } else {
                        try FileManager.default.moveItem(at: staged, to: localURL)
                    }
                } catch {
                    failedError = error.localizedDescription
                    finish()
                    return
                }

                guard FileManager.default.fileExists(atPath: localURL.path),
                      let newData = try? Data(contentsOf: localURL), !newData.isEmpty else {
                    failedError = "post-swap check failed for \(rel)"
                    finish()
                    return
                }
                if !expectedSHA.isEmpty && DAUpdater.sha256Hex(data: newData) != expectedSHA {
                    failedError = "post-swap checksum failed for \(rel)"
                    finish()
                    return
                }

                swapped.append((localURL, backup, hadOriginal))
                hotCount += 1
                if (entry["restartRequired"] as? Bool) == true {
                    restartRequired = true
                }
                process(index + 1)
            }.resume()
        }

        process(0)
    }

    private var announcedBinaryUpdate = false
    func checkAndNotify() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.check { [weak self] result in
                guard let self = self else { return }
                if (result["binaryUpdate"] as? Bool) == true && !self.announcedBinaryUpdate {
                    self.announcedBinaryUpdate = true
                    if let data = try? JSONSerialization.data(withJSONObject: result),
                       let text = String(data: data, encoding: .utf8) {
                        DAUpdater.presentJS("window.__daUpdateAvailable && window.__daUpdateAvailable(\(text));")
                    }
                }
            }
        }
    }

    func checkAndApplyOnLaunch() {
        checkAndNotify()
    }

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
            let dest = DAUpdater.overrideDirectory.appendingPathComponent("DeepSeekAgent-\(version).ipa")
            self.downloadDestination = dest
            self.downloadFinished = false
            self.progress = 0
            self.downloadCompletion = { result in
                self.downloadCompletion = nil
                var out = result
                out["version"] = version
                out["notes"] = info["notes"] ?? ""
                out["ipaURL"] = urlString
                out["hotUpdated"] = 0
                completion(out)
            }
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            self.urlSession = session
            session.downloadTask(with: url).resume()
        }
    }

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
        let schemes = ["altstore://install?url=\(encoded)", "sidestore://install?url=\(encoded)", "livecontainer://install?url=\(encoded)"]
        DispatchQueue.main.async {
            for text in schemes {
                if let url = URL(string: text), UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url, options: [:]) { ok in
                        completion(["ok": ok, "message": ok ? "Handed off to your sideloader." : "The sideloader did not open."])
                    }
                    return
                }
            }
            let file = URL(fileURLWithPath: filePath)
            if FileManager.default.fileExists(atPath: file.path) {
                let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                if let top = DAUpdater.topViewController() {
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

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress = min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        let pct = Int(progress * 100)
        DAUpdater.presentJS("window.__daUpdateProgress && window.__daUpdateProgress(\(pct));")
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
        DAUpdater.presentJS("window.__daUpdateProgress && window.__daUpdateProgress(100);")
        let completion = downloadCompletion
        DispatchQueue.main.async { completion?(result) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error, !downloadFinished {
            downloadFinished = true
            let completion = downloadCompletion
            DispatchQueue.main.async { completion?([ "ok": false, "error": error.localizedDescription]) }
        }
        if downloadFinished { urlSession = nil }
    }
}
