import AppKit
import Carbon.HIToolbox
import SwiftUI

// MARK: - 快捷键模型

struct ShortcutModifiers: OptionSet, Hashable {
    let rawValue: Int

    static let command = ShortcutModifiers(rawValue: 1 << 0)
    static let shift = ShortcutModifiers(rawValue: 1 << 1)
    static let option = ShortcutModifiers(rawValue: 1 << 2)
    static let control = ShortcutModifiers(rawValue: 1 << 3)

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(eventFlags: NSEvent.ModifierFlags) {
        var value: ShortcutModifiers = []
        if eventFlags.contains(.command) { value.insert(.command) }
        if eventFlags.contains(.shift) { value.insert(.shift) }
        if eventFlags.contains(.option) { value.insert(.option) }
        if eventFlags.contains(.control) { value.insert(.control) }
        self = value
    }

    var symbols: String {
        var text = ""
        if contains(.control) { text += "⌃" }
        if contains(.option) { text += "⌥" }
        if contains(.shift) { text += "⇧" }
        if contains(.command) { text += "⌘" }
        return text
    }

    var carbon: UInt32 {
        var value: UInt32 = 0
        if contains(.command) { value |= UInt32(cmdKey) }
        if contains(.shift) { value |= UInt32(shiftKey) }
        if contains(.option) { value |= UInt32(optionKey) }
        if contains(.control) { value |= UInt32(controlKey) }
        return value
    }
}

struct ShortcutCombo: Equatable {
    var keyCode: UInt16
    var modifiers: ShortcutModifiers
    var keyLabel: String

    var display: String { modifiers.symbols + keyLabel }

    static let standard = ShortcutCombo(keyCode: 1, modifiers: [.command, .shift], keyLabel: "S")
}

enum KeyLabel {
    static func name(for keyCode: UInt16, characters: String?) -> String {
        if let special = specialKeys[keyCode] { return special }
        if let characters, let first = characters.first { return String(first).uppercased() }
        return "Key\(keyCode)"
    }

    private static let specialKeys: [UInt16: String] = [
        36: "↩", 48: "⇥", 49: "空格", 51: "⌫", 53: "⎋",
        71: "⌧", 76: "⌤", 115: "↖", 116: "⇞", 117: "⌦", 119: "↘", 121: "⇟",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
    ]
}

// MARK: - 全局快捷键（Carbon，无需辅助功能权限）

private func macSearchHotKeyHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier
    )
    guard status == noErr else { return status }
    let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated { manager.fire(identifier) }
    return noErr
}

@MainActor
final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private(set) var isRegistered = false
    var onFire: (() -> Void)?

    init() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(), macSearchHotKeyHandler, 1, &eventType, userData, &handlerRef
        )
        if status != noErr {
            NSLog("MacSearch: 无法安装快捷键事件处理器（%d）", status)
        }
    }

    @discardableResult
    func register(_ combo: ShortcutCombo) -> Bool {
        unregister()
        let identifier = EventHotKeyID(signature: OSType(0x4D536368), id: 1) // 'MSch'
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(combo.keyCode), combo.modifiers.carbon, identifier,
            GetApplicationEventTarget(), 0, &reference
        )
        guard status == noErr, let reference else { return false }
        hotKeyRef = reference
        isRegistered = true
        return true
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        isRegistered = false
    }

    func fire(_ identifier: EventHotKeyID) {
        onFire?()
    }
}

@MainActor
final class HotKeyCenter: ObservableObject {
    static let shared = HotKeyCenter()

    @Published private(set) var combo: ShortcutCombo
    @Published private(set) var isRegistered = false
    @Published private(set) var message = ""
    @Published private(set) var isRecording = false

