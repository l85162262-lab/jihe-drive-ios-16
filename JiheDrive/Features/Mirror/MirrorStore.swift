import Foundation
import CoreLocation
import NetworkExtension
import Security
import SystemConfiguration.CaptiveNetwork

/// 投屏页状态：Wi-Fi 自动检测（SSID）、按 SSID 记住密码、一键加入仪表热点、
/// 仪表地址设置与投屏状态回显。
final class MirrorStore: NSObject, ObservableObject, CLLocationManagerDelegate {

    @Published var currentSSID: String?
    /// 免费证书读不到 SSID 时的手动热点名称（写入 CarPlay 0x4301 的 Wi-Fi 组）
    @Published var ssidInput: String = UserDefaults.standard.string(forKey: "cp.wifi.ssid") ?? ""
    @Published var locationDenied = false
    @Published var dashboardIP: String
    /// 启动时先回填上次保存的预设密码；Keychain 在免费证书下可能不可用，
    /// 因此同时读取 CPWiFiDefaults（UserDefaults）里的当前热点密码。
    @Published var wifiPassword: String = UserDefaults.standard.string(forKey: "cp.wifi.password") ?? ""
    @Published var rememberedPassword = false
    @Published var hotspotStatus: String?
    @Published var identityReady = false
    @Published var identityHint: String?
    /// 广播扩展经 Darwin 通知回传的最新状态
    @Published var liveExtensionStatus: String?
    private var liveExtensionStatusAt: Date?
    /// 整屏镜像裁剪：crop = 居中裁横幅（默认，导航信息区），fit = 完整画面加黑边
    @Published var cropMode: String
    /// 是否把 CarPlay 画面转投极核仪表；关闭时本地预览与触控照常可用。
    @Published var castToZeeho: Bool

    private let locationManager = CLLocationManager()
    private static let wifiService = "com.liruixin.jihedrive.wifi"

    override init() {
        let savedIP = UserDefaults.standard.string(forKey: "mirror.dashboard.ip")
        dashboardIP = savedIP?.isEmpty == false ? savedIP! : "192.168.0.1"
        let group = UserDefaults(suiteName: MirrorLogStore.appGroupID)
        cropMode = group?.string(forKey: "mirror.crop") == "fit" ? "fit" : "crop"
        castToZeeho = UserDefaults.standard.object(forKey: "mirror.cast.zeeho") as? Bool ?? true
        super.init()
        rememberedPassword = !wifiPassword.isEmpty
        MirrorBus.observe(prefix: MirrorBus.statusPrefix) { [weak self] payload in
            guard let text = MirrorBus.decode(payload), !text.isEmpty else { return }
            DispatchQueue.main.async {
                self?.liveExtensionStatus = text
                self?.liveExtensionStatusAt = Date()
            }
        }
        locationManager.delegate = self
        recheckIdentity()
        detectSSID()
    }

    // MARK: - SSID 检测（需要定位权限，iOS 13+ 系统要求）

