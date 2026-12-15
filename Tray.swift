// The tray at the right of the bar: Wi-Fi, Bluetooth, Sound, Battery, each with a small panel.
import AppKit
import SwiftUI
import CoreWLAN
import IOBluetooth
import CoreAudio
import AudioToolbox
import IOKit.ps

// Private but what blueutil uses: the only way to switch Bluetooth on/off.
@_silgen_name("IOBluetoothPreferenceSetControllerPowerState") func IOBluetoothPreferenceSetControllerPowerState(_ state: Int32)

enum TrayKind: String, CaseIterable, Identifiable {
    case wifi, bluetooth, sound, battery
    var id: String { "tray." + rawValue }
    var settings: String {
        switch self {
        case .wifi: "com.apple.wifi-settings-extension"
        case .bluetooth: "com.apple.BluetoothSettings"
        case .sound: "com.apple.Sound-Settings.extension"
        case .battery: "com.apple.Battery-Settings.extension"
        }
    }
}

/// Wi-Fi bars from signal strength: -90 dBm or worse = weakest, -50 or better = full.
func wifiLevel(rssi: Int) -> Double { min(1, max(0.1, Double(rssi + 90) / 40)) }

struct BTDevice: Identifiable { let id: String; let name: String; let connected: Bool; let device: IOBluetoothDevice }
struct Output: Identifiable { let id: AudioDeviceID; let name: String }

// MARK: Core Audio

private func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
private func audioGet<T>(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress, _ v: inout T) -> Bool {
    var a = a; var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr
}
private func audioSet<T>(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress, _ v: T) {
    var a = a; var v = v
    AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
}
let system = AudioObjectID(kAudioObjectSystemObject)
let volumeAddr = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
let muteAddr = addr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)

func outputs() -> [Output] {
    var a = addr(kAudioHardwarePropertyDevices); var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids)
    return ids.compactMap { id in
        var s = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput); var n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &s, 0, nil, &n) == noErr, n > 0 else { return nil }
        var name: Unmanaged<CFString>?
        guard audioGet(id, addr(kAudioObjectPropertyName), &name), let name else { return nil }
        return Output(id: id, name: name.takeRetainedValue() as String)
    }
}

// MARK: battery

func battery() -> (percent: Int, charging: Bool, plugged: Bool)? {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
              d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
        let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0, cap = max(1, d[kIOPSMaxCapacityKey] as? Int ?? 100)
        return (cur * 100 / cap, d[kIOPSIsChargingKey] as? Bool ?? false, d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
    }
    return nil
}

@MainActor final class Tray: ObservableObject {
    @Published var wifiOn = false
    @Published var ssid: String?
    @Published var rssi = 0
    @Published var btOn = false
    @Published var devices: [BTDevice] = []
    @Published var volume: Float = 0
    @Published var hasVolume = false
    @Published var muted = false
    @Published var outs: [Output] = []
    @Published var out: AudioDeviceID = 0
    @Published var batt: (percent: Int, charging: Bool, plugged: Bool)?
    @Published var open: TrayKind?
    var panel: NSPanel!
    var anchors: [String: CGRect] = [:]
    var barFrame: () -> NSRect = { .zero }
    private var closedAt: (TrayKind, Date)?

    func refresh() {
        let wifi = CWWiFiClient.shared().interface()
        wifiOn = wifi?.powerOn() ?? false
        ssid = wifi?.ssid()          // nil without Location access; the bars still show
        rssi = wifi?.rssiValue() ?? 0
        btOn = IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
        if open == .bluetooth { loadDevices() }
        var dev = AudioDeviceID(0)
        _ = audioGet(system, addr(kAudioHardwarePropertyDefaultOutputDevice), &dev)
        out = dev
        var v: Float32 = 0
        hasVolume = audioGet(dev, volumeAddr, &v)
        if hasVolume { volume = v }
        var m: UInt32 = 0
        muted = audioGet(dev, muteAddr, &m) && m != 0
        batt = battery()
    }

    func loadDevices() {
        devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).map {
            BTDevice(id: $0.addressString ?? $0.name ?? "?", name: $0.name ?? $0.addressString ?? "Device", connected: $0.isConnected(), device: $0)
        }.sorted { ($0.connected ? 0 : 1, $0.name) < ($1.connected ? 0 : 1, $1.name) }
    }

    // MARK: actions

    func setWifi(_ on: Bool) { try? CWWiFiClient.shared().interface()?.setPower(on); refresh() }
    func setBluetooth(_ on: Bool) { IOBluetoothPreferenceSetControllerPowerState(on ? 1 : 0); btOn = on }
    func toggle(_ d: BTDevice) {
        if d.connected { d.device.closeConnection() } else { d.device.openConnection() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.loadDevices() }
    }
    func setVolume(_ v: Float) { volume = v; audioSet(out, volumeAddr, Float32(v)); if muted && v > 0 { setMuted(false) } }
    func setMuted(_ m: Bool) { muted = m; audioSet(out, muteAddr, UInt32(m ? 1 : 0)) }
    func setOutput(_ id: AudioDeviceID) { audioSet(system, addr(kAudioHardwarePropertyDefaultOutputDevice), id); refresh() }
    func openSettings(_ k: TrayKind) {
        close()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:" + k.settings)!)
    }

    // MARK: the panel

    func click(_ k: TrayKind) {
        // A click on the open icon first closes the panel (it loses focus), then lands here: don't reopen it
        if let (c, t) = closedAt, c == k, Date().timeIntervalSince(t) < 0.3 { return }
        if open == k { return close() }
        open = k
        refresh()
        if k == .bluetooth { loadDevices(); outs = [] }
        if k == .sound { outs = outputs() }
        DispatchQueue.main.async { self.place(k) }
    }

    func place(_ k: TrayKind) {
        guard let view = panel.contentView, let a = anchors[k.id] else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize, bar = barFrame()
        let x = min(max(bar.minX + a.midX - size.width / 2, bar.minX + 8), bar.maxX - size.width - 8)
        panel.setFrame(NSRect(x: x, y: bar.maxY + 6, width: size.width, height: size.height), display: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        if let k = open { closedAt = (k, Date()) }
        open = nil
        panel.orderOut(nil)
    }
}

