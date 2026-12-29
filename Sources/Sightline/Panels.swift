import SwiftUI
import SightlineCore

struct SharePicker: View {
    var app: Coordinator
    @State private var filter = ""
    var body: some View {
        let items = app.windowChoices.filter { filter.isEmpty || ($0.appName + " " + $0.title).localizedCaseInsensitiveContains(filter) }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Choose one window").font(.title2.weight(.semibold))
                Spacer()
                SymbolButton("Refresh", "arrow.clockwise", app.chooseWindow)
            }
            Text(app.state.live.connected
                 ? "The selected window stays visible to Live when other apps cover it. Only share a window you trust."
                 : "Start & Share turns on the microphone and sends this window to OpenAI, even when covered. API charges apply.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search open windows", text: $filter).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: "macwindow").font(.title2).foregroundStyle(Color.sea)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.appName).fontWeight(.medium).lineLimit(1)
                                Text(item.title.isEmpty ? "Untitled window" : item.title)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                            }
                            Spacer()
                            Button(app.state.live.connected ? "Share" : "Start & Share") { app.selectWindow(item) }
                        }.panel(padding: 12, radius: 10)
                    }
                }
            }
            .overlay {
                if app.loadingWindows { ProgressView().controlSize(.small) }
                else if items.isEmpty { Text("No windows found").foregroundStyle(.secondary) }
            }
            HStack {
                Text("System audio is excluded.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { app.close(.windows) }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 480, height: 410).tint(.sea)
    }
}

struct ReviewPanel: View {
    var app: Coordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let review = app.hub.proposal {
                HStack {
                    Label("Review in Sightline", systemImage: "hand.raised.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if app.runtime.offline { OfflineBadge() }
                }
                Text(review.title).font(.title2.weight(.semibold))
                Label(review.target, systemImage: "folder").lineLimit(2)
                ScrollView {
                    Text(verbatim: review.detail)
                        .font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }.panel(padding: 12, radius: 9)
                Text("Only approve what you requested. This prompt expires after 45 seconds.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Decline") { app.hub.resolve(false, id: review.id); app.close(.review) }
                        .keyboardShortcut(.cancelAction)
                    Button(review.action) { app.hub.resolve(true, id: review.id); app.close(.review) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }.padding(22).frame(width: 500, height: 350).tint(.sea)
    }
}

struct ResultPanel: View {
    var app: Coordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Dictation ready", systemImage: "text.cursor").font(.headline)
                Spacer()
                if app.runtime.offline { OfflineBadge() }
            }
            Text("The original text field wasn’t available. Copy your words within two minutes.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(verbatim: app.transcript).lineSpacing(3).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }.panel(padding: 12, radius: 10)
            HStack {
                Spacer()
                Button("Dismiss", action: app.dismissResult).keyboardShortcut(.cancelAction)
                Button(app.runtime.offline ? "Simulate copy" : "Copy", action: app.copyResult)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 455, height: 260).tint(.sea)
    }
}

struct Toast: View {
    let text: String
    let icon: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Color.tide)
            Text(verbatim: text).font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 20).padding(.vertical, 13)
            .background(Color.deep.opacity(0.97), in: RoundedRectangle(cornerRadius: 22))
    }
}
