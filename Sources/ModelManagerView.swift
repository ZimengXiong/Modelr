import SwiftUI
import UniformTypeIdentifiers

/// Settings window: currently the single Models tab (§5 model manager).
struct SettingsView: View {
    var body: some View {
        TabView {
            ModelManagerView()
                .tabItem { Label("Models", systemImage: "square.stack.3d.up") }
        }
        .frame(width: 560)
    }
}

/// Settings → Models: one row per model rendering the §4.3 state machine —
/// install / pause / resume / remove / retry / import, live progress, size on
/// disk, and total library usage.
struct ModelManagerView: View {
    @Environment(AppRuntime.self) private var runtime
    @State private var importTarget: ModelID?
    @State private var group: ModelGroup = .single

    /// Models grouped by what they are for, one segmented tab each.
    enum ModelGroup: String, CaseIterable, Identifiable {
        case single, multiView, paint
        var id: String { rawValue }
        var title: String {
            switch self {
            case .single: return "Single image"
            case .multiView: return "Multi-view"
            case .paint: return "Paint"
            }
        }
        var models: [ModelID] {
            switch self {
            case .single: return [.shapeSmall, .shapeLarge]
            case .multiView: return [.shapeMultiview, .shapeMultiviewFast, .shapeMultiviewStandard]
            case .paint: return [.paintSmall, .paintLarge]
            }
        }
        var footnote: String {
            switch self {
            case .single: return "Shape from one photo."
            case .multiView: return "Shape from 1–4 views or an image sheet. Turbo is fastest (5 steps), Fast adds detail (30 steps), Standard is best but slowest (30 steps, full guidance)."
            case .paint: return "Color texture for a finished shape (not needed for 3D printing)."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: $group) {
                ForEach(ModelGroup.allCases) { g in
                    let n = g.models.filter { runtime.state.installState($0).isInstalled }.count
                    Text("\(g.title) \(n)/\(g.models.count)").tag(g)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 8)
            Text(group.footnote)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)   // wrap, never truncate
                .padding(.horizontal, 20).padding(.top, 6)
            ForEach(group.models) { model in
                ModelRow(model: model, importTarget: $importTarget)
                if model != group.models.last {
                    Divider().padding(.leading, 16)
                }
            }
            Divider()
            footer
        }
        .padding(.vertical, 8)
        .fileImporter(isPresented: importPresented, allowedContentTypes: [.folder]) { result in
            if let target = importTarget, case .success(let url) = result {
                runtime.importWeights(target, from: url)
            }
            importTarget = nil
        }
    }

    private var importPresented: Binding<Bool> {
        Binding(get: { importTarget != nil },
                set: { if !$0 { importTarget = nil } })
    }

    private var footer: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            HStack(spacing: 6) {
                Image(systemName: "internaldrive").foregroundStyle(.secondary)
                Text("\(OnboardingView.gb(ModelStore.totalBytesOnDisk())) on disk · \(OnboardingView.gb(DiskSpace.free())) free")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}

/// One §4.3 machine, rendered. Every state maps to exactly one control set.
private struct ModelRow: View {
    @Environment(AppRuntime.self) private var runtime
    let model: ModelID
    @Binding var importTarget: ModelID?

    private var catalog: CatalogModel { ModelCatalog.model(model) }
    private var state: ModelInstallState { runtime.state.installState(model) }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(catalog.displayName).font(.body.weight(.semibold))
                Text(catalog.detail).font(.caption).foregroundStyle(.secondary)
                statusLine
                    .padding(.top, 2)
            }
            Spacer(minLength: 12)
            controls
                .frame(minWidth: 108, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: controls per state

    @ViewBuilder
    private var controls: some View {
        switch state {
        case .notInstalled:
            Menu {
                Button("Download (\(OnboardingView.gb(catalog.totalBytes)))") {
                    runtime.install(model)
                }
                Button("Import weights folder…") { importTarget = model }
            } label: {
                Text("Install").frame(maxWidth: .infinity)
            }
            .frame(width: 108)

        case .queued:
            // Waiting for the single download slot: leave the queue (and drop any resumed partials).
            HStack(spacing: 8) {
                Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                Button { runtime.cancelInstall(model) } label: {
                    Text("Cancel")
                }
                .help("Remove from the download queue")
            }

        case .downloading:
            Button { runtime.pauseInstall(model) } label: {
                Text("Pause").frame(maxWidth: .infinity)
            }
            .frame(width: 108)

        case .paused:
            HStack(spacing: 8) {
                Button("Cancel", role: .destructive) { runtime.cancelInstall(model) }
                Button { runtime.resumeInstall(model) } label: {
                    Text("Resume")
                }
                .buttonStyle(.borderedProminent)
            }

        case .verifying:
            ProgressView().controlSize(.small)
                .frame(width: 108, alignment: .trailing)

        case .installed:
            Button(role: .destructive) { runtime.removeInstall(model) } label: {
                Text("Remove").frame(maxWidth: .infinity)
            }
            .frame(width: 108)

        case .failed:
            HStack(spacing: 8) {
                Button("Import…") { importTarget = model }
                Button("Retry") { runtime.retryInstall(model) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: status per state

    @ViewBuilder
    private var statusLine: some View {
        switch state {
        case .notInstalled:
            Label("\(OnboardingView.gb(catalog.totalBytes)) download",
                  systemImage: "arrow.down.circle.dotted")
                .font(.caption).foregroundStyle(.tertiary)

        case .queued:
            Label("Queued", systemImage: "clock")
                .font(.caption).foregroundStyle(.secondary)

        case .downloading(let p):
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                Text("File \(p.fileIndex) of \(p.fileCount) — \(p.currentFileName) · \(OnboardingView.gb(p.totalBytes)) of \(OnboardingView.gb(p.totalExpected))")
                    .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                    .lineLimit(1)
            }

        case .paused(let bytes):
            Label("Paused · \(OnboardingView.gb(bytes)) of \(OnboardingView.gb(catalog.totalBytes))",
                  systemImage: "pause.circle")
                .font(.caption).foregroundStyle(.secondary)

        case .verifying:
            Label("Verifying checksums…", systemImage: "checkmark.shield")
                .font(.caption).foregroundStyle(.secondary)

        case .installed:
            Label("Installed · \(OnboardingView.gb(ModelStore.bytesOnDisk(model))) on disk",
                  systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)

        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .lineLimit(2)
        }
    }
}
