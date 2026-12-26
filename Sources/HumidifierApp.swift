import SwiftUI
import Combine

@main
struct HumidifierCtrlApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

private enum FlexCodingKey: String, CodingKey {
    case value
    case state
}

private func decodeFlexibleDouble(
    from container: KeyedDecodingContainer<FlexCodingKey>,
    key: FlexCodingKey
) -> Double? {
    if let d = try? container.decodeIfPresent(Double.self, forKey: key), d.isFinite {
        return d
    }
    if let s = try? container.decodeIfPresent(String.self, forKey: key),
       let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
       d.isFinite {
        return d
    }
    return nil
}

struct SensorResponse: Decodable {
    let value: Double?
    let state: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: FlexCodingKey.self)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        self.value = decodeFlexibleDouble(from: container, key: .value)
    }
}

struct SwitchResponse: Decodable {
    let value: Bool?
    let state: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: FlexCodingKey.self)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        if let b = try? container.decodeIfPresent(Bool.self, forKey: .value) {
            self.value = b
        } else if let s = try? container.decodeIfPresent(String.self, forKey: .value) {
            self.value = (s.uppercased() == "ON" || s.lowercased() == "true" || s == "1")
        } else {
            self.value = nil
        }
    }
}

struct NumberResponse: Decodable {
    let value: Double?
    let state: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: FlexCodingKey.self)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        self.value = decodeFlexibleDouble(from: container, key: .value)
            ?? decodeFlexibleDouble(from: container, key: .state)
    }
}

struct BemfaOnlineResponse: Decodable {
    let code: Int
    let data: Bool?
}

struct BemfaGetMsgItem: Decodable {
    let msg: String?
}

struct BemfaGetMsgResponse: Decodable {
    let code: Int
    let data: [BemfaGetMsgItem]?
}

struct BemfaPostBody: Encodable {
    let uid: String
    let topic: String
    let type: Int
    let msg: String
}

struct BemfaPostResponse: Decodable {
    let code: Int
}

struct CloudStatusPayload: Decodable {
    let t: Double
    let h: Double
    let p: Int
    let a: Int
    let l: Double
    let u: Double
}

private enum EntityID {
    static let power = "加湿器电源"
    static let autoMode = "自动恒湿模式"
    static let humLow = "开启湿度下限"
    static let humHigh = "关闭湿度上限"
    static let temperature = "室内温度"
    static let humidity = "室内湿度"
}

@MainActor
final class HumidifierViewModel: ObservableObject {
    @AppStorage("connectionMode") var connectionMode: String = "lan"
    @AppStorage("deviceHost") var deviceHost: String = "192.168.1.222"
    @AppStorage("bemfaUID") var bemfaUID: String = ""
    @AppStorage("bemfaCtrlTopic") var bemfaCtrlTopic: String = "humctrl001"
    @AppStorage("bemfaStatTopic") var bemfaStatTopic: String = "humstat004"

    @Published var temperature: Double?
    @Published var humidity: Double?
    @Published var isPowerOn: Bool = false
    @Published var isAutoMode: Bool = true
    @Published var humLow: Double = 45
    @Published var humHigh: Double = 55

    @Published var isOnline: Bool = false
    @Published var isLoading: Bool = false
    @Published var isEditingThresholds: Bool = false
    @Published var lastUpdated: Date?
    @Published var errorMessage: String?
    @Published var sensorWarning: String?

