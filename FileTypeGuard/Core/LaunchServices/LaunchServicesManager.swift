import Foundation
import AppKit
import ApplicationServices
import UniformTypeIdentifiers
import CoreServices

/// Launch Services 管理器
/// 封装 macOS Launch Services API，用于读取和设置文件类型关联
final class LaunchServicesManager: AssociationService {

    // MARK: - Error Types

    enum LSError: Error {
        case notFound
        case setFailed(OSStatus)
        case invalidUTI
        case unknown(OSStatus)

        var localizedDescription: String {
            switch self {
            case .notFound:
                return "未找到默认应用"
            case .setFailed(let status):
                return "设置文件关联失败，错误码: \(status)"
            case .invalidUTI:
                return "无效的 UTI"
            case .unknown(let status):
                return "未知错误，错误码: \(status)"
            }
        }
    }

    // MARK: - Singleton

    static let shared = LaunchServicesManager()
    private init() {}

    // MARK: - Public Methods

    /// 获取指定 UTI 的默认打开应用
    /// - Parameter uti: 统一类型标识符 (Uniform Type Identifier)，如 "com.adobe.pdf"
    /// - Returns: 默认应用的 Bundle ID，如 "com.apple.Preview"
    /// - Throws: LSError 如果获取失败
    func getDefaultApplication(for uti: String) throws -> String? {
        guard !uti.isEmpty else {
            throw LSError.invalidUTI
        }

        let utiCF = uti as CFString

        // 调用 Launch Services API 获取默认应用
        guard let bundleID = LSCopyDefaultRoleHandlerForContentType(
            utiCF,
            LSRolesMask.all  // kLSRolesAll - 所有角色（查看、编辑等）
        )?.takeRetainedValue() as String? else {
            // 没有设置默认应用
            return nil
        }

        return bundleID
    }

    func preferredFileType(for fileExtension: String) -> String? {
        UTIManager.shared.getUTI(forExtension: fileExtension)
    }

    func currentHandler(for target: AssociationTarget) throws -> String? {
        switch target {
        case .file(let uti):
            guard let type = UTType(uti) else { throw LSError.invalidUTI }
            return NSWorkspace.shared.urlForApplication(toOpen: type)
                .flatMap { Bundle(url: $0)?.bundleIdentifier }
        case .scheme(let scheme):
            return try getDefaultHandlerForURLScheme(scheme)
        }
    }

    @MainActor
    func changeHandler(for target: AssociationTarget, to bundleID: String) async throws {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: bundleID) else {
            throw CocoaError(.fileNoSuchFile)
        }

        switch target {
        case .file(let uti):
            guard let type = UTType(uti) else { throw LSError.invalidUTI }
            try await workspace.setDefaultApplication(at: app, toOpen: type)
        case .scheme(let scheme):
            guard let url = URL(string: "\(scheme):"), url.scheme == scheme else {
                throw LSError.invalidUTI
            }
            try await workspace.setDefaultApplication(at: app, toOpenURLsWithScheme: scheme)
        }
    }

    /// 获取可以打开指定 UTI 的所有应用
    /// - Parameter uti: 统一类型标识符
    /// - Returns: 应用 Bundle ID 数组
    func getAvailableApplications(for uti: String) -> [String] {
        guard !uti.isEmpty else {
            return []
        }

        let utiCF = uti as CFString

        // 调用 Launch Services API 获取所有可用应用
        guard let apps = LSCopyAllRoleHandlersForContentType(
            utiCF,
            LSRolesMask.all
        )?.takeRetainedValue() as? [String] else {
            return []
        }

        return apps
    }

    /// 重置指定 UTI 为系统默认应用
    /// 注意：此功能在某些 macOS 版本上可能不可用
    /// - Parameter uti: 统一类型标识符
    /// - Throws: LSError 如果重置失败
    func resetToSystemDefault(for uti: String) throws {
        // 注意: LSSetDefaultRoleHandlerForContentType 不接受 nil
        // 暂时移除此功能，后续可以通过其他方式实现
        throw LSError.unknown(-1)
    }

    /// 获取本机所有已安装应用的 Bundle ID
    /// - Returns: 应用 Bundle ID 数组
    func getAllInstalledApplications() -> [String] {
        var bundleIDs = Set<String>()

        let searchPaths = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]

        let fileManager = FileManager.default

        for searchPath in searchPaths {
            guard let enumerator = fileManager.enumerator(
                at: URL(fileURLWithPath: searchPath),
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                if fileURL.pathExtension == "app" {
                    // 不再递归进入 .app 包内部
                    enumerator.skipDescendants()

                    if let bundle = Bundle(url: fileURL),
                       let bid = bundle.bundleIdentifier {
                        bundleIDs.insert(bid)
                    }
                }
            }
        }

        return Array(bundleIDs)
    }

    // MARK: - URL Scheme Methods

    /// 获取指定 URL Scheme 的默认处理应用
    /// - Parameter scheme: URL Scheme 字符串，如 "https"、"mailto"
    /// - Returns: 默认应用的 Bundle ID
    /// - Throws: LSError 如果获取失败
    func getDefaultHandlerForURLScheme(_ scheme: String) throws -> String? {
        guard !scheme.isEmpty else {
            throw LSError.invalidUTI
        }

        let schemeCF = scheme as CFString

        guard let bundleID = LSCopyDefaultHandlerForURLScheme(schemeCF)?.takeRetainedValue() as String? else {
            return nil
        }

        return bundleID
    }

    /// 获取可以处理指定 URL Scheme 的所有应用
    /// - Parameter scheme: URL Scheme 字符串
    /// - Returns: 应用 Bundle ID 数组
    func getAvailableHandlersForURLScheme(_ scheme: String) -> [String] {
        guard !scheme.isEmpty else {
            return []
        }

        let schemeCF = scheme as CFString

        guard let apps = LSCopyAllHandlersForURLScheme(schemeCF)?.takeRetainedValue() as? [String] else {
            return []
        }

        return apps
    }
}
