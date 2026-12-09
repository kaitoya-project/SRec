import SwiftUI
import AppKit
import Darwin
import UserNotifications

// MARK: - モデル

struct Entry: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var memo: String = ""
    var url: String = ""
}

struct Folder: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String = ""
    var entries: [Entry] = []
}

struct HistoryItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var start: Date = Date()
    var end: Date? = nil
    var roomKey: String = ""
    var memo: String = ""
    var filePath: String = ""
    var ok: Bool = false
    var note: String = ""

    static let listStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var durationText: String {
        guard let e = end else { return "録画中" }
        let s = max(0, Int(e.timeIntervalSince(start)))
        return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }
    var startText: String { Self.listStamp.string(from: start) }
}

struct Settings: Codable, Equatable {
    var historyLimit: Int = 100
    var saveFolder: String = "~/Movies/SRec"
    var monitorInterval: Int = 30
    var checkUpdates: Bool = true
    var showResources: Bool = false
    var refreshInterval: Int = 30
    var stopGraceSeconds: Int = 60
    var showRecTime: Bool = true
    var stopOnRestriction: Bool = true

    enum CodingKeys: String, CodingKey {
        case historyLimit, saveFolder, monitorInterval
        case checkUpdates, showResources, refreshInterval, stopGraceSeconds, showRecTime
        case stopOnRestriction
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        historyLimit = try c.decodeIfPresent(Int.self, forKey: .historyLimit) ?? d.historyLimit
        saveFolder = try c.decodeIfPresent(String.self, forKey: .saveFolder) ?? d.saveFolder
        monitorInterval = try c.decodeIfPresent(Int.self, forKey: .monitorInterval) ?? d.monitorInterval
        checkUpdates = try c.decodeIfPresent(Bool.self, forKey: .checkUpdates) ?? d.checkUpdates
        showResources = try c.decodeIfPresent(Bool.self, forKey: .showResources) ?? d.showResources
        refreshInterval = try c.decodeIfPresent(Int.self, forKey: .refreshInterval) ?? d.refreshInterval
        stopGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .stopGraceSeconds) ?? d.stopGraceSeconds
        showRecTime = try c.decodeIfPresent(Bool.self, forKey: .showRecTime) ?? d.showRecTime
        stopOnRestriction = try c.decodeIfPresent(Bool.self, forKey: .stopOnRestriction) ?? d.stopOnRestriction
    }
}

struct RoomStatus: Codable {
    let is_live: Bool?
    let room_name: String?
}
struct ReleaseInfo: Codable { let tag_name: String; let body: String? }

// MARK: - スレッドセーフなバッファ

final class LockedBuffer {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var utf8Text: String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

// MARK: - 状態管理

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()
    // 配布用リポジトリを作ったらここを書き換える
    static let repo = "your-github-account/showroom-watcher"

    @Published var settings = Settings()
    @Published var rootEntries: [Entry] = []
    @Published var folders: [Folder] = []
    @Published var history: [HistoryItem] = []
    @Published var isWatching = false
    @Published var statusText = "停止中"
    @Published var resourceText = ""
    @Published var updateText = ""
    @Published var dependencyWarning = ""
    @Published var warmupText = ""
    @Published var notificationStatus = "未確認"
    @Published var recordingStart: [String: Date] = [:]
    @Published var elapsed: [String: Int] = [:]
    @Published var lastRestriction: Date? = nil

    private var pollTasks: [String: Task<Void, Never>] = [:]
    private var pollSignatures: [String: String] = [:]
    private var graceTasks: [Task<Void, Never>] = []
    private var processes: [Process] = []
    private var activeKeys = Set<String>()
    private var stopReasons: [String: String] = [:]
    private var recordingBases: [String: String] = [:]
    private var fileStartTimes: [String: Date] = [:]
    private var resourceTimer: Timer?
    private var recTimer: Timer?
    private var ytDlpMissing = false
    private let fm = FileManager.default

    var totalEntryCount: Int {
        rootEntries.count + folders.reduce(0) { $0 + $1.entries.count }
    }

