import Combine
import SwiftUI

extension Notification.Name {
    static let audioDevicesChanged = Notification.Name("HelixHost.audioDevicesChanged")
    static let audioStatusChanged = Notification.Name("HelixHost.audioStatusChanged")
}

/// Persisted audio settings (UserDefaults).
final class AudioSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var inputUID: String { didSet { defaults.set(inputUID, forKey: "inputUID"); changed() } }
    @Published var outputUID: String { didSet { defaults.set(outputUID, forKey: "outputUID"); changed() } }
    @Published var inputChannel: Int { didSet { defaults.set(inputChannel, forKey: "inputChannel"); changed() } }
    @Published var stereoInput: Bool { didSet { defaults.set(stereoInput, forKey: "stereoInput"); changed() } }
    @Published var bufferFrames: Int { didSet { defaults.set(bufferFrames, forKey: "bufferFrames"); changed() } }

    /// Fired (coalesced, on main) after any setting changed.
    var onChange: (() -> Void)?
    private var pending = false

    init() {
        inputUID = defaults.string(forKey: "inputUID") ?? ""
        outputUID = defaults.string(forKey: "outputUID") ?? ""
        inputChannel = defaults.integer(forKey: "inputChannel")
        stereoInput = defaults.bool(forKey: "stereoInput")
        let frames = defaults.integer(forKey: "bufferFrames")
        bufferFrames = frames > 0 ? frames : 128
    }

    var config: IOConfig {
        IOConfig(inputUID: inputUID, outputUID: outputUID, inputChannel: inputChannel,
                 stereoInput: stereoInput, bufferFrames: UInt32(bufferFrames))
    }

    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.pending = false
            self?.onChange?()
        }
    }
}

private struct InputRoute: Hashable {
    var channel: Int
    var stereo: Bool
}

struct SettingsView: View {
    @ObservedObject var settings: AudioSettings
    @State private var devices: [AudioDevice] = HAL.allDevices()
    @State private var status = ""
    let currentStatus: () -> String

    private var inputDevices: [AudioDevice] { devices.filter { $0.inputChannels > 0 } }
    private var outputDevices: [AudioDevice] { devices.filter { $0.outputChannels > 0 } }

    private var selectedInput: AudioDevice? {
        HAL.resolve(uid: settings.inputUID, input: true)
    }

    private var routes: [InputRoute] {
        let n = selectedInput?.inputChannels ?? 0
        var result = (0..<max(n, 1)).map { InputRoute(channel: $0, stereo: false) }
        if n >= 2 { result += stride(from: 0, to: n - 1, by: 2).map { InputRoute(channel: $0, stereo: true) } }
        return result
    }

    private var routeBinding: Binding<InputRoute> {
        Binding(
            get: {
                let r = InputRoute(channel: settings.inputChannel, stereo: settings.stereoInput)
                return routes.contains(r) ? r : (routes.first ?? r)
            },
            set: { r in
                if settings.inputChannel != r.channel { settings.inputChannel = r.channel }
                if settings.stereoInput != r.stereo { settings.stereoInput = r.stereo }
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
        Form {
            Picker("Input device", selection: $settings.inputUID) {
                Text("System default").tag("")
                ForEach(inputDevices) { Text($0.name).tag($0.uid) }
                if !settings.inputUID.isEmpty, !inputDevices.contains(where: { $0.uid == settings.inputUID }) {
                    Text("Disconnected device").tag(settings.inputUID)
                }
            }
            Picker("Input channel", selection: routeBinding) {
                ForEach(routes, id: \.self) { r in
                    Text(r.stereo ? "Stereo \(r.channel + 1)+\(r.channel + 2)" : "Mono \(r.channel + 1)").tag(r)
                }
            }
            Picker("Output device", selection: $settings.outputUID) {
                Text("System default").tag("")
                ForEach(outputDevices) { Text($0.name).tag($0.uid) }
                if !settings.outputUID.isEmpty, !outputDevices.contains(where: { $0.uid == settings.outputUID }) {
                    Text("Disconnected device").tag(settings.outputUID)
                }
            }
            Picker("Buffer size", selection: $settings.bufferFrames) {
                ForEach([32, 64, 128, 256, 512, 1024], id: \.self) { Text("\($0) samples").tag($0) }
            }
        }
        .formStyle(.columns)
            Divider()
            Text(status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { status = currentStatus() }
        .onReceive(NotificationCenter.default.publisher(for: .audioDevicesChanged)) { _ in devices = HAL.allDevices() }
        .onReceive(NotificationCenter.default.publisher(for: .audioStatusChanged)) { _ in status = currentStatus() }
    }
}
