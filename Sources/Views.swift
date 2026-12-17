import SwiftUI
import AVFoundation

private let coral = Color(red: 1, green: 0.43, blue: 0.33)
private let ink = Color(red: 0.10, green: 0.105, blue: 0.135)

struct Dashboard: View {
    let session: Session
    var body: some View {
        VStack(spacing: 0) {
            Banner(keys: session.keys, status: session.shortcutStatus, pressed: session.holdPressed)
                .disabled(session.isBusy)
            VStack(alignment: .leading, spacing: 12) {
                Text(session.canPaste ? "Click in any text field, then use a shortcut above." : "Enable Accessibility to paste directly into other apps.")
                    .font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 9) {
                    AccessRow(symbol: "mic", title: "Microphone", detail: "Record while dictating",
                              enabled: session.micAccess == .authorized, action: session.requestMic)
                    Divider()
                    InputRow(session: session)
                    Divider()
                    AccessRow(symbol: "doc.on.clipboard", title: "Accessibility", detail: "Paste at the cursor in other apps",
                              enabled: session.canPaste, action: session.requestPaste)
                }
                .padding(14).background(.primary.opacity(0.045), in: .rect(cornerRadius: 16))
                CleanupCard(session: session)
                Transcript(session: session)
                HStack {
                    Label("Whisper Large v3 Turbo · English", systemImage: "internaldrive").foregroundStyle(.secondary)
                    Spacer()
                    Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.link)
                }.font(.caption)
            }.padding(.horizontal, 22).padding(.vertical, 16)
        }
        .frame(width: 444)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            session.checkPermissions()
        }

    }
}

private struct Banner: View {
    @Bindable var keys: Shortcuts
    let status: LocalizedStringResource
    let pressed: Bool
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "waveform").font(.title2.bold()).foregroundStyle(coral)
                Text("PromptVoice").font(.title2.bold())
                Spacer()
                Label("On device", systemImage: "lock.fill")
                    .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.8))
            }
            VStack(spacing: 8) {
                ForEach(ShortcutRole.allCases) { role in
                    ShortcutRow(role: role, label: keys.label(role), pressed: role == .hold && pressed) {
                        keys.edit(role)
                    }
                }
            }
            Text(status).font(.subheadline).foregroundStyle(.white.opacity(0.82))
        }
        .foregroundStyle(.white).padding(.horizontal, 24).padding(.top, 34).padding(.bottom, 14)
        .background(LinearGradient(colors: [ink, Color(red: 0.20, green: 0.16, blue: 0.22)], startPoint: .leading, endPoint: .trailing))
        .sheet(item: $keys.editing, onDismiss: { keys.closeEditor() }) { role in
            ShortcutEditor(keys: keys, role: role)
        }
    }
}

private struct ShortcutRow: View {
    let role: ShortcutRole
    let label: String
    let pressed: Bool
    let change: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: role == .hold ? "mic.fill" : "repeat").foregroundStyle(coral).frame(width: 18)
            Text(role.title).font(.system(size: 14, weight: .medium))
            Spacer()
            Button(action: change) {
                HStack(spacing: 9) {
                    Text(label).font(.system(size: 14, weight: .semibold, design: .rounded))
                    Image(systemName: "pencil").font(.caption).foregroundStyle(.white.opacity(0.75))
                }
                .padding(.horizontal, 12).frame(minWidth: 100, minHeight: 32)
                .background(pressed ? coral : Color.white.opacity(0.12), in: .rect(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).stroke(.white.opacity(0.22)) }
            }
            .buttonStyle(.plain)
            .help("Change shortcut")
            .accessibilityLabel("Change shortcut for \(role.title)")
            .accessibilityValue(label)
        }
    }
}

private struct ShortcutEditor: View {
    let keys: Shortcuts
    let role: ShortcutRole
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(role.title).font(.title2.bold())
            Text("Press a key with ⌘, ⌥ or ⌃, or press F1–F20.").foregroundStyle(.secondary)
            VStack(spacing: 6) {
                Text(keys.draft?.label ?? "Press shortcut…")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text("Current shortcut · \(keys[role].label)").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 78)
            .background(coral.opacity(0.08), in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).stroke(coral.opacity(0.8)) }
            if role == .hold {
                Text("Or choose a single key to hold").fontWeight(.medium)
                HStack {
                    ForEach(HoldKey.allCases, id: \.self) { key in
                        Button(key.rawValue) { keys.select(.modifier(key)) }
                    }
                }
            }
            if let warning = keys.warning {
                Text(warning).foregroundStyle(.orange).font(.callout)
            } else if role == .hold {
                Button("Globe key settings ↗") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.link)
                .help("If Fn opens emoji or changes languages, set Press Globe key to Do Nothing.")
            }
            Divider()
            HStack {
                Button("Default") { keys.select(role.standard) }
                Button("Turn Off") { keys.select(.off) }
                Spacer()
                Button("Cancel") { keys.closeEditor() }
                Button("Save") { keys.save() }.buttonStyle(.borderedProminent).disabled(keys.draft == nil)
            }
        }
        .padding(24).frame(width: 404)
    }
}

private struct AccessRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if enabled {
                Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption.bold())
            } else {
                Button("Enable", action: action).controlSize(.regular)
            }
        }
    }
}