    var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(v)（\(b)）"
    }

    var restrictionLabel: String {
        guard let d = lastRestriction else { return "" }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return "制限検知 \(f.string(from: d))"
    }

    private var appSupport: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("SRec", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var listURL: URL { appSupport.appendingPathComponent("list.txt") }
    private var historyURL: URL { appSupport.appendingPathComponent("history.json") }
    private var settingsURL: URL { appSupport.appendingPathComponent("settings.json") }
    private var pidFileURL: URL { appSupport.appendingPathComponent("pids.txt") }
    private var logURL: URL { appSupport.appendingPathComponent("srec.log") }
    private var warmupMarkerURL: URL { appSupport.appendingPathComponent("warmed.txt") }

    var saveFolderURL: URL {
        let p = (settings.saveFolder as NSString).expandingTildeInPath
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    init() {
        loadSettings()
        loadHistory()
        loadList()
        killPreviousInstance()
        writePidFile()
        appendLog("BOOT \(appVersion)")
        checkDependencies()
        warmUpIfNeeded()
        refreshNotificationStatus()
        if settings.checkUpdates { Task { await checkForUpdates() } }
        if settings.showResources { startResourceTimer() }
    }

    private func checkDependencies() {
        dependencyWarning = ""
        ytDlpMissing = (Self.findYtDlp() == nil)
        if ytDlpMissing {
            dependencyWarning = "yt-dlp が見つかりません。アプリ内に同梱されているか確認してください。"
        } else if Self.findBinary("ffmpeg") == nil {
            dependencyWarning = "ffmpeg が見つかりません。単一ストリームなら録画できますが、結合や変換はできません。"
        }
    }

    // MARK: 通知

    func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let text: String
            switch s.authorizationStatus {
            case .notDetermined: text = "未許可（まだ確認していません）"
            case .denied: text = "拒否済み"
            case .authorized: text = "許可済み"
            case .provisional: text = "仮許可"
            case .ephemeral: text = "一時許可"
            @unknown default: text = "不明"
            }
            DispatchQueue.main.async {
                self.notificationStatus = text
                self.appendLog("NOTIFY STATUS: \(text)")
            }
        }
    }

    func requestNotificationIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            guard s.authorizationStatus == .notDetermined else {
                DispatchQueue.main.async { self.refreshNotificationStatus() }
                return
            }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        self.appendLog("NOTIFY ERROR: \(error.localizedDescription)")
                    }
                    self.refreshNotificationStatus()
                }
            }
        }
    }

    // MARK: 初回の準備

    private func warmUpIfNeeded() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let recorded = (try? String(contentsOf: warmupMarkerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard recorded != version else { return }
        warmupText = "初回準備中… macOS の確認処理のため、少し時間がかかります"
        let yt = Self.findYtDlp()
        let ff = Self.findBinary("ffmpeg")
        Task {
            await Task.detached(priority: .utility) {
                if let yt { _ = Self.quickRun(yt, ["--version"]) }
                if let ff { _ = Self.quickRun(ff, ["-version"]) }
            }.value
            try? version.write(to: warmupMarkerURL, atomically: true, encoding: .utf8)
            warmupText = ""
        }
    }

    nonisolated static func quickRun(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    // MARK: 単一インスタンス

    private func isOwnProcess(_ pid: Int) -> Bool {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid_t(pid), &buf, UInt32(buf.count))
        guard n > 0 else { return false }
        let path = String(cString: buf)
        return path.contains("/SRec.app/") || path.contains("/ytdlp/yt-dlp")
    }

    private func killPreviousInstance() {
        guard let txt = try? String(contentsOf: pidFileURL, encoding: .utf8) else { return }
        for line in txt.split(separator: "\n") {
            if let pid = Int(line.trimmingCharacters(in: .whitespaces)),
               pid != Int(ProcessInfo.processInfo.processIdentifier),
               isOwnProcess(pid) {
                kill(pid_t(pid), SIGTERM)
            }
        }
    }

    private func writePidFile() {
        var txt = String(ProcessInfo.processInfo.processIdentifier)
        for p in processes where p.isRunning { txt += "\n\(p.processIdentifier)" }
        try? txt.write(to: pidFileURL, atomically: true, encoding: .utf8)
    }

    // MARK: 監視

    func startWatching() {
        guard !isWatching else { return }
        checkDependencies()
        guard !ytDlpMissing else {
            statusText = "開始できません（yt-dlp が見つかりません）"
            return
        }
        graceTasks.forEach { $0.cancel() }
        graceTasks.removeAll()
        isWatching = true
        lastRestriction = nil
        statusText = "監視中"
        appendLog("WATCH START")
        pollTasks.values.forEach { $0.cancel() }
        pollTasks.removeAll()
        pollSignatures.removeAll()
        reconcilePollers()
    }

    func stopWatching() {
        guard isWatching else { return }
        isWatching = false
        for k in recordingStart.keys { stopReasons[k] = "ユーザーによる停止" }
        pollTasks.values.forEach { $0.cancel() }
        pollTasks.removeAll()
        pollSignatures.removeAll()
        let targets = processes.filter { $0.isRunning }
        for p in targets { p.interrupt() }
        let grace = max(10, settings.stopGraceSeconds)
        let task = Task {
            try? await Task.sleep(nanoseconds: UInt64(grace) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            for p in targets where p.isRunning { p.terminate() }
        }
        graceTasks.append(task)
        statusText = "停止中"
        appendLog("WATCH STOP")
    }

    func shutdown() async {
        statusText = "終了処理中…"
        isWatching = false
        pollTasks.values.forEach { $0.cancel() }
        pollTasks.removeAll()
        pollSignatures.removeAll()
        graceTasks.forEach { $0.cancel() }
        graceTasks.removeAll()

        let targets = processes.filter { $0.isRunning }
        for p in targets { p.interrupt() }

        let deadline = Date().addingTimeInterval(TimeInterval(max(10, settings.stopGraceSeconds)))
        while Date() < deadline && targets.contains(where: { $0.isRunning }) {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        for p in targets where p.isRunning { p.terminate() }

        while Date() < deadline && !recordingStart.isEmpty {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if !recordingStart.isEmpty {
            appendLog("SHUTDOWN TIMEOUT: 履歴が未確定の録画が \(recordingStart.count) 件あります")
        }
        saveHistory()
        try? fm.removeItem(at: pidFileURL)
    }

    // MARK: 監視リストの差分反映

    func reconcilePollers() {
        guard isWatching else { return }

        var desired: [String: (entry: Entry, folder: String?, sig: String)] = [:]
        for e in rootEntries {
            let k = roomKey(of: e.url)
            guard !k.isEmpty else { continue }
            desired[k] = (e, nil, "\(e.url)|")
        }
        for f in folders {
            for e in f.entries {
                let k = roomKey(of: e.url)
                guard !k.isEmpty else { continue }
                desired[k] = (e, f.name, "\(e.url)|\(f.name)")
            }
        }

        for k in Array(pollTasks.keys) {
            if let d = desired[k], pollSignatures[k] == d.sig { continue }
            pollTasks[k]?.cancel()
            pollTasks.removeValue(forKey: k)
            pollSignatures.removeValue(forKey: k)
        }
        for (k, d) in desired where pollTasks[k] == nil {
            pollTasks[k] = startPoller(d.entry, folder: d.folder)
            pollSignatures[k] = d.sig
        }
    }

    private func startPoller(_ entry: Entry, folder: String?) -> Task<Void, Never> {
        let key = roomKey(of: entry.url)
        guard !key.isEmpty else { return Task {} }
        return Task {
            while self.isWatching && !Task.isCancelled {
                await checkRoom(entry: entry, key: key, folder: folder)
                try? await Task.sleep(nanoseconds: UInt64(max(1, settings.monitorInterval)) * 1_000_000_000)
            }
        }
    }

    private func checkRoom(entry: Entry, key: String, folder: String?) async {
        guard !activeKeys.contains(key) else { return }
        activeKeys.insert(key)
        defer { activeKeys.remove(key) }
        guard let url = URL(string: "https://www.showroom-live.com/api/room/status?room_url_key=\(key)") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 403 || code == 429 {
            handleRestriction("status \(code)")
            return
        }
        guard code == 200,
              let status = try? JSONDecoder().decode(RoomStatus.self, from: data),
              status.is_live == true else { return }
        await record(entry: entry, key: key, folder: folder)
    }

    private func handleRestriction(_ reason: String) {
        appendLog("RATE LIMITED (\(reason))")
        lastRestriction = Date()
        if settings.stopOnRestriction {
            stopByRestriction()
        }
    }

    private func stopByRestriction() {
        isWatching = false
        for k in recordingStart.keys { stopReasons[k] = "アクセス制限により停止" }
        pollTasks.values.forEach { $0.cancel() }
        pollTasks.removeAll()
        pollSignatures.removeAll()
        for p in processes where p.isRunning { p.interrupt() }
        statusText = "停止中（アクセス制限）"
        notify("アクセス制限のため監視を停止しました")
        appendLog("STOPPED BY RESTRICTION")
    }

    private func record(entry: Entry, key: String, folder: String?) async {
        guard isWatching else { return }
        let memo = entry.memo.isEmpty ? key : entry.memo
        guard let yt = Self.findYtDlp() else {
            addHistory(HistoryItem(roomKey: key, memo: memo, ok: false, note: "yt-dlp が見つかりません"))
            return
        }
        var dest = saveFolderURL
        if let folder, !folder.isEmpty {
            dest = dest.appendingPathComponent(sanitizeComponent(folder))
        }
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        } catch {
            addHistory(HistoryItem(roomKey: key, memo: memo, ok: false,
                                   note: "保存先を作成できません：\(error.localizedDescription)"))
            return
        }

        let name = sanitizeComponent(memo)
        let ts = Self.fileStamp.string(from: Date())
        let base = dest.appendingPathComponent("\(name)_\(ts)").path

        var args = ["--no-progress", "--no-part", "--remux-video", "mp4", "-f", "bv*+ba/b"]
        if let ff = Self.findBinary("ffmpeg") { args += ["--ffmpeg-location", ff] }
        args += ["-o", base + ".%(ext)s", entry.url]

        var item = HistoryItem(start: Date(), roomKey: key, memo: memo)
        appendLog("START \(key) (\(memo))")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: yt)
        p.arguments = args
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        let buf = LockedBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { buf.append(d) }
        }
        processes.append(p); writePidFile()
        recordingStart[key] = Date()
        recordingBases[key] = base
        elapsed[key] = -1
        startRecTimerIfNeeded()

        let code: Int32 = await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            p.terminationHandler = { _ in cont.resume(returning: p.terminationStatus) }
            do {
                try p.run()
                if !self.isWatching {
                    p.interrupt()
                } else {
                    self.notify("\(memo) の配信を検知しました。録画します")
                }
            } catch {
                p.terminationHandler = nil
                cont.resume(returning: -1)
            }
        }

        let stopReason = stopReasons.removeValue(forKey: key)
        processes.removeAll { $0 === p }; writePidFile()
        errPipe.fileHandleForReading.readabilityHandler = nil
        let rest = errPipe.fileHandleForReading.readDataToEndOfFile()
        if !rest.isEmpty { buf.append(rest) }
        recordingStart.removeValue(forKey: key)
        recordingBases.removeValue(forKey: key)
        fileStartTimes.removeValue(forKey: key)
        elapsed.removeValue(forKey: key)
        stopRecTimerIfIdle()

        item.end = Date()
        let found = findOutput(base: base)
        item.filePath = found ?? (base + ".mp4")
        let stderrText = buf.utf8Text

        if found == nil {
            item.ok = false
            if stderrText.contains("403") || stderrText.contains("Forbidden") {
                item.note = "SHOWROOM 側のアクセス制限で録画できませんでした（時間をおいて再試行してください）"
                handleRestriction("yt-dlp 403 \(key)")
            } else if let stopReason {
                item.note = "\(stopReason)（完成ファイルなし）"
            } else {
                item.note = "ファイルが作成されませんでした"
            }
            let last = stderrText.split(separator: "\n").suffix(3).joined(separator: " / ")
            if !last.isEmpty { appendLog("NOFILE \(key): \(last)") }
        } else if let stopReason {
            item.ok = true
            item.note = stopReason
        } else if code == 0 {
            item.ok = true
        } else if stderrText.contains("403") || stderrText.contains("Forbidden") {
            item.ok = false
            item.note = "SHOWROOM 側のアクセス制限で録画できませんでした（時間をおいて再試行してください）"
            handleRestriction("yt-dlp 403 \(key)")
        } else {
            let last = stderrText.split(separator: "\n").suffix(3).joined(separator: " / ")
            item.note = "終了コード \(code)：" + String(last.prefix(200))
            appendLog("ERROR \(key): \(item.note)")
        }
        appendLog("END \(key)")
        addHistory(item)
        notify(item.ok ? "\(memo) の録画が終了しました" : "\(memo) の録画に失敗しました")
    }

    // MARK: 録画中の経過時間

    private func startRecTimerIfNeeded() {
        guard settings.showRecTime, recTimer == nil, !recordingStart.isEmpty else { return }
        recTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var next: [String: Int] = [:]
                for (k, _) in self.recordingStart {
                    if self.fileStartTimes[k] == nil,
                       let b = self.recordingBases[k],
                       self.outputExists(base: b) {
                        self.fileStartTimes[k] = Date()
                    }
                    if let fs = self.fileStartTimes[k] {
                        next[k] = Int(Date().timeIntervalSince(fs))
                    } else {
                        next[k] = -1
                    }
                }
                self.elapsed = next
            }
        }
    }

    private func stopRecTimerIfIdle() {
        if recordingStart.isEmpty {
            recTimer?.invalidate()
            recTimer = nil
        }
    }

    private func outputExists(base: String) -> Bool {
        for ext in ["mp4", "mkv", "ts", "webm"] {
            if fm.fileExists(atPath: base + "." + ext) { return true }
        }
        return false
    }

    func recLabel(for url: String) -> String? {
        let key = roomKey(of: url)
        guard recordingStart[key] != nil else { return nil }
        guard settings.showRecTime else { return "REC" }
        guard let s = elapsed[key], s >= 0 else { return "接続中" }
        return String(format: "REC %03d:%02d", s / 60, s % 60)
    }

    func recordingCount(in folder: Folder) -> Int {
        folder.entries.filter { recordingStart[roomKey(of: $0.url)] != nil }.count
    }

    // MARK: パスとユーティリティ

    static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy年MM月dd日HH時mm分ss秒"
        f.locale = Locale(identifier: "ja_JP")
        return f
    }()
    static let logStamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    static func findYtDlp() -> String? {
        if let r = Bundle.main.resourceURL {
            let p = r.appendingPathComponent("ytdlp/yt-dlp_macos").path
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return findBinary("yt-dlp")
    }

    static func findBinary(_ name: String) -> String? {
        var candidates: [String] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent(name).path) }
        candidates += ["/usr/local/bin/\(name)", "/opt/homebrew/bin/\(name)"]
        for c in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: c, isDirectory: &isDir), !isDir.boolValue {
                return c
            }
        }
        return nil
    }

    private func sanitizeComponent(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "%", with: "％")
            .trimmingCharacters(in: .whitespaces)
        if t.isEmpty { t = "無題" }
        while t.utf8.count > 100 { t = String(t.dropLast()) }
        return t
    }

    private func findOutput(base: String) -> String? {
        for ext in ["mp4", "mkv", "ts", "webm"] {
            let p = base + "." + ext
            if fm.fileExists(atPath: p) { return p }
        }
        let url = URL(fileURLWithPath: base)
        let dir = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent
        let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let candidates = files.filter { name in
            guard name.hasPrefix(prefix) else { return false }
            if name.hasSuffix(".part") || name.hasSuffix(".ytdl") { return false }
            let rest = name.dropFirst(prefix.count)
            if rest.hasPrefix(".f"), rest.dropFirst(2).first?.isNumber == true { return false }
            return true
        }.sorted { $0.count < $1.count }
        guard let name = candidates.first else { return nil }
        return dir.appendingPathComponent(name).path
    }

    func roomKey(of url: String) -> String {
        guard let r = url.range(of: "/r/") else { return "" }
        let k = String(url[r.upperBound...])
        return k.split(separator: "?").first.map(String.init) ?? k
    }

    func isValidRoomURL(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t),
              let host = u.host?.lowercased() else { return false }
        guard host == "showroom-live.com" || host.hasSuffix(".showroom-live.com") else { return false }
        return !roomKey(of: t).isEmpty
    }

    func isDuplicateRoom(_ s: String) -> Bool {
        let k = roomKey(of: s)
        guard !k.isEmpty else { return false }
        if rootEntries.contains(where: { roomKey(of: $0.url) == k }) { return true }
        for f in folders where f.entries.contains(where: { roomKey(of: $0.url) == k }) { return true }
        return false
    }

    private func notify(_ msg: String) {
        let content = UNMutableNotificationContent()
        content.title = "SRec"
        content.body = msg
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func revealInFinder(_ path: String) {
        let p = (path as NSString).expandingTildeInPath
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
    }

    func openRawLog() {
        appendLog("--- ログを開きました ---")
        NSWorkspace.shared.open(logURL)
    }

    func openSupportFolder() {
        NSWorkspace.shared.open(appSupport)
    }

    func openLicenses() {
        if let r = Bundle.main.resourceURL {
            NSWorkspace.shared.open(r)
        }
    }

    private func appendLog(_ s: String) {
        let line = "\(Self.logStamp.string(from: Date())) \(s)\n"
        if !fm.fileExists(atPath: logURL.path) { try? "".write(to: logURL, atomically: true, encoding: .utf8) }
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        }
    }

    // MARK: リスト（フォルダなし＋フォルダ）

    func loadList() {
        guard let txt = try? String(contentsOf: listURL, encoding: .utf8) else { return }
        let lines = txt.components(separatedBy: "\n")
        var root: [Entry] = []
        var result: [Folder] = []
        var current: [Entry] = []
        var currentName: String? = nil

        func flush() {
            if let name = currentName {
                result.append(Folder(name: name, entries: current))
            } else {
                root = current
            }
            current = []
        }

        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("[") && line.hasSuffix("]") && line.count > 2 {
                flush()
                currentName = String(line.dropFirst().dropLast())
                i += 1
                continue
            }
            if line.isEmpty { i += 1; continue }
            if line.hasPrefix("http") {
                current.append(Entry(memo: "", url: line))
                i += 1
            } else if i + 1 < lines.count {
                let next = lines[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if next.hasPrefix("http") {
                    current.append(Entry(memo: line, url: next))
                    i += 2
                } else {
                    i += 1
                }
            } else {
                i += 1
            }
        }
        flush()
        rootEntries = root
        folders = result
    }

    func saveList() {
        var out = ""
        for e in rootEntries { out += "\(e.memo)\n\(e.url)\n" }
        for f in folders {
            out += "\n[\(f.name)]\n"
            for e in f.entries { out += "\(e.memo)\n\(e.url)\n" }
        }
        do {
            try out.write(to: listURL, atomically: true, encoding: .utf8)
        } catch {
            appendLog("LIST SAVE FAILED: \(error.localizedDescription)")
        }
    }

    func addEntry(memo: String, url: String, to folderID: UUID?) {
        let e = Entry(memo: memo.trimmingCharacters(in: .whitespaces),
                      url: url.trimmingCharacters(in: .whitespaces))
        if let id = folderID, let idx = folders.firstIndex(where: { $0.id == id }) {
            folders[idx].entries.append(e)
        } else {
            rootEntries.append(e)
        }
        saveList()
        reconcilePollers()
    }

    func addEntryWithLookup(memo: String, url: String, to folderID: UUID?) {
        let trimmedMemo = memo.trimmingCharacters(in: .whitespaces)
        let trimmedURL = url.trimmingCharacters(in: .whitespaces)
        if !trimmedMemo.isEmpty {
            addEntry(memo: trimmedMemo, url: trimmedURL, to: folderID)
            return
        }
        Task {
            let name = await fetchRoomName(trimmedURL)
            self.addEntry(memo: name, url: trimmedURL, to: folderID)
        }
    }

    private func fetchRoomName(_ url: String) async -> String {
        let key = roomKey(of: url)
        guard !key.isEmpty else { return "" }
        guard let u = URL(string: "https://www.showroom-live.com/api/room/status?room_url_key=\(key)") else { return "" }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONDecoder().decode(RoomStatus.self, from: data),
              let name = obj.room_name else { return "" }
        return name
    }

    func isRecordingEntry(_ id: UUID, from folderID: UUID?) -> Bool {
        let entry: Entry?
        if let fid = folderID, let idx = folders.firstIndex(where: { $0.id == fid }) {
            entry = folders[idx].entries.first { $0.id == id }
        } else {
            entry = rootEntries.first { $0.id == id }
        }
        guard let e = entry else { return false }
        return recordingStart[roomKey(of: e.url)] != nil
    }

    func removeEntry(_ id: UUID, from folderID: UUID?) {
        if isRecordingEntry(id, from: folderID) { return }
        if let fid = folderID, let idx = folders.firstIndex(where: { $0.id == fid }) {
            folders[idx].entries.removeAll { $0.id == id }
        } else {
            rootEntries.removeAll { $0.id == id }
        }
        saveList()
        reconcilePollers()
    }

    func addFolder() {
        folders.append(Folder(name: "新しいフォルダ", entries: []))
        saveList()
    }

    func removeFolder(_ id: UUID) {
        if let f = folders.first(where: { $0.id == id }),
           f.entries.contains(where: { recordingStart[roomKey(of: $0.url)] != nil }) {
            return
        }
        folders.removeAll { $0.id == id }
        saveList()
        reconcilePollers()
    }

    // MARK: 履歴

    private func addHistory(_ item: HistoryItem) {
        history.insert(item, at: 0)
        let lim = max(1, settings.historyLimit)
        if history.count > lim { history = Array(history.prefix(lim)) }
        saveHistory()
    }

    func saveHistory() {
        guard let d = try? JSONEncoder().encode(history) else {
            appendLog("HISTORY ENCODE FAILED")
            return
        }
        do {
            try d.write(to: historyURL, options: .atomic)
        } catch {
            appendLog("HISTORY SAVE FAILED: \(error.localizedDescription)")
        }
    }

    func loadHistory() {
        if let d = try? Data(contentsOf: historyURL),
           let h = try? JSONDecoder().decode([HistoryItem].self, from: d) { history = h }
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
        appendLog("HISTORY CLEARED")
    }

    // MARK: 設定

    func loadSettings() {
        if let d = try? Data(contentsOf: settingsURL),
           let s = try? JSONDecoder().decode(Settings.self, from: d) { settings = s }
    }
    func saveSettings() {
        if let d = try? JSONEncoder().encode(settings) { try? d.write(to: settingsURL, options: .atomic) }
    }
    func applySettings() {
        if settings.showResources {
            startResourceTimer()
        } else {
            resourceTimer?.invalidate(); resourceTimer = nil; resourceText = ""
        }
        if settings.showRecTime {
            startRecTimerIfNeeded()
        } else {
            recTimer?.invalidate(); recTimer = nil
        }
    }

    // MARK: リソース表示

    func startResourceTimer() {
        resourceTimer?.invalidate()
        resourceTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(1, settings.refreshInterval)), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshResources()
            }
        }
        Task { await refreshResources() }
    }

    func refreshResources() async {
        guard settings.showResources else { resourceText = ""; return }
        let free = freeDiskGB()
        let running = processes.filter { $0.isRunning }
        let pids = running.map { $0.processIdentifier }
        let ownMB = srecOwnMemoryMB()
        let recMB = await Task.detached(priority: .utility) { () -> Double in
            var total = 0.0
            for pid in pids { total += Double(srecRSSKB(of: pid)) / 1024.0 }
            return total
        }.value
        resourceText = String(
            format: "メモリ %.0fMB（本体 %.0fMB ／ 録画 %.0fMB）／ 空き %.1fGB",
            ownMB + recMB, ownMB, recMB, free
        )
    }

    private func freeDiskGB() -> Double {
        var url = saveFolderURL
        if !fm.fileExists(atPath: url.path) { url = fm.homeDirectoryForCurrentUser }
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]), let cap = v.volumeAvailableCapacity {
            return Double(cap) / 1e9
        }
        return 0
    }

    // MARK: 更新チェック

    func checkForUpdates(showNoUpdate: Bool = false) async {
        guard !Self.repo.hasPrefix("your-github-account") else {
            if showNoUpdate { updateText = "配布リポジトリが未設定です" }
            return
        }
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let rel = try? JSONDecoder().decode(ReleaseInfo.self, from: data) else {
            if showNoUpdate { updateText = "更新情報の取得に失敗しました" }
            return
        }
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        let latest = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
        let cur = current.hasPrefix("v") ? String(current.dropFirst()) : current
        if latest.compare(cur, options: .numeric) == .orderedDescending {
            updateText = "新バージョン \(rel.tag_name) があります\n\n\(rel.body ?? "")"
        } else if showNoUpdate {
            updateText = "最新です（\(cur)）"
        }
    }
}