    var isCloudMode: Bool { connectionMode == "bemfa" }

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        // 限制单主机并发连接数，避免耗尽 ESP32 LWIP Socket 资源
        config.httpMaximumConnectionsPerHost = 2
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private func makeLANURL(path: String, queryItems: [URLQueryItem]? = nil) -> URL? {
        let trimmed = deviceHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withoutScheme: String
        if let range = trimmed.range(of: "://") {
            withoutScheme = String(trimmed[range.upperBound...])
        } else {
            withoutScheme = trimmed
        }

        let hostAndPort = withoutScheme
            .split(separator: "/", maxSplits: 1)
            .first
            .map(String.init) ?? ""
        let parts = hostAndPort.split(separator: ":", maxSplits: 1).map(String.init)
        guard let host = parts.first, !host.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        if parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port) {
            components.port = port
        }
        components.path = path
        components.queryItems = queryItems
        return components.url
    }

    private func makeBemfaURL(path: String, queryItems: [URLQueryItem]? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "apis.bemfa.com"
        components.path = path
        components.queryItems = queryItems
        return components.url
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        if isCloudMode {
            await refreshFromBemfa()
        } else {
            await refreshFromLAN()
        }
    }

    private func refreshFromLAN() async {
        do {
            // 分批请求，复用连接，避免同时向 ESP32 发起 6 条 TCP 连接导致超时重置
            async let pwr: SwitchResponse = fetchLAN("/switch/\(EntityID.power)")
            async let auto: SwitchResponse = fetchLAN("/switch/\(EntityID.autoMode)")
            let (p, a) = try await (pwr, auto)

            async let low: NumberResponse = fetchLAN("/number/\(EntityID.humLow)")
            async let high: NumberResponse = fetchLAN("/number/\(EntityID.humHigh)")
            let (l, hi) = try await (low, high)

            // 温湿度传感器容错：即使传感器暂未接好，仍允许在线查看与控制开关
            async let temp: SensorResponse? = try? fetchLAN("/sensor/\(EntityID.temperature)")
            async let hum: SensorResponse? = try? fetchLAN("/sensor/\(EntityID.humidity)")
            let (t, h) = await (temp, hum)

            isPowerOn = p.value ?? (p.state?.uppercased() == "ON")
            isAutoMode = a.value ?? (a.state?.uppercased() == "ON")

            if !isEditingThresholds {
                if let lv = l.value, lv.isFinite { humLow = lv }
                if let hv = hi.value, hv.isFinite { humHigh = hv }
            }

            temperature = (t?.value?.isFinite == true) ? t?.value : nil
            humidity = (h?.value?.isFinite == true) ? h?.value : nil
            sensorWarning = (humidity == nil || temperature == nil)
                ? "温湿度传感器未就绪，请检查传感器接线与供电"
                : nil

            isOnline = true
            lastUpdated = Date()
            errorMessage = nil
        } catch {
            isOnline = false
            sensorWarning = nil
            errorMessage = "局域网无法连接，请检查 Wi-Fi 或切换至外网远程模式"
        }
    }

    private func refreshFromBemfa() async {
        let uid = bemfaUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else {
            isOnline = false
            sensorWarning = nil
            errorMessage = "请先点击右上角设置，填写巴法云私钥 UID"
            return
        }

        let ctrlTopic = bemfaCtrlTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        let statTopic = bemfaStatTopic.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            guard let onlineURL = makeBemfaURL(
                path: "/va/online",
                queryItems: [
                    URLQueryItem(name: "uid", value: uid),
                    URLQueryItem(name: "topic", value: ctrlTopic.isEmpty ? "humctrl001" : ctrlTopic),
                    URLQueryItem(name: "type", value: "1")
                ]
            ),
            let msgURL = makeBemfaURL(
                path: "/va/getmsg",
                queryItems: [
                    URLQueryItem(name: "uid", value: uid),
                    URLQueryItem(name: "topic", value: statTopic.isEmpty ? "humstat004" : statTopic),
                    URLQueryItem(name: "type", value: "1"),
                    URLQueryItem(name: "num", value: "1")
                ]
            ) else {
                throw URLError(.badURL)
            }

            async let onlineReq = session.data(from: onlineURL)
            async let msgReq = session.data(from: msgURL)
            let ((onlineData, _), (msgData, _)) = try await (onlineReq, msgReq)

            let onlineResp = try JSONDecoder().decode(BemfaOnlineResponse.self, from: onlineData)
            let msgResp = try JSONDecoder().decode(BemfaGetMsgResponse.self, from: msgData)

            guard onlineResp.code == 0, msgResp.code == 0 else {
                isOnline = false
                sensorWarning = nil
                errorMessage = "巴法云私钥或主题名有误，请核对设置"
                return
            }

            isOnline = onlineResp.data ?? false

            if let raw = msgResp.data?.first?.msg,
               let jsonData = raw.data(using: .utf8),
               let payload = try? JSONDecoder().decode(CloudStatusPayload.self, from: jsonData) {
                temperature = payload.t > -900 ? payload.t : nil
                humidity = payload.h > -900 ? payload.h : nil
                isPowerOn = payload.p == 1
                isAutoMode = payload.a == 1
                if !isEditingThresholds {
                    humLow = payload.l
                    humHigh = payload.u
                }
                sensorWarning = (isOnline && (humidity == nil || temperature == nil))
                    ? "温湿度传感器未就绪，请检查传感器接线与供电"
                    : nil
            } else {
                sensorWarning = nil
            }

            if isOnline {
                lastUpdated = Date()
                errorMessage = nil
            } else {
                errorMessage = "巴法云已连接，但加湿器当前离线"
            }
        } catch {
            isOnline = false
            sensorWarning = nil
            errorMessage = "巴法云请求失败，请检查手机网络"
        }
    }

    func setSwitch(_ entity: String, on: Bool) async {
        let previousPower = isPowerOn
        let previousAuto = isAutoMode

        if entity == EntityID.power {
            isPowerOn = on
            if isAutoMode {
                isAutoMode = false
            }
        } else if entity == EntityID.autoMode {
            isAutoMode = on
        }

        if isCloudMode {
            let cmd = (entity == EntityID.power)
                ? (on ? "on" : "off")
                : (on ? "auto_on" : "auto_off")
            do {
                try await sendBemfaCommand(cmd)
                errorMessage = nil
                try? await Task.sleep(nanoseconds: 400_000_000)
                await refresh()
            } catch {
                isPowerOn = previousPower
                isAutoMode = previousAuto
                errorMessage = "远程开关指令发送失败，请重试"
                await refresh()
            }
            return
        }

        let action = on ? "turn_on" : "turn_off"
        do {
            try await postLAN("/switch/\(entity)/\(action)")
            isOnline = true
            errorMessage = nil
            try? await Task.sleep(nanoseconds: 250_000_000)
            await refresh()
        } catch {
            isPowerOn = previousPower
            isAutoMode = previousAuto
            isOnline = false
            errorMessage = "开关指令发送失败"
            await refresh()
        }
    }

    func commitThresholds(changedLow: Bool) async {
        isEditingThresholds = true
        defer { isEditingThresholds = false }

        var targetLow = min(75, max(20, humLow.rounded()))
        var targetHigh = min(85, max(25, humHigh.rounded()))
        var updateBoth = false

        if changedLow {
            if targetHigh < targetLow + 5 {
                targetHigh = min(85, targetLow + 5)
                targetLow = min(targetLow, targetHigh - 5)
                updateBoth = true
            }
        } else {
            if targetLow > targetHigh - 5 {
                targetLow = max(20, targetHigh - 5)
                targetHigh = max(targetHigh, targetLow + 5)
                updateBoth = true
            }
        }

        humLow = targetLow
        humHigh = targetHigh

        do {
            if updateBoth {
                try await setNumber(EntityID.humLow, value: targetLow)
                try await setNumber(EntityID.humHigh, value: targetHigh)
            } else if changedLow {
                try await setNumber(EntityID.humLow, value: targetLow)
            } else {
                try await setNumber(EntityID.humHigh, value: targetHigh)
            }
            if !isCloudMode { isOnline = true }
            errorMessage = nil
            try? await Task.sleep(nanoseconds: isCloudMode ? 400_000_000 : 250_000_000)
            isEditingThresholds = false
            await refresh()
        } catch {
            if !isCloudMode { isOnline = false }
            errorMessage = isCloudMode ? "远程湿度阈值更新失败，请重试" : "湿度阈值更新失败"
            isEditingThresholds = false
            await refresh()
        }
    }

    private func setNumber(_ entity: String, value: Double) async throws {
        let intVal = Int(value.rounded())
        if isCloudMode {
            let prefix = (entity == EntityID.humLow) ? "low" : "high"
            try await sendBemfaCommand("\(prefix):\(intVal)")
            return
        }
        try await postLAN(
            "/number/\(entity)/set",
            queryItems: [URLQueryItem(name: "value", value: "\(intVal)")]
        )
    }

    private func sendBemfaCommand(_ msg: String) async throws {
        let uid = bemfaUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        guard let url = makeBemfaURL(path: "/va/postJsonMsg") else {
            throw URLError(.badURL)
        }
        let ctrlTopic = bemfaCtrlTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body = BemfaPostBody(
            uid: uid,
            topic: ctrlTopic.isEmpty ? "humctrl001" : ctrlTopic,
            type: 1,
            msg: msg
        )
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let res = try JSONDecoder().decode(BemfaPostResponse.self, from: data)
        guard res.code == 0 else {
            throw URLError(.cannotParseResponse)
        }
    }

    private func fetchLAN<T: Decodable>(_ path: String) async throws -> T {
        guard let url = makeLANURL(path: path) else {
            throw URLError(.badURL)
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func postLAN(_ path: String, queryItems: [URLQueryItem]? = nil) async throws {
        guard let url = makeLANURL(path: path, queryItems: queryItems) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vm = HumidifierViewModel()
    @State private var showSettings = false
    @State private var draftHost = ""
    @State private var draftUID = ""
    @State private var draftCtrlTopic = ""
    @State private var draftStatTopic = ""

    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    modePicker
                    statusHeader
                    metricsSection
                    controlSection
                    thresholdSection

                    if let warn = vm.sensorWarning {
                        Label(warn, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }

                    if let err = vm.errorMessage {
                        Label(err, systemImage: "wifi.exclamationmark")
                            .font(.footnote)
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("智能加湿器")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            Task { await vm.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(vm.isLoading)

                        Button {
                            draftHost = vm.deviceHost
                            draftUID = vm.bemfaUID
                            draftCtrlTopic = vm.bemfaCtrlTopic
                            draftStatTopic = vm.bemfaStatTopic
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
            }
            .refreshable {
                await vm.refresh()
            }
            .task {
                await vm.refresh()
            }
            .onReceive(timer) { _ in
                guard scenePhase == .active, !vm.isEditingThresholds else { return }
                Task { await vm.refresh() }
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active {
                    Task { await vm.refresh() }
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationView {
                    Form {
                        Section(
                            header: Text("局域网直连设置"),
                            footer: Text("默认填写 192.168.1.222（固定静态 IP），也可填写 humidifier-ctrl.local。")
                        ) {
                            TextField("192.168.1.222", text: $draftHost)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }

                        Section(
                            header: Text("巴法云外网远程设置（免费）"),
                            footer: Text("在巴法云控制台（MQTT 协议）新建 2 个主题：humctrl001 和 humstat004，并复制顶部私钥 UID 粘贴到此处。")
                        ) {
                            TextField("巴法云私钥 UID", text: $draftUID)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("控制主题（默认 humctrl001）", text: $draftCtrlTopic)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("状态主题（默认 humstat004）", text: $draftStatTopic)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                    .navigationTitle("设备设置")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showSettings = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                let cleanedHost = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
                                let cleanedCtrl = draftCtrlTopic.trimmingCharacters(in: .whitespacesAndNewlines)
                                let cleanedStat = draftStatTopic.trimmingCharacters(in: .whitespacesAndNewlines)
                                vm.deviceHost = cleanedHost.isEmpty ? "192.168.1.222" : cleanedHost
                                vm.bemfaUID = draftUID.trimmingCharacters(in: .whitespacesAndNewlines)
                                vm.bemfaCtrlTopic = cleanedCtrl.isEmpty ? "humctrl001" : cleanedCtrl
                                vm.bemfaStatTopic = cleanedStat.isEmpty ? "humstat004" : cleanedStat
                                showSettings = false
                                Task { await vm.refresh() }
                            }
                        }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var modePicker: some View {
        Picker("连接模式", selection: Binding(
            get: { vm.connectionMode },
            set: { newMode in
                vm.connectionMode = newMode
                Task { await vm.refresh() }
            }
        )) {
            Text("局域网直连").tag("lan")
            Text("外网远程 (巴法云)").tag("bemfa")
        }
        .pickerStyle(.segmented)
    }

    private var statusHeader: some View {
        HStack {
            Circle()
                .fill(vm.isOnline ? Color.green : Color.gray)
                .frame(width: 10, height: 10)
            Text(vm.isOnline ? (vm.isCloudMode ? "巴法云在线" : "局域网已连接") : "未连接")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if let updated = vm.lastUpdated, vm.isOnline {
                Text("· \(Self.timeFormatter.string(from: updated))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(vm.isCloudMode ? vm.bemfaCtrlTopic : vm.deviceHost)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 4)
    }

    private var metricsSection: some View {
        HStack(spacing: 12) {
            metricCard(
                title: "室内湿度",
                value: vm.humidity.map { String(format: "%.1f%%", $0) } ?? "--",
                icon: "drop.fill",
                color: .blue
            )
            metricCard(
                title: "室内温度",
                value: vm.temperature.map { String(format: "%.1f°C", $0) } ?? "--",
                icon: "thermometer",
                color: .orange
            )
        }
    }

    private func metricCard(title: String, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(color)
                Text(title)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Text(value)
                .font(.system(size: 32, weight: .semibold, design: .rounded))
                .foregroundColor(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }

    private var controlSection: some View {
        VStack(spacing: 0) {
            Toggle(isOn: Binding(
                get: { vm.isPowerOn },
                set: { val in Task { await vm.setSwitch(EntityID.power, on: val) } }
            )) {
                Label("加湿器电源", systemImage: "power")
            }
            .padding()

            Divider().padding(.leading)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: Binding(
                    get: { vm.isAutoMode },
                    set: { val in Task { await vm.setSwitch(EntityID.autoMode, on: val) } }
                )) {
                    Label("自动恒湿模式", systemImage: "humidity")
                }

                Text(
                    vm.isAutoMode
                        ? "低于 \(Int(vm.humLow))% 自动开启，高于 \(Int(vm.humHigh))% 自动关闭（手动操作电源将自动退出）"
                        : "当前为手动控制模式"
                )
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding()
        }
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }

    private var thresholdSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("自动恒湿区间")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("低于此湿度开启")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(vm.humLow))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.blue)
                }
                Slider(value: $vm.humLow, in: 20...75, step: 1) { editing in
                    vm.isEditingThresholds = editing
                    if !editing {
                        Task { await vm.commitThresholds(changedLow: true) }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("高于此湿度关闭")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(vm.humHigh))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.blue)
                }
                Slider(value: $vm.humHigh, in: 25...85, step: 1) { editing in
                    vm.isEditingThresholds = editing
                    if !editing {
                        Task { await vm.commitThresholds(changedLow: false) }
                    }
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
}
