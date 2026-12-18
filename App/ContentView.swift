import SwiftUI

struct ContentView: View {
    @StateObject private var model = ProbeModel()

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("AirMirror 探测版").font(.title2.bold())
                    Text("目标：让 iPad 出现在 iPhone 的屏幕镜像列表，并记录握手请求。此版本不解码画面。")
                        .font(.subheadline).foregroundColor(.secondary)
                }

                HStack {
                    Circle().fill(model.running ? Color.green : Color.orange).frame(width: 10, height: 10)
                    Text(model.running ? "广播中" : "已停止").font(.headline)
                    Spacer()
                    Button(model.running ? "停止" : "启动") { model.toggle() }
                        .buttonStyle(.borderedProminent)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("接收端名称").font(.caption).foregroundColor(.secondary)
                    TextField("iPad AirMirror", text: $model.name)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.running)
                    Text("在 iPhone 的「屏幕镜像」里找这个名字。改名字需先停止广播。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("网络自测").font(.headline)
                    Text("点「本机自测」让 App 自己连自己的 7000 端口，不用切到 Safari、不会退后台。若本机通过、另一台设备仍打不开，则是路由器客户端隔离。")
                        .font(.caption).foregroundColor(.secondary)
                    Button("本机自测（点我）") { model.selfTest() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.running)
                    if model.running, let ip = model.reachableURL {
                        Link(ip, destination: URL(string: ip)!)
                            .font(.system(size: 13, design: .monospaced))
                            .padding(8)
                            .background(Color.blue.opacity(0.1))
                            .cornerRadius(6)
                    } else {
                        Text("启动后显示（需与 iPhone 同一 Wi-Fi）")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                }

                Divider()

                HStack {
                    Text("握手日志").font(.headline)
                    Spacer()
                    Button("清空") { model.logs = [] }.buttonStyle(.borderless)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.logs.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .navigationTitle("AirMirror")
        }
        .navigationViewStyle(.stack)
    }
}

@MainActor
final class ProbeModel: ObservableObject {
    @Published var name = "iPad AirMirror"
    @Published var running = false
    @Published var logs: [String] = []
    @Published var reachableURL: String?

    private var advertiser: AirPlayAdvertiser?
    private var server: AirPlayProbeServer?

    func toggle() { running ? stop() : start() }

    /// Ask the app itself to hit its own probe server on loopback. This proves
    /// whether the listening socket + HTTP layer work, without backgrounding
    /// the app (which would suspend the listener).
    func selfTest() {
        log("=== 本机自测开始 ===")
        for line in AirPlayProbeServer.localAddresses() { log("地址 \(line)") }
        let targets = ["http://127.0.0.1:7000", "http://127.0.0.1:7001"]
        for target in targets {
            guard let url = URL(string: target) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 3
            URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
                let message: String
                if let error {
                    message = "✗ \(target) 失败：\(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse {
                    let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let ok = body.contains("可达")
                    message = "\(ok ? "✓" : "?") \(target) HTTP \(http.statusCode)，\(data?.count ?? 0) 字节\(ok ? "（可达页正常）" : "")"
                } else {
                    message = "? \(target) 无有效响应"
                }
                Task { @MainActor in self?.log(message) }
            }.resume()
        }
    }

    private func start() {
        log("启动探测：\(name)")
        // Advertiser/server callbacks arrive on background threads; hop to main
        // before touching @Published state.
        let onLog: (String) -> Void = { [weak self] text in
            Task { @MainActor in self?.log(text) }
        }
        advertiser = AirPlayAdvertiser(name: name, onLog: onLog)
        server = AirPlayProbeServer(ports: [7000, 7001], onLog: onLog)
        advertiser?.start()
        server?.start()
        if let ip = AirPlayProbeServer.primaryIPv4() {
            reachableURL = "http://\(ip):7000"
        } else {
            reachableURL = nil
        }
        running = true
    }

    private func stop() {
        advertiser?.stop()
        server?.stop()
        advertiser = nil
        server = nil
        reachableURL = nil
        running = false
        log("已停止")
    }

    private func log(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("[\(formatter.string(from: Date()))] \(line)")
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
    }
}
