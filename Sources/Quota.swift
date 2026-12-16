import Foundation
import Security

struct Limit: Identifiable {
    let name: String
    let used: Double
    let reset: Date?
    var id: String { name }
    var remaining: Int { Int((100 - used).rounded()) }
}

extension Array where Element == Limit {
    var fiveHourLimit: Limit? {
        filter { $0.name == "5 小时" || $0.name.hasSuffix(" · 5 小时") }
            .max { $0.used < $1.used }
    }
}

/// How a failed quota query should affect cached values and the next attempt.
enum QuotaFailure: String {
    /// The account cannot answer until the user signs in or configures a key.
    case auth
    /// The service answered, but not with quota we can show.
    case invalid
    case rateLimited
    /// Timeout or network trouble: the previous value may still be current.
    case transient
}

struct QuotaError: LocalizedError {
    let message: String
    let failure: QuotaFailure
    let retryAfter: TimeInterval?
    var errorDescription: String? { message }

    init(_ message: String, _ failure: QuotaFailure = .invalid, retryAfter: TimeInterval? = nil) {
        self.message = message
        self.failure = failure
        self.retryAfter = retryAfter
    }
}

/// Locally computed waits are capped; a longer server deadline still takes precedence.
enum QuotaBackoff {
    static let cap: TimeInterval = 1800

    static func delay(_ failure: QuotaFailure, failures: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let base: TimeInterval = failure == .rateLimited ? 300 : 60
        let local = min(cap, base * pow(2, Double(max(0, min(failures, 8) - 1))))
        return max(local, retryAfter ?? 0)
    }
}

enum QuotaProvider: String, CaseIterable {
    case codex = "Codex"
    case glm = "智谱 GLM"
}

enum CredentialState: String {
    case checking = "正在检查钥匙串"
    case saved = "已保存到 macOS 钥匙串"
    case missing = "尚未保存密钥"
    case unavailable = "钥匙串当前不可读取"
}

