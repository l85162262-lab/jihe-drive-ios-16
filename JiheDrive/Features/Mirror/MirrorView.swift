import SwiftUI
import ReplayKit
import UIKit

/// 投屏页 — 版式整体对照 CarWithin 1.0.4（V10 构建）：
/// 顶部主卡（车图标 / 状态胶囊 / 启动按钮）→ 视频舞台 + 控制条 →
/// Wi-Fi 与极核仪表两张连接卡 → 运行诊断。设置与日志收进独立弹窗。
struct MirrorView: View {
    @StateObject private var store = MirrorStore()
    @StateObject private var controller = CPMirrorController()

    @State private var mode = "carplay"
    @State private var checks: [CPMirrorDiagnostics.CheckResult] = []
    @State private var runningChecks = false
    @State private var timer: Timer?
    @State private var showFullscreen = false
    @State private var showPreflight = false
    @State private var showSettings = false
    @State private var showDiagnostics = false
    @State private var copiedLogs = false
    @State private var showBroadcastHint = false
    @State private var showWiFiDetails = false
    @AppStorage("mirror.backgroundKeepAlive") private var backgroundKeepAlive = true
    @AppStorage("mirror.pipTiming") private var pipTiming = "leaving"

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                LargeTitle("投屏", subtitle: "CarPlay · 极核 6.2 寸仪表") {
                    HeaderAction(icon: "gearshape.fill", label: "投屏设置") {
                        showSettings = true
                    }
                    // 主页右侧 28pt 是 MainTabView 的翻页热区，齿轮必须内缩，
                    // 否则点按会被那层透明手势吃掉。
                    .padding(.trailing, 34)
                }

                modeSelector
                heroCard

                if mode == "carplay" && controller.phase.isRunning {
                    videoStage
                }

                SectionHeader("连接")
                wifiCard
                zeehoCard

