import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var monitor: SystemMonitor
    @ObservedObject var fans: FanController
    @ObservedObject var computers: RemoteComputers
    @State private var newComputer = ""
    var sendTestAlert: () -> Void
    /// Set when the window would be taller than the screen; the form then scrolls.
    var scrollHeight: CGFloat?

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Menu bar") {
                Picker("Style", selection: $prefs.style) {
                    ForEach(MenuBarStyle.allCases) { style in
                        HStack(spacing: 10) {
                            preview(style)
                            Text(style.title)
                        }
                        .tag(style)
                    }
                }
                .pickerStyle(.radioGroup)

                if prefs.style == .ring {
                    Text("One ring that fills with CPU use and turns orange or red when your Mac is under strain.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Toggle("Show CPU", isOn: $prefs.showCPU)
                    Toggle("Show memory", isOn: $prefs.showRAM)
                    Toggle("Show network", isOn: $prefs.showNet)
                }

                Picker("Update every", selection: $prefs.refreshSeconds) {
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("5 seconds").tag(5.0)
                }
            }

            Section {
                Toggle("CPU stays high", isOn: $prefs.cpuAlert)
                if prefs.cpuAlert {
                    Picker("Above", selection: $prefs.cpuThreshold) {
                        ForEach([70.0, 80, 90, 95], id: \.self) { Text("\(Int($0))%").tag($0) }
                    }
                    Picker("For at least", selection: $prefs.cpuMinutes) {
                        Text("1 minute").tag(1.0)
                        Text("3 minutes").tag(3.0)
                        Text("5 minutes").tag(5.0)
                    }
                }
                Toggle("Memory running low", isOn: $prefs.memoryAlert)
                Toggle("Startup disk almost full", isOn: $prefs.diskAlert)
                if prefs.diskAlert {
                    Picker("Below", selection: $prefs.diskThresholdGB) {
                        ForEach([5.0, 10, 25, 50], id: \.self) { Text("\(Int($0)) GB free").tag($0) }
                    }
                }
                Toggle("Mac running hot", isOn: $prefs.tempAlert)
                if prefs.tempAlert {
                    Picker("Above", selection: $prefs.tempThreshold) {
                        ForEach([85.0, 90, 95, 100], id: \.self) { Text("\(Int($0))°C").tag($0) }
                    }
                }
                HStack {
                    Spacer()
                    Button("Send test notification", action: sendTestAlert)
                }
            } header: {
                Text("Alerts")
            } footer: {
                Text("Each alert repeats at most once every 15 minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ForEach(computers.known) { computer in
                    HStack {
                        Toggle(isOn: Binding(get: { computers.isShown(computer) }, set: { computers.setShown(computer, $0) })) {
                            Text(computer.name)
                            Text(computer.detail)
                        }
                        if computer.source == .added {
                            Button("Remove") { computers.remove(computer) }.accessibilityLabel("Remove \(computer.name)")
                        }
                    }
                }
                HStack {
                    TextField("Add a computer", text: $newComputer, prompt: Text("name@computer"))
                        .onSubmit(addComputer)
                    Button("Add", action: addComputer).disabled(RemoteComputer.validTarget(newComputer) == nil)
                }
            } header: {
                Text("Other computers")
            } footer: {
                Text("Shows their CPU, memory and disk while the panel is open. Each needs Remote Login turned on (System Settings > General > Sharing) and this Mac's SSH key.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("General") {
                Toggle("Open Pulse at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLaunchAtLogin(on) }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(.red)
                }
                if fans.helperRemovable {
                    LabeledContent("Fan control helper") {
                        Button("Remove…") { fans.removeHelper() }.disabled(fans.busy)
                    }
                    if let error = fans.removalError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: scrollHeight)
        .fixedSize(horizontal: false, vertical: scrollHeight == nil)
    }

    private func addComputer() {
        if computers.add(newComputer) { newComputer = "" }
    }

    private func preview(_ style: MenuBarStyle) -> some View {
        var content = monitor.menuBarContent(prefs: prefs, isDark: true)
        content.style = style
        content.showCPU = true; content.showRAM = true; content.showNet = true
        if style == .graphs {
            content.cpuHistory = monitor.cpuHistory.values
            content.downHistory = monitor.downHistory.values
            content.upHistory = monitor.upHistory.values
        }
        return Image(nsImage: MenuBarRenderer.image(content))
            .renderingMode(style == .numbers ? .template : .original)
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 5))
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Couldn't change this: \(error.localizedDescription). Move Pulse to Applications and try again."
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
