import SwiftUI
import AppKit
import ImageIO

struct ContentView: View {
    @Environment(AppRuntime.self) private var runtime
    @Environment(ProjectStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    @FocusState private var sidebarFocused: Bool

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.projects) { project in
                            sidebarRow(project).id(project.id)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                }
                .focusable()
                .focused($sidebarFocused)
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { moveSelection(-1); return .handled }
                .onKeyPress(.downArrow) { moveSelection(1); return .handled }
                // A new project is inserted at the top: bring it into view.
                .onChange(of: store.projects.first?.id) { _, first in
                    guard let first else { return }
                    DispatchQueue.main.async { withAnimation { proxy.scrollTo(first, anchor: .top) } }
                }
                .onChange(of: store.selection) { _, id in
                    guard let id else { return }
                    withAnimation { proxy.scrollTo(id) }
                }
            }
            .navigationTitle("Projects")
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            .toolbar {
                ToolbarItem {
                    Button {
                        store.newProject()
                    } label: {
                        Label("New Project", systemImage: "plus")
                    }
                    .help("New Project")
                }
            }
            .overlay {
                if store.projects.isEmpty {
                    ContentUnavailableView {
                        Label("No Projects", systemImage: "cube")
                    } description: {
                        Text("Click + to start.")
                    }
                }
            }
        } detail: {
            if let id = store.selection,
               let project = store.projects.first(where: { $0.id == id }) {
                ProjectDetailView(project: project)
                    .id(project.id)
            } else {
                ContentUnavailableView {
                    Label("No Project Selected", systemImage: "cube.transparent")
                } description: {
                    Text("Create a project, then drag in an image.")
                }
            }
        }
        .overlay(alignment: .bottom) { DownloadBar() }
        .animation(.snappy(duration: 0.25), value: runtime.state.activeInstall)
        .sheet(isPresented: onboardingPresented) {
            OnboardingView()
                .environment(runtime)
                .interactiveDismissDisabled()
        }
        .onChange(of: runtime.modelManagerSignal) { _, _ in
            openSettings()                       // generation CTA without weights (§4.9)
        }
    }

    /// One sidebar row: its own rounded highlight with a gap to the next row, so neighbours
    /// never merge into one block (the system list draws them edge to edge).
    private func sidebarRow(_ project: Project) -> some View {
        let selected = store.selection == project.id
        return ProjectRow(project: project, selected: selected)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onTapGesture {
                store.selection = project.id
                sidebarFocused = true          // so ↑/↓ move between projects right away
            }
            .contextMenu {
                Button(role: .destructive) {
                    runtime.deleteProject(project.id)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { store.selection = project.id }   // VoiceOver / AXPress select
    }

    private func moveSelection(_ delta: Int) {
        guard !store.projects.isEmpty else { return }
        let current = store.projects.firstIndex { $0.id == store.selection } ?? -delta
        let next = min(max(current + delta, 0), store.projects.count - 1)
        store.selection = store.projects[next].id
    }

    /// First-run sheet visibility mirrors §4.1: shown while phase == onboarding.
    private var onboardingPresented: Binding<Bool> {
        Binding(get: { runtime.state.phase == .onboarding },
                set: { shown in
                    if !shown && runtime.state.phase == .onboarding {
                        runtime.dispatch(.onboardingSkipped)   // Esc/close = Later
                    }
                })
    }
}

/// A row in the sidebar: a squircle thumbnail of the project's image + name/status.
struct ProjectRow: View {
    @Environment(AppRuntime.self) private var runtime
    @Environment(ProjectStore.self) private var store
    let project: Project
    var selected = false
    @State private var thumb: NSImage?

    private var thumbKey: String {
        "\(store.representativeImageURL(for: project)?.path ?? "none")#\(store.inputVersion(project.id))"
    }

    var body: some View {
        HStack(spacing: 10) {
            thumbnail
            VStack(alignment: .leading, spacing: 1) {
                Text(project.name)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .lineLimit(1)
                if let running = runningLine {
                    Text(running)
                        .font(.caption2)
                        .foregroundStyle(selected ? AnyShapeStyle(Color.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                } else {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(selected ? AnyShapeStyle(Color.white.opacity(0.7)) : AnyShapeStyle(.tertiary))
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .task(id: thumbKey) {
            let key = thumbKey as NSString
            if let cached = Self.cache.object(forKey: key) { thumb = cached; return }
            let url = store.representativeImageURL(for: project)
            let img = await Task.detached(priority: .utility) { Self.loadThumb(url) }.value
            if let img { Self.cache.setObject(img, forKey: key) }
            if !Task.isCancelled { thumb = img }
        }
    }

    /// Shared, auto-evicting thumbnail cache so scrolling never re-decodes.
    private static let cache = NSCache<NSString, NSImage>()

    private var thumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let thumb {
                    // Fit, not fill: cut-out views are tall and tight, and filling a square
                    // crops them to the torso.
                    Image(nsImage: thumb).resizable().scaledToFit().padding(1)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 28, height: 28)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.white.opacity(0.08))
            )

            if let dot = statusDot {
                Circle()
                    .fill(dot)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(Color(NSColor.controlBackgroundColor), lineWidth: 1.5))
                    .offset(x: 3, y: 3)
            }
        }
    }

    /// Status text while a job runs — the §4.4/§4.5 stage names, 1:1.
    private var runningLine: String? {
        let shape = runtime.state.shapeState(project.id)
        if shape.isRunning {
            if case .denoising(let k, let n) = shape, n > 0 {
                return "Denoising \(k)/\(n)"
            }
            return AppReducer.shapeStageLabel(shape)
        }
        let paint = runtime.state.paintState(project.id)
        if paint.isRunning {
            if case .denoising(let k, let n) = paint, n > 0 {
                return "Painting \(k)/\(n)"
            }
            return AppReducer.paintStageLabel(paint)
        }
        return nil
    }

    private var statusDot: Color? {
        let shape = runtime.state.shapeState(project.id)
        let paint = runtime.state.paintState(project.id)
        if shape.isRunning || paint.isRunning { return .accentColor }
        if case .failed = shape { return .yellow }
        if case .failed = paint { return .yellow }
        return nil
    }

    private var subtitle: String {
        var s = project.effectiveShapeModel.label
        if project.inputMode != .single { s = "\(project.inputMode.label) · " + s }
        if project.quantization != .full { s += " · \(project.quantization.label)" }
        return s
    }

    /// Efficient downsampled thumbnail (decodes to ~72px, not the full image).
    /// nonisolated so it can run on the detached decode task without hopping back.
    private nonisolated static func loadThumb(_ url: URL?) -> NSImage? {
        guard let url, FileManager.default.fileExists(atPath: url.path),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 72,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