// MARK: - 画面

struct ContentView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        TabView {
            WatchView().tabItem { Label("監視", systemImage: "dot.radiowaves.left") }
            HistoryView().tabItem { Label("履歴", systemImage: "clock") }
            SettingsView().tabItem { Label("設定", systemImage: "gearshape") }
        }
        .frame(minWidth: 900, minHeight: 600)
    }
}

struct WatchView: View {
    @EnvironmentObject var app: AppState
    @State private var newMemo = ""
    @State private var newURL = ""
    @State private var target: UUID? = nil
    @State private var expanded = Set<UUID>()
    @State private var editMode = false

    private var urlOK: Bool { app.isValidRoomURL(newURL) }
    private var duplicated: Bool { urlOK && app.isDuplicateRoom(newURL) }
    private var canAdd: Bool { urlOK && !duplicated }

    // 列幅。nameWidth を変えると URL の開始位置が動く
    private let statusWidth: CGFloat = 110
    private let nameWidth: CGFloat = 400
    private let colPad: CGFloat = 10
    // ヘッダーをリストの行と揃えるための左余白
    private let headerInset: CGFloat = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(app.isWatching ? "監視中（\(app.totalEntryCount)件）" : "停止中")
                    .font(.headline)
                if !app.recordingStart.isEmpty {
                    Text("／ 録画中 \(app.recordingStart.count)本")
                        .font(.headline)
                        .foregroundStyle(.red)
                }
                if !app.restrictionLabel.isEmpty {
                    Text("／ \(app.restrictionLabel)")
                        .font(.headline)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("＋ フォルダ") { app.addFolder() }
                Button(editMode ? "編集を終了" : "編集") { editMode.toggle() }
                if app.isWatching {
                    Button("監視を停止") { app.stopWatching() }
                } else {
                    Button("監視を開始") { app.startWatching() }
                }
            }
            .padding(.horizontal)

