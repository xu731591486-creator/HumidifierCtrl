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

private enum FlexCodingKey: String, CodingKey {
    case value
    case state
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
    @AppStorage("deviceHost") var deviceHost: String = "humidifier-ctrl.local"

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

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        // 限制单主机并发连接数，避免耗尽 ESP32 LWIP Socket 资源
        config.httpMaximumConnectionsPerHost = 2
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private func makeURL(path: String, queryItems: [URLQueryItem]? = nil) -> URL? {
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

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            // 分批请求，复用连接，避免同时向 ESP32 发起 6 条 TCP 连接导致超时重置
            async let pwr: SwitchResponse = fetch("/switch/\(EntityID.power)")
            async let auto: SwitchResponse = fetch("/switch/\(EntityID.autoMode)")
            let (p, a) = try await (pwr, auto)

            async let low: NumberResponse = fetch("/number/\(EntityID.humLow)")
            async let high: NumberResponse = fetch("/number/\(EntityID.humHigh)")
            let (l, hi) = try await (low, high)

            // 温湿度传感器容错：即使传感器暂未接好，仍允许在线查看与控制开关
            async let temp: SensorResponse? = try? fetch("/sensor/\(EntityID.temperature)")
            async let hum: SensorResponse? = try? fetch("/sensor/\(EntityID.humidity)")
            let (t, h) = await (temp, hum)

            isPowerOn = p.value ?? (p.state?.uppercased() == "ON")
            isAutoMode = a.value ?? (a.state?.uppercased() == "ON")

            if !isEditingThresholds {
                if let lv = l.value, lv.isFinite { humLow = lv }
                if let hv = hi.value, hv.isFinite { humHigh = hv }
            }

            if let tv = t?.value, tv.isFinite {
                temperature = tv
            } else {
                temperature = nil
            }

            if let hv = h?.value, hv.isFinite {
                humidity = hv
            } else {
                humidity = nil
            }

            if humidity == nil || temperature == nil {
                sensorWarning = "温湿度传感器未就绪，请检查传感器接线与供电"
            } else {
                sensorWarning = nil
            }

            isOnline = true
            lastUpdated = Date()
            errorMessage = nil
        } catch {
            isOnline = false
            sensorWarning = nil
            errorMessage = "无法连接设备，请检查局域网连接与设备地址"
        }
    }

    func setSwitch(_ entity: String, on: Bool) async {
        let action = on ? "turn_on" : "turn_off"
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

        do {
            try await post("/switch/\(entity)/\(action)")
            isOnline = true
            errorMessage = nil
            // 同步固件端自动恒湿联动后的最新状态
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
            isOnline = true
            errorMessage = nil
            try? await Task.sleep(nanoseconds: 250_000_000)
            isEditingThresholds = false
            await refresh()
        } catch {
            isOnline = false
            errorMessage = "湿度阈值更新失败"
            isEditingThresholds = false
            await refresh()
        }
    }

    private func setNumber(_ entity: String, value: Double) async throws {
        let intVal = Int(value.rounded())
        try await post(
            "/number/\(entity)/set",
            queryItems: [URLQueryItem(name: "value", value: "\(intVal)")]
        )
    }

    private func fetch<T: Decodable>(_ path: String) async throws -> T {
        guard let url = makeURL(path: path) else {
            throw URLError(.badURL)
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func post(_ path: String, queryItems: [URLQueryItem]? = nil) async throws {
        guard let url = makeURL(path: path, queryItems: queryItems) else {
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
                            header: Text("设备局域网地址"),
                            footer: Text("默认填写 humidifier-ctrl.local，也可直接填写路由器分配的局域网地址（例如 192.168.1.14）。")
                        ) {
                            TextField("humidifier-ctrl.local", text: $draftHost)
                                .keyboardType(.URL)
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
                                let cleaned = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)
                                vm.deviceHost = cleaned.isEmpty ? "humidifier-ctrl.local" : cleaned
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

    private var statusHeader: some View {
        HStack {
            Circle()
                .fill(vm.isOnline ? Color.green : Color.gray)
                .frame(width: 10, height: 10)
            Text(vm.isOnline ? "局域网已连接" : "未连接")
                .font(.subheadline)
                .foregroundColor(.secondary)
            if let updated = vm.lastUpdated, vm.isOnline {
                Text("· \(Self.timeFormatter.string(from: updated))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text(vm.deviceHost)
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