                SectionHeader("运行")
                diagnosticsCard
            }
            .padding(.horizontal, Theme.page)
            .padding(.top, 8)
            .padding(.bottom, 118)
        }
        .background(Theme.groupedBackground)
        .onAppear {
            store.detectSSID()
            store.recheckIdentity()
            startPolling()
            if store.effectiveSSID.isEmpty { showWiFiDetails = true }
            if checks.isEmpty {
                Task { await runChecks() }
            }
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
        .sheet(isPresented: $showPreflight) {
            preflightSheet
        }
        .sheet(isPresented: $showSettings) {
            settingsSheet
                .sheetChrome()
        }
        .fullScreenCover(isPresented: $showFullscreen) {
            fullscreenView
        }
    }

    // MARK: - 顶部：模式 + 主卡

    private var modeSelector: some View {
        Picker("模式", selection: $mode) {
            Text("本机 CarPlay").tag("carplay")
            Text("整屏镜像").tag("screen")
        }
        .pickerStyle(.segmented)
    }

    private var heroCard: some View {
        AppleCard(padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Theme.brand.opacity(0.12))
                            .frame(width: 56, height: 56)
                        Image(systemName: mode == "carplay" ? "car.side.fill" : "rectangle.on.rectangle")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(Theme.brand)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(mode == "carplay" ? "本机 CarPlay" : "整屏镜像")
                            .font(.system(size: 23, weight: .bold))
                            .foregroundStyle(Theme.label)
                        Text(heroExplanation)
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.secondary)
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                    StatusPill(text: statusPillText, color: statusColor,
                               pulsing: runningOrExtension)
                }

                statusBanner

                if mode == "carplay" {
                    startButton
                } else {
                    broadcastButton
                }

                preflightRow
            }
        }
    }

    private var heroExplanation: String {
        mode == "carplay"
            ? "iPhone 本机直连接收 CarPlay，画面在 JiheDrive 预览，媒体音频留在 iPhone，不抢车机路由；可同步投到极核 6.2 寸仪表。"
            : "用系统广播把整块屏幕镜像到极核仪表，适合 CarPlay 以外的任意 App。"
    }

    private var statusBanner: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.label)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(statusColor.opacity(0.10))
        )
    }

    private var runningOrExtension: Bool {
        if mode == "screen" { return store.extensionStatus() != nil }
        return controller.phase.isRunning
    }

    private var statusText: String {
        if mode == "screen" {
            return store.extensionStatus() ?? "整屏镜像未运行"
        }
        return controller.phase.label
    }

    private var statusColor: Color {
        if mode == "screen" {
            return store.extensionStatus() != nil ? Theme.green : Theme.secondary
        }
        switch controller.phase {
        case .failed: return Theme.red
        case .liveFallback: return Theme.orange
        case .identityMissing: return Theme.orange
        case .stopped: return Theme.secondary
        default: return controller.phase.isRunning ? Theme.green : Theme.secondary
        }
    }

    private var statusPillText: String {
        if mode == "screen" { return store.extensionStatus() != nil ? "镜像中" : "未运行" }
        switch controller.phase {
        case .failed: return "失败"
        case .liveFallback: return "降级运行"
        case .identityMissing: return "缺少身份"
        case .stopped: return "已停止"
        default: return controller.phase.isRunning ? "运行中" : "就绪"
        }
    }

    // MARK: - 启动 / 广播

    private var startButton: some View {
        Button {
            if controller.phase.isRunning {
                controller.stop()
            } else {
                Task { await startCarPlayAfterPreflight() }
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: controller.phase.isRunning ? "stop.fill" : "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                Text(controller.phase.isRunning ? "停止投屏" : "启动本机 CarPlay")
                    .font(.system(size: 17, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(controller.phase.isRunning ? Theme.red : Theme.brand)
            )
        }
        .buttonStyle(PressableStyle(scale: 0.98, brightness: 0))
    }

    private var broadcastButton: some View {
        VStack(spacing: 8) {
            BroadcastPickerButton(extensionID: "com.liruixin.jihedrive.mirror")
                .frame(height: 54)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Theme.brand)
                )
                .overlay(
                    HStack(spacing: 9) {
                        Image(systemName: "record.circle")
                            .font(.system(size: 16, weight: .semibold))
                        Text("开始整屏镜像")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .allowsHitTesting(false)
                )
                .onReceive(NotificationCenter.default.publisher(for: .mirrorBroadcastPickerUnavailable)) { _ in
                    showBroadcastHint = true
                }
            Text("没弹出就打开控制中心，长按「录屏」，选「极核投屏」")
                .font(Theme.caption)
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
        }
        .alert("没能调起系统广播面板", isPresented: $showBroadcastHint) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("请打开控制中心，长按「录屏」按钮，在列表里选「极核投屏」。若列表里没有它，说明投屏扩展没有签名成功，需要重新用 Sideloadly 签名安装。")
        }
    }

    /// 启动前预检：硬性失败（身份缺失/无本机地址）不启动，自动弹出自检详情展示原因。
    private func startCarPlayAfterPreflight() async {
        let results = await runChecks()
        let hardFailures = results.filter { !$0.passed && !$0.warning }
        guard hardFailures.isEmpty else {
            controller.stop()
            await MainActor.run { showPreflight = true }
            return
        }
        store.commitWiFi()
        store.commitDashboardIP()
        store.commitCastToZeeho()
        let localIP = CPMirrorDiagnostics.localIPv4() ?? ""
        controller.start(dashboardIP: store.dashboardIP, localIP: localIP,
                         castToZeeho: store.castToZeeho)
    }

    // MARK: - 视频舞台（CarWithin 同款：圆角视频 + 两枚动作键 + 键位条）

    private var videoStage: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black)

                CPPreviewView(controller: controller)
                    .aspectRatio(1024.0 / 480.0, contentMode: .fit)

                if !hasVideo {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                        Text("等待 iPhone 出画面…")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    .allowsHitTesting(false)
                }

                VStack {
                    HStack(spacing: 8) {
                        videoTag("1024×480 · H.264")
                        if controller.phase == .streaming {
                            videoTag("仪表同步", color: Theme.green)
                        }
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Theme.cardShadow, radius: 20, y: 6)

            HStack(spacing: 10) {
                stageAction("全屏显示", icon: "arrow.up.left.and.arrow.down.right", prominent: true) {
                    showFullscreen = true
                }
                stageAction("重新同步", icon: "arrow.triangle.2.circlepath") {
                    controller.requestKeyFrame()
                }
            }

            controlBar
        }
    }

    private var hasVideo: Bool {
        switch controller.phase {
        case .localStreaming, .streaming: return true
        default: return false
        }
    }

    private func videoTag(_ text: String, color: Color = .white) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity(0.58))
            )
    }

    private func stageAction(_ title: String, icon: String, prominent: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(prominent ? Color.white : Theme.label)
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(prominent ? Theme.brand : Theme.surfaceAlt)
            )
        }
        .buttonStyle(PressableStyle(scale: 0.97, brightness: 0))
    }

    private var controlBar: some View {
        HStack(spacing: 5) {
            controlKey("house.fill", "主页") { controller.pressHome() }
            controlKey("chevron.backward", "返回") { controller.pressBack() }
            controlKey("circle.circle", "选择") { controller.pressSelect() }
            controlKey("backward.end.fill", "上一首") { controller.pressPrevious() }
            controlKey("playpause.fill", "播放/暂停") { controller.pressPlayPause() }
            controlKey("forward.end.fill", "下一首") { controller.pressNext() }
        }
    }

    private func controlKey(_ icon: String, _ label: String, dark: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(dark ? Color.white : Theme.label)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(dark ? Color.white.opacity(0.14) : Theme.surfaceAlt)
                )
        }
        .buttonStyle(PressableStyle(scale: 0.93, brightness: 0))
        .accessibilityLabel(label)
    }

    // MARK: - Wi-Fi 连接卡

    private var wifiCard: some View {
        AppleCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: "wifi")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                    Text("Wi-Fi 连接")
                        .font(Theme.headline)
                        .foregroundStyle(Theme.label)
                    Spacer(minLength: 0)
                    StatusPill(text: wifiConnected ? "已连接" : "未连接",
                               color: wifiConnected ? Theme.green : Theme.orange)
                }

                Text("iPhone 需要和极核仪表处于同一个热点；读不到名称时可在下面手动填写。")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)

                InfoRow(title: "当前网络", value: currentNetworkText, mono: false)
                if let address = CPMirrorDiagnostics.localIPv4() {
                    InfoRow(title: "本机地址", value: address, mono: true)
                }

                DisclosureGroup(isExpanded: $showWiFiDetails) {
                    VStack(spacing: 10) {
                        TextField("仪表热点名称，如 ZEEHO-fc55ed", text: $store.ssidInput)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("热点密码（开放网络留空）", text: $store.wifiPassword)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    .padding(.top, 10)
                } label: {
                    Label("热点名称与密码", systemImage: "key.fill")
                        .font(Theme.footnote.weight(.semibold))
                        .foregroundStyle(Theme.brand)
                }

                HStack(spacing: 10) {
                    Button {
                        store.detectSSID()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(Theme.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        store.commitWiFi()
                        store.joinDashboardHotspot(ssid: store.effectiveSSID, password: store.wifiPassword)
                    } label: {
                        Text("加入此网络")
                            .font(Theme.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                    }
                    .buttonStyle(.borderedProminent)
                }

                if let status = store.hotspotStatus {
                    Text(status)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var currentNetworkText: String {
        if let ssid = store.currentSSID { return ssid }
        let manual = store.ssidInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if wifiConnected, !manual.isEmpty {
            return "\(manual)（名称按手动预设，已连接）"
        }
        if let address = CPMirrorDiagnostics.localIPv4(), !address.hasPrefix("169.254.") {
            return "已连接（名称不可读，\(address)）"
        }
        if !manual.isEmpty {
            return "未检测到 Wi-Fi（预设 \(manual)）"
        }
        return store.locationDenied ? "需要定位权限才能读名称" : "未检测到 Wi-Fi"
    }

    private var wifiConnected: Bool {
        guard let address = CPMirrorDiagnostics.localIPv4() else { return false }
        return !address.hasPrefix("169.254.")
    }

    // MARK: - 极核仪表卡

    private var zeehoCard: some View {
        AppleCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: "scooter")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                    Text("极核 6.2 寸连接")
                        .font(Theme.headline)
                        .foregroundStyle(Theme.label)
                    Spacer(minLength: 0)
                    Toggle("", isOn: Binding(
                        get: { store.castToZeeho },
                        set: { value in
                            store.castToZeeho = value
                            store.commitCastToZeeho()
                            controller.setCastToZeeho(value)
                        }
                    ))
                    .labelsHidden()
                    .tint(Theme.brand)
                }

                Text("让 iPhone 加入极核仪表 Wi-Fi，打开仪表投屏，再启动本机 CarPlay。画面在仪表显示，操作在 iPhone 完成。")
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Circle()
                        .fill(zeehoStatusColor)
                        .frame(width: 7, height: 7)
                    Text(zeehoStatusText)
                        .font(Theme.footnote)
                        .foregroundStyle(Theme.secondary)
                    Spacer(minLength: 0)
                }

                if store.castToZeeho {
                    HStack(spacing: 8) {
                        Text("IP")
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.secondary)
                        TextField("192.168.0.1", text: $store.dashboardIP)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.decimalPad)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onSubmit { store.commitDashboardIP() }
                    }

                    Picker("裁剪", selection: $store.cropMode) {
                        Text("居中裁剪").tag("crop")
                        Text("完整画面").tag("fit")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: store.cropMode) { value in
                        store.commitCropMode()
                        controller.setCropMode(value)
                    }

                    InfoRow(title: "目标", value: "1024×480 · H.264 25 FPS", mono: false)
                } else {
                    Text("已关闭：只在本机预览与触控，不占用仪表链路。")
                        .font(Theme.caption)
                        .foregroundStyle(Theme.tertiary)
                }
            }
        }
    }

    private var zeehoStatusText: String {
        if !store.castToZeeho { return "未启用" }
        return controller.phase.isRunning ? controller.zeehoStatus : "等待启动 CarPlay"
    }

    private var zeehoStatusColor: Color {
        if !store.castToZeeho { return Theme.secondary }
        switch controller.zeehoStatus {
        case "投屏中": return Theme.green
        case "失败": return Theme.red
        case "未启用", "等待启动 CarPlay": return Theme.secondary
        default: return Theme.orange
        }
    }

    // MARK: - 诊断卡

    private var diagnosticsCard: some View {
        AppleCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle(text: "运行诊断", icon: "waveform.path.ecg")

                Text(controller.diagText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(2)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)

                if let last = controller.logs.last {
                    Text(last)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                HStack(spacing: 10) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("设置与日志", systemImage: "gearshape.2")
                            .font(Theme.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        UIPasteboard.general.string = controller.logs.suffix(200).joined(separator: "\n")
                            + "\n\n" + controller.diagText
                    } label: {
                        Label("复制诊断", systemImage: "doc.on.doc")
                            .font(Theme.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - 自检摘要

    private var preflightSummaryText: String {
        if runningChecks { return "正在自检…" }
        if checks.isEmpty { return "尚未自检" }
        let failed = checks.filter { !$0.passed }
        if failed.isEmpty { return "自检全部通过（\(checks.count) 项）" }
        return "自检 \(checks.count - failed.count)/\(checks.count)：\(failed.map(\.name).joined(separator: "、"))"
    }

    private var preflightRow: some View {
        Button {
            showPreflight = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: preflightIcon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(preflightColor)
                Text(preflightSummaryText)
                    .font(Theme.footnote)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("详情")
                    .font(Theme.footnote.weight(.semibold))
                    .foregroundStyle(Theme.brand)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(runningChecks)
    }

    private var preflightIcon: String {
        if runningChecks || checks.isEmpty { return "circle.dotted" }
        if checks.allSatisfy(\.passed) { return "checkmark.circle.fill" }
        return checks.contains { !$0.passed && !$0.warning }
            ? "xmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var preflightColor: Color {
        if runningChecks || checks.isEmpty { return Theme.secondary }
        if checks.allSatisfy(\.passed) { return Theme.green }
        return checks.contains { !$0.passed && !$0.warning } ? Theme.red : Theme.orange
    }

    private func runChecks() async -> [CPMirrorDiagnostics.CheckResult] {
        await MainActor.run { runningChecks = true }
        let results = await CPMirrorDiagnostics.preflight(dashboardIP: store.dashboardIP,
                                                          includeDashboard: store.castToZeeho)
        await MainActor.run {
            checks = results
            runningChecks = false
        }
        MirrorLogStore.append("预检完成：" + results.map {
            "\($0.name)=\($0.passed ? "通过" : ($0.warning ? "提示" : "未通过"))"
        }.joined(separator: "，"))
        return results
    }

    // MARK: - 自检详情

    private var preflightSheet: some View {
        SheetShell(
            title: "启动自检",
            subtitle: preflightSummaryText,
            onClose: { showPreflight = false },
            trailing: {
                Button {
                    Task { await runChecks() }
                } label: {
                    if runningChecks {
                        ProgressView()
                    } else {
                        Text("重新自检")
                            .font(Theme.footnote.weight(.semibold))
                            .foregroundStyle(Theme.brand)
                    }
                }
                .disabled(runningChecks)
            }
        ) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if checks.isEmpty {
                        Text(runningChecks ? "正在自检…" : "尚未自检")
                            .font(Theme.footnote)
                            .foregroundStyle(Theme.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 60)
                    } else {
                        ForEach(checks) { result in
                            preflightDetailRow(result)
                        }
                    }
                }
                .padding(.horizontal, Theme.page)
                .padding(.top, 16)
                .padding(.bottom, 40)
            }
        }
        .sheetChrome()
    }

    @ViewBuilder
    private func preflightDetailRow(_ result: CPMirrorDiagnostics.CheckResult) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: result.passed ? "checkmark.circle.fill" :
                    (result.warning ? "exclamationmark.triangle.fill" : "xmark.circle.fill"))
                .foregroundStyle(result.passed ? Theme.green :
                                    (result.warning ? Theme.orange : Theme.red))
                .font(.system(size: 15))
            VStack(alignment: .leading, spacing: 4) {
                Text(result.name)
                    .font(Theme.footnote.weight(.semibold))
                    .foregroundStyle(Theme.label)
                Text(result.detail)
                    .font(Theme.caption)
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    // MARK: - 设置 / 日志

    private var settingsSheet: some View {
        SheetShell(title: "投屏设置",
                   subtitle: mode == "carplay" ? "本机 CarPlay" : "整屏镜像",
                   onClose: { showSettings = false }) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    settingsSection("画面") {
                        InfoRow(title: "分辨率", value: "1024×480", mono: true)
                        HairLine()
                        InfoRow(title: "编码", value: "H.264 · 25 FPS", mono: true)
                        HairLine()
                        InfoRow(title: "媒体音频", value: "留在 iPhone 本机")
                    }

                    settingsSection("后台与画中画") {
                        Toggle("锁屏与后台继续运行", isOn: $backgroundKeepAlive)
                            .font(Theme.footnote.weight(.semibold))
                            .tint(Theme.brand)
                            .onChange(of: backgroundKeepAlive) { value in
                                controller.setBackgroundKeepAlive(value)
                            }
                        HairLine()
                        Picker("画中画开启时机", selection: $pipTiming) {
                            Text("离开 App 时").tag("leaving")
                            Text("立即").tag("immediate")
                            Text("关闭").tag("off")
                        }
                        .font(Theme.footnote.weight(.semibold))
                        Text("锁屏前请在 iPhone「设置 > 通用 > CarPlay > CarWithin」中打开「锁定时允许 CarPlay」；画中画自动开启需在「设置 > 通用 > 画中画」打开自动选项。")
                            .font(Theme.caption)
                            .foregroundStyle(Theme.secondary)
                    }

                    settingsSection("极核 6.2 寸仪表") {
                        Toggle("投屏到极核仪表", isOn: Binding(
                            get: { store.castToZeeho },
                            set: { value in
                                store.castToZeeho = value
                                store.commitCastToZeeho()
                                controller.setCastToZeeho(value)
                            }
                        ))
                        .font(Theme.footnote.weight(.semibold))
                        .tint(Theme.brand)

                        TextField("仪表地址", text: $store.dashboardIP)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.decimalPad)
                            .onSubmit { store.commitDashboardIP() }

                        Picker("裁剪", selection: $store.cropMode) {
                            Text("居中裁剪").tag("crop")
                            Text("完整画面").tag("fit")
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: store.cropMode) { value in
                            store.commitCropMode()
                            controller.setCropMode(value)
                        }

                        InfoRow(title: "状态", value: zeehoStatusText)
                    }

                    settingsSection("Wi-Fi") {
                        DisclosureGroup(isExpanded: $showWiFiDetails) {
                            VStack(alignment: .leading, spacing: 12) {
                                TextField("仪表热点名称", text: $store.ssidInput)
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .onChange(of: store.ssidInput) { _ in store.commitWiFi() }
                                SecureField("热点密码", text: $store.wifiPassword)
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .onChange(of: store.wifiPassword) { _ in store.commitWiFi() }
                                Button {
                                    store.commitWiFi()
                                    store.joinDashboardHotspot(ssid: store.effectiveSSID, password: store.wifiPassword)
                                } label: {
                                    Text("保存并加入此网络")
                                        .font(Theme.footnote.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 40)
                                }
                                .buttonStyle(.borderedProminent)
                                if let status = store.hotspotStatus {
                                    Text(status).font(Theme.caption).foregroundStyle(Theme.secondary)
                                }
                            }
                            .padding(.top, 8)
                        } label: {
                            HStack {
                                Text("Wi-Fi 预设")
                                    .font(Theme.footnote.weight(.semibold))
                                Spacer(minLength: 8)
                                Text(store.effectiveSSID.isEmpty ? "未设置" : store.effectiveSSID)
                                    .font(Theme.caption)
                                    .foregroundStyle(Theme.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    settingsSection("诊断") {
                        HStack {
                            Text(preflightSummaryText)
                                .font(Theme.caption)
                                .foregroundStyle(Theme.secondary)
                            Spacer(minLength: 0)
                            Button("重新自检") {
                                Task { await runChecks() }
                            }
                            .font(Theme.caption.weight(.semibold))
                        }
                        Button {
                            showDiagnostics = true
                        } label: {
                            HStack {
                                Label("诊断与实验", systemImage: "doc.text.magnifyingglass")
                                    .font(Theme.footnote.weight(.semibold))
                                Spacer(minLength: 8)
                                Text("日志 \(controller.logs.count) 条")
                                    .font(Theme.caption)
                                    .foregroundStyle(Theme.secondary)
                                Image(systemName: "chevron.right")
                                    .font(Theme.caption.weight(.semibold))
                                    .foregroundStyle(Theme.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Theme.page)
                .padding(.top, 16)
                .padding(.bottom, 40)
            }
        }
        .sheet(isPresented: $showDiagnostics) {
            diagnosticsSheet.sheetChrome()
        }
    }

    private var diagnosticsSheet: some View {
        SheetShell(title: "诊断与实验", subtitle: "日志",
                   onClose: { showDiagnostics = false }) {
            VStack(spacing: 14) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        if controller.logs.isEmpty {
                            Text("暂无日志。启动 CarPlay 后这里会显示最近的运行记录。")
                                .font(Theme.caption)
                                .foregroundStyle(Theme.secondary)
                        } else {
                            ForEach(Array(controller.logs.suffix(200).enumerated()), id: \.offset) { pair in
                                Text(pair.element)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Theme.label)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Theme.surface)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text("最近 200 条，不含 Wi-Fi 密码和 MFi 私钥。")
                    .font(Theme.caption)
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    copyLogs()
                } label: {
                    Label(copiedLogs ? "已复制" : "复制日志",
                          systemImage: copiedLogs ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(Theme.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Theme.surface)
                        )
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.brand)
            }
            .padding(.horizontal, Theme.page)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func copyLogs() {
        let text = controller.logs.suffix(200).joined(separator: "\n")
        UIPasteboard.general.string = text.isEmpty ? "（暂无日志）" : text
        copiedLogs = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedLogs = false }
    }

    private func settingsSection<Content: View>(_ title: String,
                                                @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(Theme.footnote.weight(.semibold))
                .foregroundStyle(Theme.secondary)
                .padding(.leading, 4)
            AppleCard {
                VStack(alignment: .leading, spacing: 12) {
                    content()
                }
            }
        }
    }

    // MARK: - 全屏

    private var fullscreenView: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Spacer(minLength: 0)
                CPPreviewView(controller: controller, fullscreen: true)
                    .aspectRatio(1024.0 / 480.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)

                HStack(spacing: 5) {
                    controlKey("house.fill", "主页", dark: true) { controller.pressHome() }
                    controlKey("chevron.backward", "返回", dark: true) { controller.pressBack() }
                    controlKey("circle.circle", "选择", dark: true) { controller.pressSelect() }
                    controlKey("backward.end.fill", "上一首", dark: true) { controller.pressPrevious() }
                    controlKey("playpause.fill", "播放/暂停", dark: true) { controller.pressPlayPause() }
                    controlKey("forward.end.fill", "下一首", dark: true) { controller.pressNext() }
                }
                .padding(.horizontal, 20)
                Spacer(minLength: 0)
            }

            Button {
                showFullscreen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(.white.opacity(0.16)))
            }
            .buttonStyle(PressableStyle(scale: 0.9, brightness: 0))
            .padding(20)
            .accessibilityLabel("退出全屏")
        }
    }

    // MARK: - 扩展状态轮询

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            store.requestExtensionStatus()
        }
    }
}