private struct InputRow: View {
    let session: Session

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.circle").font(.title3).frame(width: 22)
            Text("Input").fontWeight(.medium).fixedSize()
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 3) {
                Picker("Input", selection: Binding(get: { session.selectedInputUID },
                                                   set: { session.selectInput(uid: $0) })) {
                    Text("System Default").tag("")
                    if !session.inputDevices.isEmpty { Divider() }
                    ForEach(session.inputDevices) { device in
                        Text(verbatim: device.name).tag(device.id)
                    }
                    if session.selectedInputUnavailable {
                        Text(verbatim: session.unavailableInputLabel).tag(session.selectedInputUID)
                    }
                }
                .labelsHidden().pickerStyle(.menu).disabled(session.isBusy)
                if session.selectedInputUnavailable {
                    Text("Unavailable · using \(session.activeInputDevice?.name ?? "System Default")")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .lineLimit(1).frame(width: 260, alignment: .trailing)
        }
    }
}

private struct CleanupCard: View {
    @Bindable var session: Session
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Text Cleanup").font(.headline)
            CleanupSwitch(title: "Remove filler words", caption: "Strips um, uh and stutters",
                          enabled: $session.removeFillers)
            CleanupSwitch(title: "Local AI cleanup", caption: session.aiCleanupStatus,
                          enabled: $session.aiCleanupEnabled)
                .disabled(!session.aiCleanupAvailable)
            Divider()
            HStack {
                Text("Custom vocabulary")
                Text("\(session.vocabulary.entries.count) terms").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Edit…") { editing = true }
            }
        }
        .toggleStyle(.switch)
        .padding(14).background(.primary.opacity(0.045), in: .rect(cornerRadius: 16))
        .onChange(of: session.vocabulary.entries) { session.prewarmCleanup() }
        .sheet(isPresented: $editing, onDismiss: session.prewarmCleanup) {
            VocabularyEditor(store: session.vocabulary)
        }
    }
}

private struct CleanupSwitch: View {
    let title: LocalizedStringResource
    let caption: String
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct VocabularyEditor: View {
    let store: VocabularyStore
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    private func add() {
        if store.add(rawInput: input) { input = "" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Custom vocabulary").font(.title2.bold())
            HStack {
                TextField("Add term or Term = alias1, alias2", text: $input)
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(input.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            List(store.entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.term).fontWeight(.medium)
                        if !entry.aliases.isEmpty {
                            Text(verbatim: entry.aliases.joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Delete \(entry.term)", systemImage: "trash", role: .destructive) {
                        store.remove(id: entry.id)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }.padding(.vertical, 4)
            }
            .frame(height: 270).clipShape(.rect(cornerRadius: 10))
            HStack {
                Button("Reset Defaults") { store.resetDefaults() }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(22).frame(width: 414)
    }
}

private struct Transcript: View {
    let session: Session
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(session.isBusy ? "Dictation" : session.message).font(.callout.weight(.medium)).lineLimit(2)
                Spacer()
                Button(session.phase == .listening ? "Finish" : "Practice") { session.toggle() }
                    .disabled(session.phase != .idle && session.phase != .listening)
            }
            VStack {
                if session.phase == .listening {
                    HStack {
                        switch session.micSignal {
                        case .connecting:
                            ProgressView().controlSize(.small)
                            Text("Connecting mic…")
                        case .silentDrop:
                            Label("Mic audio lost", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        case .live:
                            Text("Listening…")
                            ProgressView(value: session.level).frame(width: 88).tint(coral)
                        }
                    }
                } else if session.phase == .finishing {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(session.message)
                    }
                } else if session.last.isEmpty {
                    Text("Your latest transcript will appear here.").foregroundStyle(.tertiary)
                } else {
                    ScrollView {
                        Text(verbatim: session.last)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).lineSpacing(3)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: session.isBusy ? .center : .leading)
            .frame(height: 48, alignment: session.isBusy ? .center : .top)
            .padding(12).background(.background, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)) }
            HStack {
                Text("Cleared when you quit").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { session.last = "" }
                Button("Copy") { session.copyLast() }
            }.controlSize(.small).disabled(session.last.isEmpty || session.isBusy)
        }
    }
}

private struct Waveform: View {
    let session: Session

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<14) { index in
                Capsule()
                    .frame(width: 2.5, height: max(4, 24 * session.waveform[index]))
            }
        }
        .foregroundStyle(.linearGradient(colors: [coral, .white], startPoint: .leading, endPoint: .trailing))
        .animation(.linear(duration: 0.055), value: session.waveform)
        .accessibilityHidden(true)
    }
}

struct RecordingHUD: View {
    let session: Session
    var body: some View {
        HStack(spacing: 11) {
            if session.phase == .listening {
                switch session.micSignal {
                case .connecting:
                    ProgressView().controlSize(.small)
                    Text("Connecting mic…").fixedSize()
                    Spacer(minLength: 0)
                    Text(session.destinationName).lineLimit(1).foregroundStyle(.secondary)
                case .silentDrop:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(session.seconds > 0 ? "Mic audio lost" : "No mic signal").lineLimit(1)
                    Spacer(minLength: 0)
                case .live:
                    Image(systemName: "mic.fill").font(.system(size: 16)).foregroundStyle(coral)
                    Waveform(session: session)
                    Text(String(format: "%d:%02d", session.seconds / 60, session.seconds % 60))
                        .monospacedDigit().fixedSize()
                    Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 16)
                    Text(session.destinationName).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(session.holdingShortcut ? "Release" : "Esc")
                    .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.white.opacity(0.1), in: Capsule()).fixedSize()
            } else if session.phase == .finishing {
                ProgressView().controlSize(.small)
                Text(session.message).fixedSize()
                Spacer(minLength: 0)
                Text(session.destinationName).lineLimit(1).foregroundStyle(.secondary)
            } else {
                Image(systemName: "waveform").foregroundStyle(coral)
                Text(session.message).lineLimit(2)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 18)
        .frame(width: 344, height: 54)
        .background(ink.opacity(0.96), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
        .foregroundStyle(.white).environment(\.colorScheme, .dark)
    }
}