    var onTrigger: (() -> Void)?

    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62]

    private let hotKey = HotKeyManager()
    private let defaults = UserDefaults.standard
    private var monitor: Any?
    private var suspended = false

    private enum Keys {
        static let keyCode = "hotKeyCode"
        static let modifiers = "hotKeyModifiers"
        static let keyLabel = "hotKeyLabel"
    }

    private init() {
        if defaults.object(forKey: Keys.keyCode) != nil {
            combo = ShortcutCombo(
                keyCode: UInt16(clamping: defaults.integer(forKey: Keys.keyCode)),
                modifiers: ShortcutModifiers(rawValue: defaults.integer(forKey: Keys.modifiers)),
                keyLabel: defaults.string(forKey: Keys.keyLabel) ?? "S"
            )
        } else {
            combo = .standard
        }
        hotKey.onFire = { [weak self] in self?.onTrigger?() }
    }

    func registerInitial() {
        suspended = false
        isRegistered = hotKey.register(combo)
        if !isRegistered {
            NSLog("MacSearch: 快捷键 %@ 注册失败，可能被其他应用占用", combo.display)
        }
    }

    func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        message = ""
        suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let consumed = MainActor.assumeIsolated { self.capture(event) }
            return consumed ? nil : event
        }
    }

    func cancelRecording() {
        guard isRecording else { return }
        stopMonitoring()
        message = "已取消录制"
    }

    func resetToDefault() {
        if isRecording { stopMonitoring() }
        apply(.standard)
    }

    private func capture(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }
        if event.keyCode == 53 {
            cancelRecording()
            return true
        }
        guard !Self.modifierKeyCodes.contains(event.keyCode) else { return true }

        let modifiers = ShortcutModifiers(eventFlags: event.modifierFlags)
        guard modifiers.contains(.command)
                || modifiers.contains(.option)
                || modifiers.contains(.control) else {
            message = "快捷键需要包含 ⌘、⌃ 或 ⌥"
            return true
        }
        let label = KeyLabel.name(for: event.keyCode, characters: event.charactersIgnoringModifiers)
        stopMonitoring()
        apply(ShortcutCombo(keyCode: event.keyCode, modifiers: modifiers, keyLabel: label))
        return true
    }

    private func apply(_ newCombo: ShortcutCombo) {
        let previous = combo
        suspended = false
        if hotKey.register(newCombo) {
            combo = newCombo
            isRegistered = true
            save()
            message = "已更新为 \(newCombo.display)"
        } else {
            isRegistered = hotKey.register(previous)
            message = "无法注册 \(newCombo.display)，可能已被其他应用占用"
        }
    }

    private func suspend() {
        guard !suspended else { return }
        suspended = true
        hotKey.unregister()
        isRegistered = false
    }

    private func resume() {
        guard suspended else { return }
        suspended = false
        isRegistered = hotKey.register(combo)
    }

    private func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        resume()
    }

    private func save() {
        defaults.set(Int(combo.keyCode), forKey: Keys.keyCode)
        defaults.set(combo.modifiers.rawValue, forKey: Keys.modifiers)
        defaults.set(combo.keyLabel, forKey: Keys.keyLabel)
    }
}

// MARK: - 唤起搜索窗口

extension Notification.Name {
    static let macSearchFocusRequest = Notification.Name("MacSearchFocusSearchRequest")
}

@MainActor
final class SearchPresenter {
    static let shared = SearchPresenter()

    var openWindowAction: OpenWindowAction?

    func show() {
        NSApp.unhide(nil)
        NSApp.activate()
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.title == "MacSearch" }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindowAction?(id: "search")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            NotificationCenter.default.post(name: .macSearchFocusRequest, object: nil)
        }
    }
}

struct WindowActionBridge: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { SearchPresenter.shared.openWindowAction = openWindow }
    }
}

enum ShortcutSettingsOpener {
    @MainActor
    static func open() {
        NSApp.unhide(nil)
        NSApp.activate()
        SearchPresenter.shared.openWindowAction?(id: "shortcut-settings")
    }
}

// MARK: - 快捷键设置

struct ShortcutSettingsView: View {
    @ObservedObject var center: HotKeyCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("打开搜索")
                .font(.system(size: 13, weight: .semibold))

            HStack(spacing: 10) {
                Button { center.beginRecording() } label: {
                    HStack(spacing: 8) {
                        if center.isRecording {
                            Image(systemName: "keyboard")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(center.isRecording ? "请按下新的组合键…" : center.combo.display)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(center.isRecording ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                center.isRecording ? Color.accentColor.opacity(0.75) : Color.primary.opacity(0.08),
                                lineWidth: center.isRecording ? 1.5 : 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("点击后按下新的组合键")

                Button("恢复默认") { center.resetToDefault() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)
            }

            Text(center.isRecording
                 ? "按下组合键后立即生效，需包含 ⌘、⌃ 或 ⌥；按 Esc 取消。"
                 : "点击左侧按钮，按下新组合键后立即生效。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if !center.message.isEmpty {
                Text(center.message)
                    .font(.system(size: 11))
                    .foregroundStyle(center.isRegistered ? Color.secondary : Color.red)
            }

            Divider()

            HStack(spacing: 10) {
                Circle()
                    .fill(center.isRegistered ? Color.green : Color.red)
                    .frame(width: 7, height: 7)
                Text(center.isRegistered ? "快捷键已生效" : "快捷键未生效")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("立即打开搜索") { SearchPresenter.shared.show() }
                    .controlSize(.small)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 400, height: 240)
        .onDisappear { center.cancelRecording() }
    }
}

// MARK: - 应用生命周期

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = HotKeyCenter.shared
        center.onTrigger = { SearchPresenter.shared.show() }
        center.registerInitial()
        installSignals()
    }

    /// 内部诊断入口：`kill -USR1 <pid>` 打开搜索，`kill -USR2 <pid>` 打开设置。
    private func installSignals() {
        signal(SIGUSR1, SIG_IGN)
        let show = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        show.setEventHandler {
            MainActor.assumeIsolated { SearchPresenter.shared.show() }
        }
        show.resume()
        signalSources.append(show)

        signal(SIGUSR2, SIG_IGN)
        let settings = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        settings.setEventHandler {
            MainActor.assumeIsolated { ShortcutSettingsOpener.open() }
        }
        settings.resume()
        signalSources.append(settings)
    }
}