// MARK: - 系统广播选择器（整块可点，自动转发给内部按钮）

extension Notification.Name {
    static let mirrorBroadcastPickerUnavailable = Notification.Name("mirrorBroadcastPickerUnavailable")
}

private struct BroadcastPickerButton: UIViewRepresentable {
    let extensionID: String

    func makeUIView(context: Context) -> BroadcastTapView {
        BroadcastTapView(extensionID: extensionID)
    }

    func updateUIView(_ view: BroadcastTapView, context: Context) {}
}

final class BroadcastTapView: UIView {
    private let picker = RPSystemBroadcastPickerView(frame: .zero)

    init(extensionID: String) {
        super.init(frame: .zero)
        backgroundColor = .clear
        picker.preferredExtension = extensionID
        picker.showsMicrophoneButton = false
        picker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: leadingAnchor),
            picker.trailingAnchor.constraint(equalTo: trailingAnchor),
            picker.topAnchor.constraint(equalTo: topAnchor),
            picker.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let tap = UITapGestureRecognizer(target: self, action: #selector(trigger))
        tap.cancelsTouchesInView = true
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func trigger() {
        if let button = Self.firstButton(in: picker) {
            button.sendActions(for: .allTouchEvents)
        } else {
            NotificationCenter.default.post(name: .mirrorBroadcastPickerUnavailable, object: nil)
        }
    }

    private static func firstButton(in view: UIView) -> UIButton? {
        if let button = view as? UIButton { return button }
        for sub in view.subviews {
            if let button = firstButton(in: sub) { return button }
        }
        return nil
    }
}

// MARK: - 分享面板

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