            if !app.dependencyWarning.isEmpty {
                Text(app.dependencyWarning)
                    .font(.caption).foregroundStyle(.red)
                    .padding(.horizontal)
            }

            if !app.warmupText.isEmpty {
                Text(app.warmupText)
                    .font(.caption).foregroundStyle(.orange)
                    .padding(.horizontal)
            }

            VStack(spacing: 0) {
                headerRow
                    .padding(.horizontal, headerInset)
                    .padding(.bottom, 2)

                List {
                    ForEach($app.folders) { $f in
                        Group {
                            folderRow(f: $f)
                            if expanded.contains(f.id) {
                                ForEach($f.entries) { $e in
                                    row(e: $e, folderID: f.id)
                                }
                            }
                        }
                    }
                    ForEach($app.rootEntries) { $e in
                        row(e: $e, folderID: nil)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("ルーム名").font(.caption)
                    TextField("", text: $newMemo).frame(width: 210)
                    Text("URL").font(.caption)
                    TextField("https://www.showroom-live.com/r/…", text: $newURL)
                }
                HStack {
                    Text("追加先").font(.caption)
                    Picker("", selection: $target) {
                        Text("フォルダなし").tag(UUID?.none)
                        ForEach(app.folders) { f in
                            Text(f.name).tag(Optional(f.id))
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                    Button("録画リストに追加") {
                        app.addEntryWithLookup(memo: newMemo, url: newURL, to: target)
                        newMemo = ""; newURL = ""
                    }
                    .disabled(!canAdd)
                }
                if !newURL.isEmpty && !urlOK {
                    Text("URL の形式が正しくありません。https://www.showroom-live.com/r/… の形で入力してください。")
                        .font(.caption2).foregroundStyle(.red)
                } else if duplicated {
                    Text("このルームはすでに登録されています。")
                        .font(.caption2).foregroundStyle(.orange)
                } else {
                    Text("フォルダを選ばない場合は、保存先の直下に録画されます。ルーム名を空欄にすると、URL から名前を取得します。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal)

            if app.settings.showResources {
                Text(app.resourceText).font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
            if !app.updateText.isEmpty {
                Text(app.updateText).font(.caption).foregroundStyle(.orange).padding(.horizontal)
            }
        }
        .padding(.vertical)
        .onChange(of: app.rootEntries) {
            app.saveList()
            app.reconcilePollers()
        }
        .onChange(of: app.folders) {
            app.saveList()
            app.reconcilePollers()
        }
    }

    // MARK: 一覧のヘッダー

    private var headerRow: some View {
        HStack(spacing: 0) {
            Text("状態")
                .frame(width: statusWidth, alignment: .leading)
            Text("ルーム名")
                .padding(.leading, colPad)
                .frame(width: nameWidth, alignment: .leading)
            Text("URL")
                .padding(.leading, colPad)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
    }

    // MARK: フォルダ行

    @ViewBuilder
    private func folderRow(f: Binding<Folder>) -> some View {
        let id = f.wrappedValue.id
        let isOpen = expanded.contains(id)
        let count = app.recordingCount(in: f.wrappedValue)
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 12)
                Image(systemName: "folder")
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isOpen { expanded.remove(id) } else { expanded.insert(id) }
            }

            if count > 0 {
                Text("● \(count)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if editMode {
                TextField("フォルダ名", text: f.name)
                    .textFieldStyle(.plain)
                    .frame(width: 230)
            } else {
                Text(f.wrappedValue.name.isEmpty ? "(無題)" : f.wrappedValue.name)
                    .lineLimit(1)
                    .textSelection(.enabled)
                    .help(f.wrappedValue.name)
            }
            Text("（\(f.wrappedValue.entries.count)件）")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            if editMode {
                Button("削除") {
                    let folderID = f.wrappedValue.id
                    DispatchQueue.main.async { app.removeFolder(folderID) }
                }
                .buttonStyle(.borderless)
                .disabled(count > 0)
                .help(count > 0 ? "録画中の部屋が含まれているため削除できません" : "")
            }
        }
    }

    // MARK: 部屋の行

    @ViewBuilder
    private func row(e: Binding<Entry>, folderID: UUID?) -> some View {
        let label = app.recLabel(for: e.wrappedValue.url)
        HStack(spacing: 0) {
            Group {
                if let label {
                    Text("● \(label)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(label == "接続中" ? Color.orange : Color.red)
                } else {
                    Text("")
                }
            }
            .frame(width: statusWidth, alignment: .leading)

            if editMode {
                TextField("ルーム名", text: e.memo)
                    .textFieldStyle(.plain)
                    .padding(.leading, colPad)
                    .frame(width: nameWidth, alignment: .leading)

                TextField("URL", text: e.url)
                    .textFieldStyle(.plain)
                    .padding(.leading, colPad)

                Button("削除") {
                    let id = e.wrappedValue.id
                    DispatchQueue.main.async { app.removeEntry(id, from: folderID) }
                }
                .buttonStyle(.borderless)
                .disabled(label != nil)
                .help(label != nil ? "録画中は削除できません" : "")
                .padding(.leading, 8)
            } else {
                Text(e.wrappedValue.memo.isEmpty ? "(名前なし)" : e.wrappedValue.memo)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(e.wrappedValue.memo)
                    .padding(.leading, colPad)
                    .frame(width: nameWidth, alignment: .leading)

                Text(e.wrappedValue.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(e.wrappedValue.url)
                    .padding(.leading, colPad)
            }

            Spacer(minLength: 0)
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject var app: AppState
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("履歴 \(app.history.count)件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("履歴を消去") { confirmClear = true }
                    .disabled(app.history.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            List(app.history) { h in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(h.startText).font(.caption).foregroundStyle(.secondary)
                        Text(h.memo).lineLimit(1)
                        Spacer()
                        Text(h.durationText).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(h.ok ? "成功" : "失敗").font(.caption).foregroundStyle(h.ok ? .green : .red)
                        if !h.note.isEmpty {
                            Text(h.note).font(.caption2).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !h.filePath.isEmpty { app.revealInFinder(h.filePath) }
                }
                .help(h.note)
            }
            .overlay {
                if app.history.isEmpty { Text("履歴はまだありません").foregroundStyle(.secondary) }
            }
        }
        .confirmationDialog("履歴を消去しますか？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("消去する", role: .destructive) { app.clearHistory() }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("この操作は取り消せません。")
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    private let intervals = [1, 5, 10, 30, 60, 300]
    private let monitorOptions = [10, 20, 30, 60, 120, 300]
    private let graceOptions = [30, 60, 120, 300, 600]

    var body: some View {
        ScrollView {
            Form {
                Stepper("履歴の上限：\(app.settings.historyLimit)件", value: $app.settings.historyLimit, in: 1...1000, step: 10)
                HStack {
                    Text("保存先フォルダ")
                    TextField("保存先", text: $app.settings.saveFolder)
                    Button("選択…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.canCreateDirectories = true
                        panel.directoryURL = app.saveFolderURL
                        if panel.runModal() == .OK, let u = panel.url {
                            app.settings.saveFolder = u.path
                            app.saveSettings()
                        }
                    }
                }
                Picker("監視間隔", selection: $app.settings.monitorInterval) {
                    ForEach(monitorOptions, id: \.self) { Text("\($0)秒").tag($0) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("短くすると SHOWROOM からアクセス制限を受けることがあります。")
                    Text("30秒以上を推奨します。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                Toggle("アクセス制限（403）を受けたら監視を停止", isOn: $app.settings.stopOnRestriction)
                Text(app.settings.stopOnRestriction
                     ? "停止したあとは「監視を開始」を押すまで再開しません。"
                     : "停止せず、設定した監視間隔で確認を続けます。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Toggle("録画中の経過時間を表示", isOn: $app.settings.showRecTime)
                Toggle("起動時にアプリの更新を確認", isOn: $app.settings.checkUpdates)
                Toggle("リソース表示", isOn: $app.settings.showResources)
                Picker("表示の更新間隔", selection: $app.settings.refreshInterval) {
                    ForEach(intervals, id: \.self) { Text("\($0)秒").tag($0) }
                }
                .disabled(!app.settings.showResources)
                Picker("停止時の最大待ち時間", selection: $app.settings.stopGraceSeconds) {
                    ForEach(graceOptions, id: \.self) { Text("\($0)秒").tag($0) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("録画を止めたあと、mp4への変換が終わるまで待つ上限です。")
                    Text("超えると強制終了します。")
                    Text("アプリ終了時に録画中だった場合も同じ時間まで待ちます。")
                    Text("重いMacや外付けHDDでは長めにしてください。")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                Text("通知の状態：\(app.notificationStatus)")
                Text("通知は「システム設定 > 通知」で管理できます。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("更新を確認") { Task { await app.checkForUpdates(showNoUpdate: true) } }
                    Button("生ログを開く") { app.openRawLog() }
                    Button("設定フォルダを開く") { app.openSupportFolder() }
                    Button("ライセンス情報") { app.openLicenses() }
                }
                if !app.updateText.isEmpty {
                    Text(app.updateText).font(.caption).foregroundStyle(.secondary)
                }
                Text("監視中の追加・削除はすぐに反映されます。録画中の部屋は削除できません。")
                    .font(.caption2).foregroundStyle(.secondary)
                Divider()
                Text("SRec \(app.appVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: app.settings) {
            app.saveSettings()
            app.applySettings()
        }
    }
}

// MARK: - エントリポイント

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        Task { @MainActor in
            AppState.shared.requestNotificationIfNeeded()
        }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .sound])
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await AppState.shared.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct SRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var app = AppState.shared

    var body: some Scene {
        WindowGroup("SRec") {
            ContentView().environmentObject(app)
        }
    }
}

// MARK: - メモリ計測（MainActor の外で動かすためグローバルに置く）

func srecOwnMemoryMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { p in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), p, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Double(info.resident_size) / 1024.0 / 1024.0
}

func srecRSSKB(of pid: pid_t) -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ps")
    p.arguments = ["-o", "rss=", "-p", String(pid)]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return 0 }
    p.waitUntilExit()
    let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
}