enum QuotaService {
    private static let keyQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.simon.liuhaier.glm",
        kSecAttrAccount as String: "coding-plan"
    ]

    static func glmCredentialState() -> CredentialState {
        var query = keyQuery
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess: return .saved
        case errSecItemNotFound: return .missing
        default: return .unavailable
        }
    }

    private static func glmKey() throws -> String {
        var query = keyQuery
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { throw QuotaError("请在设置中添加个人 Coding Plan API Key", .auth) }
        guard status == errSecSuccess, let data = result as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw QuotaError("无法读取智谱钥匙串密钥，请检查 macOS 授权后刷新", .auth)
        }
        return key
    }

    static func saveKey(_ value: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 1024, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw QuotaError("请输入有效的 Coding Plan API Key")
        }
        let data = Data(key.utf8)
        var status = SecItemUpdate(keyQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = keyQuery
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw QuotaError("无法写入钥匙串（\(status)）") }
    }

    static func removeKey() throws {
        let status = SecItemDelete(keyQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw QuotaError("无法移除钥匙串中的密钥（\(status)）")
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func glm() async throws -> [Limit] {
        let key = try glmKey()
        var request = URLRequest(url: URL(string: "https://bigmodel.cn/api/monitor/usage/quota/limit")!, timeoutInterval: 12)
        request.setValue(key, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw QuotaError("智谱未返回额度状态", .transient) }
        if http.statusCode != 200 { throw glmHTTPError(http) }
        return try parseGLM(data)
    }

    static func glmHTTPError(_ response: HTTPURLResponse, now: Date = .now) -> QuotaError {
        let status = response.statusCode
        let failure: QuotaFailure
        switch status {
        case 401, 403: failure = .auth
        case 429: failure = .rateLimited
        case 408, 425, 500...599: failure = .transient
        default: failure = .invalid
        }
        let delay = failure == .rateLimited || status == 503
            ? retryDelay(response.value(forHTTPHeaderField: "Retry-After"), now: now) : nil
        return QuotaError("智谱额度查询失败（HTTP \(status)）", failure, retryAfter: delay)
    }

    private static func retryDelay(_ header: String?, now: Date) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = UInt64(value) {
            return TimeInterval(seconds)
        }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        return parser.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    static func parseGLM(_ data: Data) throws -> [Limit] {
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard root?["success"] as? Bool != false,
              [nil, 0, 200].contains(root?["code"] as? Int),
              let result = root?["data"] as? [String: Any],
              let rows = result["limits"] as? [[String: Any]] else {
            throw QuotaError("智谱未返回有效的个人套餐额度", .invalid)
        }
        return try requireLimits(rows.enumerated().compactMap { index, row in
            let unit = row["unit"] as? Int
            let count = row["number"] as? Int
            let name: String
            switch (unit, count) {
            case (3, 5): name = "5 小时"
            case (6, 1): name = "每周"
            case (5, 1): name = "每月"
            default: name = "额度 \(index + 1)"
            }
            return limit(name, row["percentage"], row["nextResetTime"])
        })
    }

    static func parseCodex(_ result: [String: Any]) throws -> [Limit] {
        let groups = result["rateLimitsByLimitId"] as? [String: [String: Any]] ?? [:]
        let buckets = groups.isEmpty ? ["codex": result["rateLimits"] as? [String: Any] ?? [:]] : groups
        return try requireLimits(buckets.keys.sorted().flatMap { id -> [Limit] in
            guard let group = buckets[id] else { return [] }
            return ["primary", "secondary"].compactMap { slot in
                guard let row = group[slot] as? [String: Any] else { return nil }
                let minutes = row["windowDurationMins"] as? Int ?? 0
                let duration: String
                switch minutes {
                case 10080: duration = "每周"
                case 0: duration = slot == "primary" ? "主要周期" : "次要周期"
                default: duration = minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
                }
                let prefix = buckets.count > 1 ? "\(group["limitName"] as? String ?? id) · " : ""
                return limit(prefix + duration, row["usedPercent"], row["resetsAt"])
            }
        })
    }

    private static func limit(_ name: String, _ value: Any?, _ reset: Any?) -> Limit? {
        guard let used = value as? NSNumber, CFGetTypeID(used) != CFBooleanGetTypeID(),
              (0...100).contains(used.doubleValue) else { return nil }
        let time = (reset as? NSNumber)?.doubleValue ?? 0
        let date = time > 0 && time.isFinite ? Date(timeIntervalSince1970: time > 1e11 ? time / 1000 : time) : nil
        return Limit(name: name, used: used.doubleValue, reset: date)
    }

    private static func requireLimits(_ values: [Limit]) throws -> [Limit] {
        guard !values.isEmpty else { throw QuotaError("当前账户未返回可显示的额度", .invalid) }
        return values
    }

    static func codexExecutable() -> String? {
        let paths = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                     NSHomeDirectory() + "/.local/bin/codex",
                     "/Applications/Codex.app/Contents/Resources/codex"]
        return paths.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static func codexProcess(arguments: [String]) -> Process? {
        guard let executable = codexExecutable() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        // Finder's PATH omits Homebrew, so npm's Codex launcher can miss Node.js.
        var environment = ProcessInfo.processInfo.environment
        var path = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let executableDirectory = URL(fileURLWithPath: executable).deletingLastPathComponent().path
        for directory in [executableDirectory, "/opt/homebrew/bin", "/usr/local/bin"] where !path.contains(directory) {
            path.append(directory)
        }
        environment["PATH"] = path.joined(separator: ":")
        process.environment = environment
        return process
    }

    static func codex() throws -> [Limit] {
        guard let process = codexProcess(arguments: ["app-server", "--listen", "stdio://"]) else {
            throw QuotaError("请先安装并登录 Codex CLI", .auth)
        }
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let connection = CodexConnection(output.fileHandleForReading)
        try process.run()
        output.fileHandleForWriting.closeFile()
        input.fileHandleForReading.closeFile()
        defer {
            input.fileHandleForWriting.closeFile()
            if process.isRunning { process.terminate() }
            connection.stop()
        }
        func send(_ message: [String: Any]) throws {
            let line = try JSONSerialization.data(withJSONObject: message) + Data([10])
            try input.fileHandleForWriting.write(contentsOf: line)
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "liuhaier", "version": "0.1.0"]]])
        _ = try connection.reply(1)
        try send(["method": "initialized"])
        try send(["id": 2, "method": "account/rateLimits/read"])
        return try parseCodex(connection.reply(2))
    }
}

private final class CodexConnection: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSCondition()
    private var buffer = Data()
    private var replies: [Int: [String: Any]] = [:]
    private var ended = false

    init(_ handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [weak self] handle in self?.receive(handle.availableData) }
    }

    func stop() { handle.readabilityHandler = nil }

    private func receive(_ chunk: Data) {
        lock.lock()
        defer { lock.broadcast(); lock.unlock() }
        if chunk.isEmpty || buffer.count + chunk.count > 2_000_000 {
            ended = true
            return
        }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let id = object["id"] as? Int, (1...2).contains(id) {
                replies[id] = object
            }
        }
    }

    func reply(_ id: Int) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(12)
        lock.lock()
        defer { lock.unlock() }
        while replies[id] == nil && !ended {
            if !lock.wait(until: deadline) { break }
        }
        guard let frame = replies.removeValue(forKey: id) else { throw QuotaError("Codex 额度查询未收到响应", .transient) }
        guard let result = frame["result"] as? [String: Any] else {
            let message = (frame["error"] as? [String: Any])?["message"] as? String ?? ""
            if message.localizedCaseInsensitiveContains("auth") || message.localizedCaseInsensitiveContains("login") {
                throw QuotaError("请在 Codex CLI 中确认 ChatGPT 登录", .auth)
            }
            throw QuotaError("Codex 暂时无法查询账户额度", .transient)
        }
        return result
    }
}
