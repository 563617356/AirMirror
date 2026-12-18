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
                    Text("用 iPhone Safari 打开下面地址，能显示绿色对勾页说明网络通、问题在 AirPlay 协议层；打不开则是网络/权限问题。")
                        .font(.caption).foregroundColor(.secondary)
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
