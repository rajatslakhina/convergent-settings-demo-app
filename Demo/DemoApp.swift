import ConvergentSettings
import SwiftUI

@main
struct DemoApp: App {
    // Launch arguments (used for the README screenshots):
    //   -mode sharded|naive   which sync strategy to start in
    //   -scenario offline     run the offline scenario on launch
    //   -scenario conflict    run the same-setting conflict scenario on launch
    //   -scrollTo store|log   scroll to the store card or the event log once the scenario finishes
    @State private var model = DemoModel(mode: SyncMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .sharded)

    var body: some Scene {
        WindowGroup {
            ContentView(model: model,
                        scenario: UserDefaults.standard.string(forKey: "scenario"),
                        scrollTarget: UserDefaults.standard.string(forKey: "scrollTo"))
        }
    }
}

struct ContentView: View {
    @Bindable var model: DemoModel
    let scenario: String?
    let scrollTarget: String?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        modePicker
                        controls
                        if let verdict = model.verdict { VerdictBanner(verdict: verdict) }
                        ForEach(model.cards) { card in
                            DeviceRow(card: card, model: model)
                        }
                        CloudStoreCard(keys: model.cloudKeys, mode: model.mode).id("store")
                        EventLogCard(lines: model.log).id("log")
                    }
                    .padding()
                }
                .modifier(HardTopEdge())
                .task {
                    switch scenario {
                    case "offline": await model.runOfflineScenario()
                    case "conflict": await model.runConflictScenario()
                    default: return
                    }
                    if let scrollTarget {
                        withAnimation { proxy.scrollTo(scrollTarget, anchor: .top) }
                    }
                }
            }
            .navigationTitle("Settings Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color(.systemGroupedBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .background(Color(.systemGroupedBackground))
        }
    }

    private var modePicker: some View {
        Picker("Sync strategy", selection: Binding(get: { model.mode }, set: { model.select($0) })) {
            ForEach(SyncMode.allCases) { mode in Text(mode.title).tag(mode) }
        }
        .pickerStyle(.segmented)
        .disabled(model.isBusy)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    Task { await model.runOfflineScenario() }
                } label: {
                    Label("Offline edits", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                Button {
                    Task { await model.runConflictScenario() }
                } label: {
                    Label("Same-setting conflict", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
            }
            HStack {
                Button("Sync all") { Task { await model.syncAllFromButton() } }
                Button("Reset") { model.reset() }
            }
            .buttonStyle(.bordered)
        }
        .disabled(model.isBusy)
        .font(.subheadline)
    }
}

/// On iOS 26 and later, stops scrolled content showing through the navigation bar, so the
/// screenshots stay legible.
struct HardTopEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

struct VerdictBanner: View {
    let verdict: Verdict

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: verdict.success ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(verdict.success ? .green : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(verdict.headline).font(.headline)
                Text(verdict.detail).font(.subheadline)
                Text(verdict.footnote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background((verdict.success ? Color.green : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DeviceRow: View {
    let card: DeviceCard
    let model: DemoModel

    private var symbol: String {
        switch card.name {
        case "iPad": return "ipad"
        case "Mac": return "laptopcomputer"
        default: return "iphone"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(card.name, systemImage: symbol).font(.headline)
                Spacer()
                Toggle("Online", isOn: Binding(
                    get: { card.online },
                    set: { value in Task { await model.setOnline(value, device: card.name) } }))
                    .labelsHidden()
                    .disabled(model.isBusy)
                Text(card.online ? "Online" : "Offline")
                    .font(.caption)
                    .foregroundStyle(card.online ? .green : .secondary)
                    .frame(width: 48, alignment: .leading)
            }
            HStack(spacing: 6) {
                Chip(title: "Appearance", value: card.appearance, highlighted: card.appearance == "dark")
                Chip(title: "Alerts", value: card.tags.isEmpty ? "none" : card.tags.joined(separator: ", "),
                     highlighted: !card.tags.isEmpty)
                Chip(title: "Launches", value: String(card.launches), highlighted: card.launches > 0)
            }
            HStack {
                Button("Toggle dark") { Task { await model.toggleDark(on: card.name) } }
                Button("Mentions") { Task { await model.toggleTag("mentions", on: card.name) } }
                Button("Launch +1") { Task { await model.recordLaunch(on: card.name) } }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isBusy)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct Chip: View {
    let title: String
    let value: String
    let highlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(highlighted ? Color.accentColor.opacity(0.15) : Color(.tertiarySystemFill),
                    in: RoundedRectangle(cornerRadius: 8))
    }
}

struct CloudStoreCard: View {
    let keys: [CloudKey]
    let mode: SyncMode

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("iCloud key-value store (simulated)").font(.headline)
            Text(mode == .sharded
                 ? "One key per install, written only by that install. Others may delete it once it is retired."
                 : "One key shared by every device. The last upload wins.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if keys.isEmpty {
                Text("Empty").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(keys) { entry in
                    HStack {
                        Text(entry.key).font(.system(.subheadline, design: .monospaced))
                        Spacer()
                        Text("\(entry.bytes) B").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct EventLogCard: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Event log").font(.headline)
            if lines.isEmpty {
                Text("Nothing yet. Run a scenario, or edit a device.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(lines.suffix(14).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(.caption, design: .monospaced))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}
