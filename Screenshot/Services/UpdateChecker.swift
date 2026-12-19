//
//  UpdateChecker.swift
//  职责：GitHub Releases 版本检查（仅用于 GitHub 分发的包）。
//  - 启动后最多每 24 小时自动检查一次，发现新版本时通过非抢焦点 Toast 提示
//  - 设置面板「通用 → 版本与更新」支持手动检查并打开下载
//  - 仅请求公开的 GitHub Releases API 获取版本信息，不上传任何本机数据
//  - App Store 版本（存在 _MASReceipt）不自动检查，由 App Store 负责更新
//

import AppKit
import Combine
import Foundation

struct UpdateReleaseInfo: Equatable, Sendable {
    /// 归一化后的版本号，如 1.0.2
    let version: String
    let tagName: String
    let htmlURL: URL
    let dmgURL: URL?
    let notes: String
}

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    @Published private(set) var isChecking = false
    @Published private(set) var availableUpdate: UpdateReleaseInfo?

    private let releasesAPI = URL(string: "https://api.github.com/repos/snsogbl/mShot/releases/latest")!
    private let defaults = UserDefaults.standard

    private enum Keys {
        static let lastAutoCheckAt = "update.lastAutoCheckAt"
        static let lastNotifiedVersion = "update.lastNotifiedVersion"
    }

    private enum CheckResult {
        case upToDate(latestTag: String)
        case updateAvailable(UpdateReleaseInfo)
        case failed(String)
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
        let tag_name: String
        let name: String?
        let html_url: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    private struct GitHubError: Decodable {
        let message: String
    }

    private init() {}

    // MARK: - 当前版本信息

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    static var currentVersionDisplay: String {
        let build = currentBuild.trimmingCharacters(in: .whitespacesAndNewlines)
        return build.isEmpty ? currentVersion : "\(currentVersion) (\(build))"
    }

    /// 是否为 App Store 安装包（存在实际收据文件）；App Store 版本由系统更新，不查询 GitHub。
    /// 注意：macOS 上非 App Store 应用的 appStoreReceiptURL 也可能返回一个不存在的 URL，
    /// 必须检查收据文件是否真实存在。
    static var isAppStoreBuild: Bool {
        let receipt = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("_MASReceipt", isDirectory: true)
            .appendingPathComponent("receipt", isDirectory: false)
        return FileManager.default.fileExists(atPath: receipt.path)
    }

    // MARK: - 自动检查

    /// 启动后调度一次自动检查；距离上次检查不足 24 小时则跳过
    func scheduleAutomaticCheckIfNeeded() {
        guard AppSettings.shared.autoCheckUpdates, !Self.isAppStoreBuild else { return }
        let now = Date().timeIntervalSince1970
        let last = defaults.double(forKey: Keys.lastAutoCheckAt)
        if last > 0, now - last < 24 * 3600 { return }

        // 稍等片刻再请求，避免和启动瞬间的菜单栏/权限状态刷新抢资源
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            Task { @MainActor in
                await self?.performAutomaticCheck()
            }
        }
    }

    private func performAutomaticCheck() async {
        guard !isChecking, AppSettings.shared.autoCheckUpdates, !Self.isAppStoreBuild else { return }
        isChecking = true
        defer { isChecking = false }

        let result = await fetchLatestRelease()
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastAutoCheckAt)

        guard case .updateAvailable(let release) = result else { return }
        availableUpdate = release

        // 同一版本只弹一次非打扰 Toast；设置面板仍会持续显示发现新版本
        let notified = defaults.string(forKey: Keys.lastNotifiedVersion)
        if notified != release.version {
            defaults.set(release.version, forKey: Keys.lastNotifiedVersion)
            ToastPresenter.shared.show("发现新版本 \(release.tagName) · 在设置 → 通用中查看", duration: 4.0)
        }
    }

    // MARK: - 手动检查

    /// 用户在设置中点击「检查更新」时调用：结果通过弹窗明确反馈
    func checkManually() async {
        guard !isChecking else { return }
        isChecking = true
        let result = await fetchLatestRelease()
        isChecking = false
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastAutoCheckAt)

        switch result {
        case .upToDate(let latestTag):
            availableUpdate = nil
            presentAlert(message: "已是最新版本",
                         informative: "当前版本：\(Self.currentVersionDisplay)\nGitHub 最新版本：\(latestTag)",
                         buttons: ["好"])
        case .updateAvailable(let release):
            availableUpdate = release
            let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            var informative = "当前版本：\(Self.currentVersionDisplay)\n最新版本：\(release.tagName)"
            if !notes.isEmpty {
                let preview = String(notes.prefix(700))
                informative += "\n\n" + preview + (notes.count > 700 ? "…" : "")
            }
            let response = presentAlert(message: "发现新版本 \(release.tagName)",
                                        informative: informative,
                                        buttons: ["前往下载", "稍后"])
            if response == .alertFirstButtonReturn {
                openRelease(release)
            }
        case .failed(let message):
            presentAlert(message: "检查更新失败",
                         informative: message,
                         buttons: ["好"])
        }
    }

    /// 打开该版本的下载文件（DMG），不存在时退回 GitHub Release 页面
    func openRelease(_ release: UpdateReleaseInfo) {
        NSWorkspace.shared.open(release.dmgURL ?? release.htmlURL)
    }

    // MARK: - 网络请求与解析

    private func fetchLatestRelease() async -> CheckResult {
        var request = URLRequest(url: releasesAPI)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("mShot/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("未收到有效的服务器响应。")
            }
            if http.statusCode == 404 {
                return .failed("仓库还没有发布任何正式版本。")
            }
            guard (200..<300).contains(http.statusCode) else {
                if let apiError = try? JSONDecoder().decode(GitHubError.self, from: data),
                   !apiError.message.isEmpty {
                    if http.statusCode == 403, apiError.message.lowercased().contains("rate limit") {
                        return .failed("GitHub API 请求过于频繁，请稍后再试。")
                    }
                    return .failed("GitHub API 返回错误（\(http.statusCode)）：\(apiError.message)")
                }
                return .failed("GitHub 服务器返回状态码 \(http.statusCode)。")
            }

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard release.draft != true, release.prerelease != true else {
                return .failed("最新发布为草稿或预发布版本。")
            }
            let htmlURL = URL(string: release.html_url)
                ?? URL(string: "https://github.com/snsogbl/mShot/releases")!
            let dmgAsset = release.assets?.first { $0.name.lowercased().hasSuffix(".dmg") }
            let dmgURL = dmgAsset.flatMap { URL(string: $0.browser_download_url) }
            let normalized = Self.normalizedVersion(release.tag_name)
            let info = UpdateReleaseInfo(version: normalized,
                                         tagName: release.tag_name,
                                         htmlURL: htmlURL,
                                         dmgURL: dmgURL,
                                         notes: release.body ?? "")

            if Self.compareVersions(normalized, Self.currentVersion) == .orderedDescending {
                return .updateAvailable(info)
            }
            return .upToDate(latestTag: release.tag_name)
        } catch let error as URLError where error.code == .timedOut {
            return .failed("请求超时，请检查网络后重试。")
        } catch {
            return .failed("无法连接 GitHub：\(error.localizedDescription)")
        }
    }

    // MARK: - 版本比较

    /// 去掉前导 v/V，保留数字与点；例如 "v1.0.2" → "1.0.2"
    static func normalizedVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    /// 按数字段比较版本号；段数不同时缺失段按 0 处理
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = versionComponents(lhs)
        let b = versionComponents(rhs)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    private static func versionComponents(_ raw: String) -> [Int] {
        var s = normalizedVersion(raw)
        var numeric = ""
        for ch in s {
            if ch.isNumber || ch == "." {
                numeric.append(ch)
            } else {
                break
            }
        }
        s = numeric
        guard !s.isEmpty else { return [] }
        return s.split(separator: ".").map { Int($0) ?? 0 }
    }

    // MARK: - 弹窗

    @discardableResult
    private func presentAlert(message: String, informative: String, buttons: [String]) -> NSApplication.ModalResponse {
        AppActivation.bringToFront()
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = message
        alert.informativeText = informative
        for title in buttons {
            alert.addButton(withTitle: title)
        }
        return alert.runModal()
    }
}