// MARK: views

struct TrayIcons: View {
    @ObservedObject var tray: Tray
    var body: some View {
        HStack(spacing: 2) {
            ForEach(TrayKind.allCases) { k in
                if k != .battery || tray.batt != nil {
                    icon(k).frame(minWidth: 30, minHeight: 34)
                        .padding(.horizontal, 3)
                        .background(Color.white.opacity(tray.open == k ? 0.2 : 0), in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                        .onTapGesture { tray.click(k) }
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { tray.anchors[k.id] = $0 }
                }
            }
        }
    }

    @ViewBuilder func icon(_ k: TrayKind) -> some View {
        switch k {
        case .wifi:
            Image(systemName: tray.wifiOn ? "wifi" : "wifi.slash", variableValue: tray.wifiOn ? wifiLevel(rssi: tray.rssi) : nil)
                .font(.system(size: 15)).help(tray.ssid ?? "Wi-Fi")
        case .bluetooth:
            Image(nsImage: NSImage(named: NSImage.bluetoothTemplateName)!).renderingMode(.template)
                .opacity(tray.btOn ? 1 : 0.4).help("Bluetooth")
        case .sound:
            Image(systemName: tray.muted || tray.volume == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill", variableValue: Double(tray.volume))
                .font(.system(size: 14)).help("Volume \(Int(tray.volume * 100))%")
        case .battery:
            if let b = tray.batt {
                HStack(spacing: 3) {
                    Image(systemName: b.charging || b.plugged ? "battery.100percent.bolt" : ["battery.0percent", "battery.25percent", "battery.50percent", "battery.75percent", "battery.100percent"][min(4, (b.percent + 12) / 25)])
                    Text("\(b.percent)%").font(.system(size: 11))
                }.font(.system(size: 14))
            }
        }
    }
}

struct TrayPanelView: View {
    @ObservedObject var tray: Tray
    var body: some View {
        if let k = tray.open {
            VStack(alignment: .leading, spacing: 10) {
                switch k {
                case .wifi:
                    Toggle(isOn: Binding(get: { tray.wifiOn }, set: { tray.setWifi($0) })) { Text("Wi-Fi").font(.headline) }.toggleStyle(.switch)
                    if tray.wifiOn {
                        Label(tray.ssid ?? (tray.rssi != 0 ? "Connected" : "Not connected"), systemImage: "wifi")
                    }
                case .bluetooth:
                    Toggle(isOn: Binding(get: { tray.btOn }, set: { tray.setBluetooth($0) })) { Text("Bluetooth").font(.headline) }.toggleStyle(.switch)
                    if tray.btOn {
                        ForEach(tray.devices) { d in
                            Button { tray.toggle(d) } label: {
                                HStack { Text(d.name); Spacer(); Text(d.connected ? "Connected" : "Connect").foregroundStyle(.secondary) }
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        if tray.devices.isEmpty { Text("No paired devices").foregroundStyle(.secondary) }
                    }
                case .sound:
                    Text("Sound").font(.headline)
                    HStack {
                        Button { tray.setMuted(!tray.muted) } label: { Image(systemName: tray.muted ? "speaker.slash.fill" : "speaker.fill") }.buttonStyle(.plain)
                        Slider(value: Binding(get: { tray.volume }, set: { tray.setVolume($0) }), in: 0...1).disabled(!tray.hasVolume)
                    }
                    if !tray.hasVolume { Text("This output has no volume control").font(.caption).foregroundStyle(.secondary) }
                    Divider()
                    ForEach(tray.outs) { o in
                        Button { tray.setOutput(o.id) } label: {
                            HStack { Image(systemName: "checkmark").opacity(o.id == tray.out ? 1 : 0); Text(o.name); Spacer() }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                case .battery:
                    if let b = tray.batt {
                        Text("Battery \(b.percent)%").font(.headline)
                        Text(b.charging ? "Charging" : b.plugged ? "Plugged in, not charging" : "On battery").foregroundStyle(.secondary)
                    }
                }
                Divider()
                Button("\(["wifi": "Wi-Fi", "bluetooth": "Bluetooth", "sound": "Sound", "battery": "Battery"][k.rawValue]!) Settings…") { tray.openSettings(k) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .frame(width: 280, alignment: .leading)
            .padding(16)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            .environment(\.colorScheme, .dark)
            .onChange(of: tray.devices.count) { tray.place(k) }
            .onChange(of: tray.outs.count) { tray.place(k) }
        }
    }
}
