import SwiftUI
import ServiceManagement
import SightlineCore

enum SettingsSection: String, CaseIterable {
    case setup = "Setup", dictation = "Dictation", live = "Live", threads = "T3 Code", updates = "Updates"
}

struct SettingsView: View {
    @Bindable var app: Coordinator
    @State private var key = ""
    @State private var forgetKey = false
    @State private var disconnect = false
    @State private var login = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(nsImage: SightlineBrand.mark(size: 32))
                Text("Settings").font(.title2.weight(.semibold))
                Spacer()
                if app.runtime.offline { OfflineBadge() }
                else if app.state.isBusy { DotLabel(label: "Stop capture to edit", color: .orange) }
            }
            Picker("Settings", selection: $app.settingsSection) {
                ForEach(SettingsSection.allCases, id: \.self) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            Notice(app: app)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch app.settingsSection {
                    case .setup: setup
                    case .dictation: dictation
                    case .live: live
                    case .threads: threads
                    case .updates: updates
                    }
                }
                .disabled(app.state.isBusy)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                if app.state.isBusy {
                    Button("Stop capture", role: .destructive) { app.stopEverything() }
                } else {
                    Button("Open dashboard") { app.open(.dashboard) }
                }
                Spacer()
                Button("Done") { key = ""; app.close(.settings) }.keyboardShortcut(.defaultAction)
            }
        }
        .onAppear {
            app.checkPermissions()
            if !app.runtime.offline { login = SMAppService.mainApp.status == .enabled }
        }
        .onChange(of: app.settingsSection) { _, _ in key = "" }
        .onDisappear { key = "" }
        .padding(22).frame(width: 590, height: 590).tint(.sea)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var updates: some View {
        let updates = app.updates
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: SightlineBrand.mark(size: 44))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sightline \(version)").font(.title3.weight(.semibold))
                    Text("Build \(build)  ·  Stable releases").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if updates.enabled {
                    Button(updates.hasUpdate ? "View update…" : "Check now", action: updates.check)
                        .buttonStyle(.borderedProminent)
                        .disabled(!updates.canCheck || !app.canRestartForUpdate)
                        .accessibilityIdentifier("updates.check")
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 9) {
                if updates.phase == .checking { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: updates.phase == .current ? "checkmark.circle.fill" :
                           updates.hasUpdate ? "arrow.down.circle.fill" : "info.circle")
                        .foregroundStyle(updates.phase == .failed ? Color.orange : Color.sea)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(updates.phase.title).fontWeight(.medium)
                    if !app.canRestartForUpdate {
                        footnote("Finish the current task or dismiss the dictation result before updating.")
                    } else if updates.phase == .failed {
                        footnote("Check your connection and try again. Your installed copy is unchanged.")
                    } else if let date = updates.lastCheck {
                        footnote("Last checked " + date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
        }.panel()
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Check for updates automatically")
                Spacer()
                Toggle("Check for updates automatically", isOn: Binding(get: { updates.checks }, set: updates.setChecks))
                    .labelsHidden().accessibilityIdentifier("updates.automatic")
            }
            Divider()
            HStack {
                Text("Download and install on quit")
                Spacer()
                Toggle("Download and install on quit", isOn: Binding(
                    get: { updates.checks && updates.downloads }, set: updates.setDownloads))
                    .labelsHidden().accessibilityIdentifier("updates.install")
            }.disabled(!updates.checks)
            if !updates.checks {
                footnote("Use Check now to look for a new release. Automatic checks are off.")
            } else {
                footnote("Sightline checks GitHub at launch and every four hours. " + (updates.downloads
                    ? "Updates wait for you to quit, so Live and dictation can finish."
                    : "The menu bar shows when a new release is available. You choose when to install it."))
            }
        }
        .toggleStyle(.switch).controlSize(.small).disabled(!updates.enabled).panel()
        if app.runtime.offline {
            footnote("This demo simulates updates. No files are downloaded or installed.")
        } else {
            HStack {
                Label("Signed updates", systemImage: "checkmark.shield").foregroundStyle(.secondary)
                Spacer()
                Link("Release notes ↗", destination: URL(string: "https://github.com/gu-xie/sightline/releases")!)
            }.font(.callout)
        }
    }

    @ViewBuilder private var setup: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label("OpenAI API key", systemImage: "key").font(.headline)
                Spacer()
                if app.hasKey {
                    DotLabel(label: app.runtime.offline ? "Simulated" : "Saved in Keychain", color: .sea)
                }
            }
            HStack(spacing: 8) {
                SecureField(app.hasKey ? "Replace key" : "Paste OpenAI API key", text: $key)
                    .textFieldStyle(.roundedBorder).onSubmit(saveKey)
                Button("Save", action: saveKey)
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || app.isSavingKey)
                if app.hasKey {
                    Button("Remove…") { forgetKey = true }
                        .confirmationDialog("Remove the OpenAI key from this Mac?", isPresented: $forgetKey) {
                            Button("Remove key", role: .destructive) { key = ""; app.saveKey(nil) }
                        }
                }
            }.disabled(app.runtime.offline)
            footnote("Starting a session sends audio and any selected window to OpenAI. Your key stays in this Mac’s login Keychain.")
        }.panel()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Mac permissions").font(.headline)
                Spacer()
                Button("Test locally…", action: app.beginChecks).controlSize(.small)
                SymbolButton("Check again", "arrow.clockwise", app.checkPermissions)
            }
            permission("Microphone", "Required to dictate and use Live", app.permissions.microphone, .microphone)
            Divider()
            permission("Input Monitoring", "Right Command and Right Control", app.permissions.shortcuts && app.hotkeys.installed, .shortcuts)
            Divider()
            permission("Accessibility", "Insert into supported text fields", app.permissions.insertion, .insertion)
            Divider()
            permission("Screen Recording", "Share a single selected window", app.permissions.screen, .screen)
        }.panel()
        Toggle("Open Sightline at login", isOn: Binding(get: { login }, set: setLogin))
            .disabled(app.runtime.offline).toggleStyle(.switch).controlSize(.small)
        footnote("Allow only the features you use. Reopen Sightline if macOS asks you to after changing permissions.")
    }

    @ViewBuilder private var dictation: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Dictation shortcut").font(.headline)
                Spacer()
                KeyCap(text: "Right ⌘")
            }
            Picker("Gesture", selection: $app.preferences.gesture) {
                ForEach(DictationGesture.allCases, id: \.self) { option in
                    Text(option.label).tag(option)
                }
            }.pickerStyle(.segmented).labelsHidden()
            footnote("Tap to start and tap again to finish, or hold until Listening appears and release to finish. Chords cancel a hold. Esc cancels recording.")
            Divider()
            Toggle("Insert at the original cursor", isOn: $app.preferences.insert)
            footnote("Requires Accessibility. If the field changes or rejects insertion, you can copy the result for two minutes.")
            Toggle("Clean up punctuation and filler words", isOn: $app.preferences.polish)
            footnote("Adds a separate Luna request. Leave this off for literal transcriptions, commands and code.")
        }.panel()
        VStack(alignment: .leading, spacing: 9) {
            Text("Custom vocabulary").font(.headline)
            TextField("SwiftUI, ScreenCaptureKit, T3 Code", text: $app.preferences.vocabulary, axis: .vertical)
                .lineLimit(2...4).textFieldStyle(.roundedBorder)
            footnote("Up to 32 comma-separated terms are saved locally and sent with each transcription. Leave out sensitive information.")
        }.panel()
        footnote("Dictation uses GPT-Transcribe for up to five minutes at a time. During dictation Live audio and sharing pause. Resume the window manually.")
    }

    @ViewBuilder private var live: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Live viewer").font(.headline)
                Spacer()
                KeyCap(text: "Right ⌃")
            }
            footnote("GPT-Live 1.2 listens and speaks. It sends questions to your selected backend for reasoning. Greetings and mic checks stay with GPT-Live.")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow(alignment: .firstTextBaseline) {
                    Text("Backend model")
                    VStack(alignment: .leading, spacing: 5) {
                        Picker("Backend model", selection: $app.preferences.router) {
                            ForEach(RouterModel.allCases, id: \.self) { router in Text(router.displayName).tag(router) }
                        }.labelsHidden().accessibilityIdentifier("live.backend")
                        footnote(app.preferences.router.standardPrice + " · Standard")
                    }
                }
                GridRow {
                    Text("Standby after")
                    Picker("Standby after", selection: $app.preferences.standby) {
                        Text("Never · start active").tag(0)
                        ForEach([10, 20, 30, 60], id: \.self) { Text("\($0) seconds").tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Window capture")
                    Picker("Window capture", selection: $app.preferences.fps) {
                        Text("Every 5 seconds").tag(0.2)
                        Text("Every 2 seconds").tag(0.5)
                        Text("Every second").tag(1.0)
                    }.labelsHidden()
                }
            }
            Toggle("Play a sound when the microphone is ready", isOn: $app.preferences.readySound)
            footnote(app.preferences.standby == 0
                ? "Live starts immediately and bills at the active rate until you stop it."
                : "Standby listens for speech at a lower rate. If your first words go unheard, choose Never to start active.")
            footnote("Sharing starts only when you choose a window. A covered window can stay visible during standby. Right Control ends Live.")
        }.panel()
        VStack(alignment: .leading, spacing: 12) {
            Text("Spending limits").font(.headline)
            limit("Per session", value: $app.preferences.sessionLimit)
            limit("Per day", value: $app.preferences.dailyLimit)
            Toggle("Show the current estimate in the menu bar", isOn: $app.preferences.showCost)
            footnote("Sightline warns at 80% and stops capture at the limit. Late usage reports and work already in progress can exceed it. T3 worker costs are separate.")
        }.panel()
    }

    @ViewBuilder private var threads: some View {
        let hub = app.hub
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("T3 Code", systemImage: "bubble.left.and.bubble.right").font(.headline)
                Spacer()
                if hub.busy { ProgressView().controlSize(.small) }
                else { DotLabel(label: hub.connected ? "Connected" : "Disconnected", color: hub.connected ? .sea : .secondary) }
            }
            if let endpoint = hub.endpoint {
                Text(endpoint).font(.callout.monospaced()).textSelection(.enabled).lineLimit(2)
            } else {
                footnote("Find the running environment using the installed t3 command. Review the address before opening your browser for sign-in.")
            }
            if let message = hub.message { Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if hub.connected {
                Text(hub.access).foregroundStyle(.secondary).font(.caption)
                Button("Disconnect…") { disconnect = true }.confirmationDialog("Disconnect and forget T3 authorization on this Mac?", isPresented: $disconnect) {
                    Button("Disconnect", role: .destructive) { hub.disconnect(); app.preferences.reconnect = false }
                }
            } else {
                HStack {
                    Button(hub.endpoint == nil ? "Find T3 Code" : "Find again") { Task { await hub.discover() } }
                    if hub.endpoint != nil {
                        Button("Connect…") {
                            Task {
                                await hub.connect(interactive: true, project: app.preferences.project)
                                app.preferences.reconnect = hub.connected
                            }
                        }.buttonStyle(.borderedProminent)
                    }
                }.disabled(hub.busy)
            }
            if hub.connected {
                Toggle("Reconnect when Sightline opens", isOn: $app.preferences.reconnect)
                    .disabled(app.runtime.offline)
            }
        }.panel()
        if hub.connected {
            VStack(alignment: .leading, spacing: 12) {
                Text("Voice workspace").font(.headline)
                Picker("Project", selection: $app.preferences.project) {
                    Text("Scratch").tag("")
                    if !app.preferences.project.isEmpty && !hub.projects.contains(where: { $0.id == app.preferences.project }) {
                        Text("Project unavailable").tag(app.preferences.project)
                    }
                    ForEach(hub.projects) { project in Text(project.name).tag(project.id) }
                }
                .onChange(of: app.preferences.project) { _, project in Task { await hub.select(project) } }
                if !app.preferences.project.isEmpty {
                    Toggle("Use a new Git worktree", isOn: $app.preferences.worktree)
                    if app.preferences.worktree {
                        LabeledContent("Base branch") {
                            TextField("origin/main", text: $app.preferences.base).frame(width: 235)
                        }
                    }
                }
                footnote("New threads use the project’s default model and require approval. Review permission requests in T3. Stopping Live leaves threads running.")
            }.panel()
        }
        footnote("Live can list the selected project’s thread titles and states. Sharing a reply or changing a thread requires your click. T3 keeps its own history.")
    }

    private func footnote(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func permission(_ title: String, _ purpose: String, _ granted: Bool, _ pane: Permissions.Pane) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle").foregroundStyle(granted ? Color.sea : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(purpose).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Allow…") { app.requestPermission(pane) }.controlSize(.small).disabled(app.runtime.offline)
            }
        }
    }
    private func limit(_ label: String, value: Binding<Double>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(label, value: value, format: .currency(code: "USD").locale(Locale(identifier: "en_US")))
                .labelsHidden().frame(width: 90).multilineTextAlignment(.trailing)
                .onChange(of: value.wrappedValue) { _, updated in
                    value.wrappedValue = max(0.01, min(10_000, updated))
                }
        }
    }
    private func saveKey() {
        if !key.isEmpty { app.saveKey(key); key = "" }
    }
    private func setLogin(_ enabled: Bool) {
        guard !app.runtime.offline else { return }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            login = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { app.issue = "Couldn’t update Login Items. Check System Settings." }
    }
}