    func detectSSID() {
        let status = locationManager.authorizationStatus
        switch status {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            locationDenied = true
        case .authorizedAlways, .authorizedWhenInUse:
            locationDenied = false
            refreshSSID()
        @unknown default:
            break
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        DispatchQueue.main.async { self.detectSSID() }
    }

    /// 同步读取当前 SSID（预检用；需要定位权限已授权）。
    static func currentSSIDSnapshot() -> String? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String] else { return nil }
        for interface in interfaces {
            if let info = CNCopyCurrentNetworkInfo(interface as CFString) as? [String: Any],
               let name = info[kCNNetworkInfoKeySSID as String] as? String, !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private func refreshSSID() {
        let legacy = Self.currentSSIDSnapshot()
        if let legacy, !legacy.isEmpty {
            applySSID(legacy, source: "CNCopy")
            return
        }
        // iOS 14+ 再试一次 NEHotspotNetwork：有 Access WiFi Information 时会返回，
        // 免费证书没有该 entitlement 时仍为 nil，此时保留手动预设，不把 UI 变成“读不到名称”。
        if #available(iOS 14.0, *) {
            NEHotspotNetwork.fetchCurrent { [weak self] network in
                let ssid = network?.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let ssid, !ssid.isEmpty {
                        self.applySSID(ssid, source: "NEHotspotNetwork")
                    } else {
                        MirrorLogStore.append("SSID 检测：CNCopy / NEHotspotNetwork 均无返回，免费证书缺少 Access WiFi Information；使用手动预设")
                    }
                }
            }
        } else {
            MirrorLogStore.append("SSID 检测：CNCopy 无返回，使用手动预设")
        }
    }

    private func applySSID(_ ssid: String, source: String) {
        currentSSID = ssid
        let remembered = Self.savedPassword(for: ssid)
        rememberedPassword = remembered != nil
        wifiPassword = remembered ?? wifiPassword
        if ssidInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ssidInput = ssid
        }
        MirrorLogStore.append("SSID 自动读取成功（\(source)）：\(ssid)")
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 忽略单次定位失败
    }

    // MARK: - 密码按 SSID 记忆（Keychain）

    static func savedPassword(for ssid: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: wifiService,
            kSecAttrAccount as String: "ssid-\(ssid)",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let password = String(data: data, encoding: .utf8), !password.isEmpty {
            return password
        }
        // 免费证书没有 Keychain 访问组时 SecItem 会失败；预设密码仍在 CPWiFiDefaults 里。
        if let preset = CPWiFiDefaults.validated(), preset.ssid == ssid, !preset.password.isEmpty {
            return preset.password
        }
        return nil
    }

    static func savePassword(_ password: String, for ssid: String) {
        let update: [String: Any] = [kSecValueData as String: Data(password.utf8)]
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: wifiService,
            kSecAttrAccount as String: "ssid-\(ssid)",
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = Data(password.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(add as CFDictionary, nil)
        }
    }

    /// 优先用手动名称，读不到 SSID 时也能把 Wi-Fi 组带进 CarPlayStartSession。
    var effectiveSSID: String {
        let manual = ssidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return manual }
        return currentSSID ?? ""
    }

    /// 保存当前网络密码，并写入 CarPlay 会话预设（StartSession 时告知 iPhone）。
    func commitWiFi() {
        let ssid = effectiveSSID
        guard !ssid.isEmpty else { return }
        Self.savePassword(wifiPassword, for: ssid)
        rememberedPassword = !wifiPassword.isEmpty
        CPWiFiDefaults.save(ssid: ssid, password: wifiPassword, channel: 36)
        UserDefaults.standard.set(ssid, forKey: "cp.wifi.ssid")
        hotspotStatus = "Wi-Fi 预设已保存：\(ssid)"
    }

    // MARK: - 一键加入仪表热点

    /// 用 NEHotspotConfiguration 配置并加入仪表热点；配置成功后系统会自动重连，
    /// 密码同时按 SSID 记住——之后「自动获取 WiFi 名称和密码」无需重复输入。
    func joinDashboardHotspot(ssid: String?, password: String) {
        let typed = ssid?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetSSID = typed.isEmpty ? effectiveSSID : typed
        guard !targetSSID.isEmpty else {
            hotspotStatus = "请先输入或检测到仪表热点名称"
            return
        }
        let configuration: NEHotspotConfiguration
        if password.isEmpty {
            configuration = NEHotspotConfiguration(ssid: targetSSID)
        } else {
            configuration = NEHotspotConfiguration(ssid: targetSSID, passphrase: password, isWEP: false)
        }
        hotspotStatus = "正在加入 \(targetSSID)…"
        NEHotspotConfigurationManager.shared.apply(configuration) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.hotspotStatus = "加入失败：\(error.localizedDescription)"
                } else {
                    self.hotspotStatus = "已加入 \(targetSSID)（系统将自动重连）"
                    self.ssidInput = targetSSID
                    Self.savePassword(password, for: targetSSID)
                    CPWiFiDefaults.save(ssid: targetSSID, password: password, channel: 36)
                    // 热点配置在 iOS 视角是「本 App 配置的网络」，稍后可读回 SSID
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        self?.detectSSID()
                    }
                }
            }
        }
    }

    // MARK: - 仪表地址

    func commitDashboardIP() {
        let trimmed = dashboardIP.trimmingCharacters(in: .whitespaces)
        dashboardIP = trimmed.isEmpty ? "192.168.0.1" : trimmed
        UserDefaults.standard.set(dashboardIP, forKey: "mirror.dashboard.ip")
        let group = UserDefaults(suiteName: MirrorLogStore.appGroupID)
        group?.set(dashboardIP, forKey: "mirror.dashboard.ip")
        group?.set(cropMode, forKey: "mirror.crop")
        group?.synchronize()
    }

    func commitCropMode() {
        let group = UserDefaults(suiteName: MirrorLogStore.appGroupID)
        group?.set(cropMode, forKey: "mirror.crop")
    }

    func commitCastToZeeho() {
        UserDefaults.standard.set(castToZeeho, forKey: "mirror.cast.zeeho")
    }

    /// 广播扩展最近状态（5 秒内视为活跃）。
    func extensionStatus() -> String? {
        if let text = liveExtensionStatus, let at = liveExtensionStatusAt,
           Date().timeIntervalSince(at) < 30 {
            return text
        }
        let group = UserDefaults(suiteName: MirrorLogStore.appGroupID)
        guard let text = group?.string(forKey: "mirror.status"),
              let stamp = group?.double(forKey: "mirror.status.ts"),
              Date().timeIntervalSince1970 - stamp < 5 else { return nil }
        return text
    }

    /// 向广播扩展要一次最新状态（免费证书下 App Group 不可用，走 Darwin 通知）。
    func requestExtensionStatus() {
        MirrorBus.post(MirrorBus.requestName)
    }

    /// 重新检查身份（进入页面时调用；IdentityImport/ 里有三件套会在这里真正导入）。
    func recheckIdentity() {
        do {
            _ = try CPAccessoryIdentity.load()
            identityReady = true
            identityHint = nil
        } catch {
            identityReady = false
            identityHint = error.localizedDescription
        }
    }
}
