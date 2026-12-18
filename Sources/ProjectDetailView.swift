import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Image input and 3D output. Side-by-side when there's room, stacked when narrow,
/// so nothing ever gets clipped. Status pills mirror the §4.4/§4.5 state machines
/// 1:1 — the UI shows the state machine, no bespoke strings.
struct ProjectDetailView: View {
    @Environment(AppRuntime.self) private var runtime
    @Environment(ProjectStore.self) private var store
    let project: Project
    @State private var objectLoading = false
    @State private var showSettings = false
    @State private var showHistory = false
    @State private var showPaintSettings = false
    @State private var editorInputs: MaskEditorInputs?
    @State private var renaming = false
    @State private var draftName = ""

    // Touch-up editor state (controls live in the top toolbar while editing).
    @State private var tool: MaskTool = .brush
    @State private var keepMode = false
    @State private var brushRadius: CGFloat = 22
    @StateObject private var maskHolder = MaskCanvasHolder()
    private var isEditingMask: Bool { editorInputs != nil }

    private var shapeJob: ShapeJobState { runtime.state.shapeState(project.id) }
    private var paintJob: PaintJobState { runtime.state.paintState(project.id) }

    var body: some View {
        GeometryReader { geo in
            // Prefer side-by-side; stack top/bottom only when the detail area gets
            // narrower than a minimum. The active section (paint) keeps 50%, and the
            // image+model pair stays stacked together in their half.
            let narrow = geo.size.width < 720
            let mainAxis = narrow
                ? AnyLayout(VStackLayout(spacing: 0))
                : AnyLayout(HStackLayout(spacing: 0))

            ZStack {
                if paintMode {
                    mainAxis {
                        VStack(spacing: 0) {
                            imagePane.frame(maxWidth: .infinity, maxHeight: .infinity)
                            Divider()
                            outputPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        paintPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    mainAxis {
                        imagePane.frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        outputPane.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }

                if let inputs = editorInputs {
                    MaskEditorOverlay(inputs: inputs, holder: maskHolder,
                                      tool: tool, keepMode: keepMode, brushRadius: brushRadius)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: editorInputs?.id)
            .animation(.easeInOut(duration: 0.25), value: paintMode)
        }
        .modifier(CustomToolbarTitle(name: project.name))
        // Follow installs/removals and mode switches so the picker never sits on a missing model.
        .task(id: usableModelKey) { ensureUsableShapeModel() }
        .toolbar {
            ToolbarItem(placement: .navigation) { titleView }
            // Push every other item to the trailing edge.
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            } else {
                ToolbarItem(placement: .navigation) { Spacer() }
            }
            if isEditingMask { editToolbar } else { normalToolbar }
        }
    }

    /// The project name in the toolbar, with a pencil to rename it in place.
    /// Return or clicking away saves, Escape cancels.
    @ViewBuilder
    private var titleView: some View {
        if renaming {
            HStack(spacing: 6) {
                AutoFocusTextField(text: $draftName, placeholder: "Project name",
                                   onEnd: commitRename, onCancel: { renaming = false })
                    .frame(width: 220)
                Button(action: commitRename) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white, .green)
                }
                .buttonStyle(.borderless)
                .help("Save name (Return)")
                .accessibilityLabel("Save name")
                // `renaming = false` first: the field then ends editing, and commitRename skips.
                Button { renaming = false } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white, .secondary)
                }
                .buttonStyle(.borderless)
                .help("Cancel (Esc)")
                .accessibilityLabel("Cancel rename")
            }
        } else {
            HStack(spacing: 4) {
                Text(project.name)
                    .font(.headline)
                    .lineLimit(1)
                    .onTapGesture(count: 2, perform: startRename)
                Button(action: startRename) {
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Rename project")
                .accessibilityLabel("Rename project")
            }
        }
    }

    private func startRename() {
        draftName = project.name
        renaming = true
    }

    private func commitRename() {
        guard renaming else { return }
        store.rename(project.id, to: draftName)   // ignores an empty name
        renaming = false
    }

    /// Show the paint strip while painting, on a paint error, or when viewing a paint
    /// version (so its texture is visible without replacing the shape model).
    private var paintMode: Bool {
        if paintJob.isRunning { return true }
        if case .failed = paintJob { return true }
        return project.currentGeneration?.kind == .paint
    }

    /// Input pane: the mode picker over the mode's input UI.
    private var imagePane: some View {
        VStack(spacing: 0) {
            InputModePicker(project: project, disabled: shapeJob.isRunning || isEditingMask)
                .padding(.top, 12)
            switch project.inputMode {
            case .single: singleImagePane
            case .multiView: MultiViewInputView(project: project, locked: shapeJob.isRunning)
            case .sheet: SheetInputView(project: project, locked: shapeJob.isRunning)
            }
        }
        .overlay(alignment: .bottom) {
            if project.inputMode != .single, let importError = store.importErrors[project.id] {
                Label(importError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
                    .onTapGesture { store.clearImportError(project.id) }
            }
        }
    }

    private var singleImagePane: some View {
        ZStack(alignment: .topTrailing) {
            ImageDropView(imageURL: store.imageURL(for: project),
                          reloadKey: store.inputVersion(project.id),
                          onDrop: { dropped in
                              switch dropped {
                              case .url(let url):   store.setImage(fromURL: url, for: project.id)
                              case .image(let img): store.setImage(img, for: project.id)
                              }
                          },
                          onTryExample: Examples.single.map { url in
                              { store.setImage(fromURL: url, for: project.id) }
                          },
                          locked: shapeJob.isRunning)
            if store.imageURL(for: project) != nil {
                if !project.removeBackground {
                    badge("Remove background?", system: "person.crop.rectangle.badge.xmark", prominent: true) {
                        store.setRemoveBackground(true, for: project.id)
                    }
                    .padding(14)
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    badge("Touch up removal?", system: "paintbrush.pointed", prominent: false) {
                        if let (original, mask) = store.maskEditingInputs(for: project.id) {
                            editorInputs = MaskEditorInputs(original: original, mask: mask)
                        }
                    }
                    .padding(14)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            if let importError = store.importErrors[project.id] {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(importError).font(.caption)
                        Button { store.clearImportError(project.id) } label: {
                            Image(systemName: "xmark").font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .animation(.snappy(duration: 0.2), value: project.removeBackground)
    }

    /// The paint process: the streaming 6-view grid while generating, then the
    /// interactive textured mesh once baked.
    private var paintPane: some View {
        ZStack {
            if paintJob.isRunning {
                if let grid = runtime.paintViewPreviews[project.id] {
                    StreamImage(url: grid)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(16)
                } else {
                    PointCloud().frame(width: 130, height: 130)
                }
            } else if let textured = texturedContent {
                MeshViewer(content: textured)
            }
            paintStatusOverlay
            historyOverlay
        }
    }

    /// The interactive textured mesh — only when a paint version is selected.
    private var texturedContent: ViewerContent? {
        guard project.currentGeneration?.kind == .paint else { return nil }
        return store.currentViewerContent(for: project)
    }

    /// The textured mesh + maps to export from the paint viewport (nil while painting).
    /// `mr` is set only for a PBR version → the GLB carries both textures.
    private var paintExportSource: (mesh: URL, texture: URL, mr: URL?)? {
        guard !paintJob.isRunning else { return nil }
        switch texturedContent {
        case .pbrMesh(let mesh, let albedo, let mr)?: return (mesh, albedo, mr)
        case .texturedMesh(let mesh, let tex)?:       return (mesh, tex, nil)
        default:                                      return nil
        }
    }

    @ViewBuilder
    private var paintStatusOverlay: some View {
        switch paintJob {
        case .idle:
            EmptyView()
        case .failed(let stage, let message):
            FailurePill(title: "Paint failed — \(stage)", message: message, stage: stage,
                        model: runtime.lastPaintRunDetails[project.id]?.model,
                        seed: runtime.lastPaintRunDetails[project.id]?.seed,
                        retry: { runtime.requestPaint(project.id) },
                        dismiss: { runtime.dispatch(.paintFailureDismissed(project: project.id)) })
        case .denoising(let k, let n):
            statusPill("Denoising", detail: n > 0 ? "\(k)/\(n)" : nil,
                       fraction: runtime.state.paint[project.id]?.fraction)
        default:
            statusPill(AppReducer.paintStageLabel(paintJob), detail: nil,
                       fraction: runtime.state.paint[project.id]?.fraction)
        }
    }

    // The touch-up tools take over the toolbar while editing — run/quality are
    // irrelevant mid-edit, so they're swapped out rather than shown alongside.
    @ToolbarContentBuilder
    private var editToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Picker("", selection: $tool) {
                Image(systemName: "paintbrush.pointed.fill").tag(MaskTool.brush)
                Image(systemName: "lasso").tag(MaskTool.lasso)
            }
            .pickerStyle(.segmented).help("Brush or lasso")

            Picker("", selection: $keepMode) {
                Image(systemName: "minus").tag(false)
                Image(systemName: "plus").tag(true)
            }
            .pickerStyle(.segmented).help("Remove (−) or keep (+)")

            if tool == .brush {
                HStack(spacing: 6) {
                    Image(systemName: "circle.dotted").foregroundStyle(.secondary).imageScale(.small)
                    Slider(value: $brushRadius, in: 3...90).frame(width: 100)
                }
            }

            Button { maskHolder.canvas?.fit() } label: {
                Image(systemName: "arrow.up.left.and.down.right.magnifyingglass")
            }
            .help("Fit")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { editorInputs = nil } label: { Image(systemName: "xmark") }
                .help("Cancel")
            Button {
                if let mask = maskHolder.canvas?.currentMask() {
                    store.applyEditedMask(mask, for: project.id)
                }
                editorInputs = nil
            } label: { Image(systemName: "checkmark") }
                .buttonStyle(.borderedProminent)
                .help("Apply")
        }
    }

    @ToolbarContentBuilder
    private var normalToolbar: some ToolbarContent {
        // Island 2 — SHAPE setup: which model, and how hard it works.
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 12) {
                shapeModelMenu
                Divider().frame(height: 18)
                configButton(settingsLabel, icon: "slider.horizontal.3", disabled: shapeJob.isRunning) {
                    showSettings = true
                }
                .help("Quality, steps, memory")
                .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                    ModelSettingsPopover(projectID: project.id).environment(store)
                }
            }
            .padding(.horizontal, 10)
        }

        // Island 3 — PAINT setup: texture model/quality (incl. "Paint after Generate") and a
        // manual re-paint. Without a paint model it collapses to one "Add Color" entry point.
        if store.hasShapeInput(project) || project.currentGeneration != nil {
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) {
                paintIsland
            }
        }

        // Island 4 — the primary actions, always last and always present: make, then take out.
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                shapeActionButton
                exportMenu
            }
        }
    }

    /// What Export writes: the painted mesh (+ maps) when a paint version is shown, else the
    /// shape mesh. Nil while a run is writing a new one.
    private var exportSource: (mesh: URL, texture: URL?, mr: URL?)? {
        if shapeJob.isRunning || paintJob.isRunning { return nil }
        if let painted = paintExportSource { return (painted.mesh, painted.texture, painted.mr) }
        return store.shapeMeshURL(for: project).map { ($0, nil, nil) }
    }

    private var exportMenu: some View {
        let source = exportSource
        return Menu {
            Section(source?.texture != nil ? "Painted model" : "Shape") {
                ForEach(MeshExportFormat.allCases) { fmt in
                    if fmt == .threeMF, source?.texture != nil {
                        // A painted model: pick how many filament colors the texture becomes.
                        Menu {
                            ForEach([4, 8, 16], id: \.self) { n in
                                Button("\(n) colors") {
                                    if let source {
                                        startExport(meshURL: source.mesh, texture: source.texture,
                                                    metallicRoughness: source.mr, format: fmt, colorCount: n)
                                    }
                                }
                            }
                        } label: {
                            Label(fmt.menuTitle, systemImage: fmt.icon)
                        }
                    } else {
                        Button {
                            if let source {
                                startExport(meshURL: source.mesh, texture: source.texture,
                                            metallicRoughness: source.mr, format: fmt)
                            }
                        } label: {
                            Label(fmt == .threeMF ? "3MF · geometry (paint first for color)" : fmt.menuTitle,
                                  systemImage: fmt.icon)
                        }
                    }
                }
            }
        } label: {
            // `.menuStyle(.button)` + `.plain` renders this label as-is (the borderless menu
            // style re-renders it as a native pop-up, with a full-size icon and no capsule).
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up").imageScale(.small)
                Text("Export")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .frame(minWidth: 96, minHeight: Self.pillHeight, maxHeight: Self.pillHeight)
            .background(Color.primary.opacity(0.10), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(source == nil)
        .help(source == nil ? "Generate a shape to export it" : "Export model (STL, GLB, OBJ, PLY)")
    }

    @ViewBuilder
    private var paintIsland: some View {
        if anyPaintModelInstalled {
            HStack(spacing: 12) {
                configButton(paintLabel, icon: "paintpalette", disabled: paintJob.isRunning) {
                    showPaintSettings = true
                }
                .help("Paint model, quality, and painting after every Generate")
                .popover(isPresented: $showPaintSettings, arrowEdge: .bottom) {
                    PaintSettingsPopover(projectID: project.id).environment(store)
                }
                if hasShapeMesh || paintJob.isRunning {
                    Divider().frame(height: 18)
                    paintActionButton
                }
            }
            .padding(.horizontal, 10)
        } else {
            configButton("Add Color", icon: "paintpalette", disabled: false) {
                runtime.showModelManager()
            }
            .padding(.horizontal, 10)
            .help("Install a paint model to texture your shapes")
        }
    }

    /// Changes whenever the input mode or the set of installed shape models changes.
    private var usableModelKey: String {
        let installed = ShapeModel.allCases.filter { runtime.state.installState($0.modelID).isInstalled }
        return project.inputMode.rawValue + ":" + installed.map(\.rawValue).joined(separator: ",")
    }

    private func ensureUsableShapeModel() {
        guard !shapeJob.isRunning else { return }
        // Only when the project's model is really absent: not while it is being verified at
        // launch, queued or downloading (the user asked for it).
        switch runtime.state.installState(project.effectiveShapeModel.modelID) {
        case .notInstalled, .failed: break
        default: if ShapeModel.compatible(with: project.inputMode).contains(project.effectiveShapeModel) { return }
        }
        store.ensureUsableShapeModel(for: project.id) { runtime.state.installState($0.modelID).isInstalled }
    }

        // MARK: - install-state gates (§4.9 weightsMissing / §5 edge states)

    /// Multi-view modes need the multi-view checkpoint; Single View works with any shape model.
    private var anyShapeModelInstalled: Bool {
        if project.inputMode.isMultiView { return runtime.state.installState(project.effectiveShapeModel.modelID).isInstalled }
        return ShapeModel.allCases.contains { runtime.state.installState($0.modelID).isInstalled }
    }

    /// Get the model this mode needs: start the multi-view download right away (progress shows
    /// in Settings → Models), else open the model manager.
    private func getShapeModel() {
        if project.inputMode.isMultiView {
            let id = project.effectiveShapeModel.modelID
            switch runtime.state.installState(id) {
            case .notInstalled, .failed: runtime.install(id)
            case .paused: runtime.resumeInstall(id)
            default: break
            }
        }
        runtime.showModelManager()
    }

    private var getModelTitle: String {
        guard project.inputMode.isMultiView else { return "Get Models" }
        switch runtime.state.installState(project.effectiveShapeModel.modelID) {
        case .downloading(let p): return "Downloading \(Int(p.fraction * 100))%"
        case .queued, .verifying: return "Preparing Model…"
        default: return "Get Model"
        }
    }

    private var getModelHelp: String {
        guard project.inputMode.isMultiView else { return "Install a shape model to generate" }
        let model = project.effectiveShapeModel
        return "Get the \(model.label) model. \(model.detail)"
    }

    private var anyPaintModelInstalled: Bool {
        runtime.state.installState(.paintSmall).isInstalled
            || runtime.state.installState(.paintLarge).isInstalled
    }
    private var hasShapeMesh: Bool { store.shapeMeshURL(for: project) != nil }

    /// A section's config control: section icon + the current setting, opens a popover.
    /// Identical shape for Shape and Paint so the two islands read consistently.
    private func configButton(_ text: String, icon: String, disabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.callout).foregroundStyle(.secondary)
                Text(text).font(.callout.weight(.medium)).foregroundStyle(.primary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
    }

    /// A section's primary action: a filled, color-coded capsule. The fill stays on the
    /// capsule, never flooding the toolbar island. Same shape for both sections.
    private func actionPill(_ title: String, _ icon: String, fill: Color,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(minWidth: 96, minHeight: Self.pillHeight)
                .background(fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Paint config summary for the toolbar (model + chosen texture quality).
    private var paintLabel: String {
        let quality = project.paintAdvanced ? "Custom" : project.paintQuality.label
        return "\(project.paintModel.label) · \(quality)" + (project.autoPaint ? " · Auto" : "")
    }

    /// Every toolbar pill (Generate, Paint, Export) shares this height and capsule shape.
    private static let pillHeight: CGFloat = 28

    private var paintPink: Color { Color(red: 0.90, green: 0.25, blue: 0.85) }
    private var shapeBlue: Color { Color(red: 0.20, green: 0.50, blue: 0.95) }

    @ViewBuilder
    private var shapeActionButton: some View {
        if !store.hasShapeInput(project) && !shapeJob.isRunning {
            // Nothing to generate from yet: keep the button in place (stable toolbar), say why.
            actionPill("Generate", "play.fill", fill: shapeBlue) {}
                .disabled(true)
                .opacity(0.45)
                .help(project.inputMode == .single ? "Add an image first" : "Add at least one view first")
        } else {
            if shapeJob.isRunning {
                // Cancel edges exist for Preparing…Decoding only (§4.4): the
                // button stays visible but inert during Meshing/Committing.
                actionPill("Stop", "stop.fill", fill: .red) { runtime.cancelShape(project.id) }
                    .disabled(!shapeJob.isCancellable)
                    .opacity(shapeJob.isCancellable ? 1 : 0.45)
            } else if !anyShapeModelInstalled {
                // No shape weights at all: an explicit CTA that routes to the model
                // manager (§4.9 weightsMissing — never a bare error).
                actionPill(getModelTitle, "arrow.down.circle", fill: .gray) { getShapeModel() }
                    .help(getModelHelp)
            } else if project.generations.isEmpty {
                actionPill("Generate", "play.fill", fill: shapeBlue) { runtime.requestGenerate(project.id) }
            } else {
                actionPill("Regenerate", "arrow.clockwise", fill: shapeBlue) { runtime.requestGenerate(project.id) }
            }
        }
    }

    @ViewBuilder
    private var paintActionButton: some View {
        if paintJob.isRunning {
            // Every stage before Committing can be stopped (see PaintJobState.isCancellable).
            actionPill("Stop", "stop.fill", fill: .red) { runtime.cancelPaint(project.id) }
                .disabled(!paintJob.isCancellable)
                .opacity(paintJob.isCancellable ? 1 : 0.45)
        } else {
            actionPill(project.currentGeneration?.kind == .paint ? "Repaint" : "Paint",
                       "paintbrush.fill", fill: paintPink) { runtime.requestPaint(project.id) }
                .help("Texture the current shape now")
        }
    }

    /// App-styled corner badge (rounded, material/accent, padded) for the image pane.
    private func badge(_ title: String, system: String, prominent: Bool,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: system)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .foregroundStyle(prominent ? Color.white : Color.primary)
        .background(
            prominent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.ultraThinMaterial),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(prominent ? 0.0 : 0.10))
        )
        .shadow(color: .black.opacity(0.22), radius: 9, y: 3)
    }

    private var outputPane: some View {
        ZStack {
            if let content = displayedContent {
                MeshViewer(content: content, onLoading: { objectLoading = $0 })
            } else if shapeJob.isRunning {
                PointCloud()                     // animation while loading (no content yet)
                    .frame(width: 150, height: 150)
            } else if store.hasShapeInput(project), case .idle = shapeJob {
                // Image imported but nothing generated yet: a clear CTA in the pane
                // itself (the toolbar pill alone is easy to miss on first use).
                generateCTA
            }
            statusOverlay
            if !paintMode { historyOverlay }      // in paint mode it sits on the paint pane
        }
    }

    /// Empty-state call to action for the shape pane. Routes to the model manager
    /// when no shape model is installed (§4.9 weightsMissing), otherwise generates.
    private var generateCTA: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No 3D model yet")
                .font(.callout)
                .foregroundStyle(.secondary)
            if anyShapeModelInstalled {
                actionPill("Generate", "play.fill", fill: shapeBlue) { runtime.requestGenerate(project.id) }
            } else {
                actionPill(getModelTitle, "arrow.down.circle", fill: .gray) { getShapeModel() }
                    .help(getModelHelp)
                Text(project.inputMode.isMultiView ? "Multi-view input needs the Hunyuan3D-2mv model"
                                                   : "Install a shape model to generate")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Version history

    /// Version history, floating in the top-right corner of the right-most viewer.
    @ViewBuilder
    private var historyOverlay: some View {
        if !project.generations.isEmpty {
            Button { showHistory = true } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(.white.opacity(0.12)))
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Version history (\(project.generations.count))")
            .accessibilityLabel("Version history")
            .popover(isPresented: $showHistory, arrowEdge: .bottom) {
                VersionHistoryView(projectID: project.id, onClose: { showHistory = false })
                    .environment(store)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(10)
        }
    }

    // MARK: - Export

    private func startExport(meshURL: URL, texture: URL?, metallicRoughness: URL? = nil,
                             format: MeshExportFormat,
                             colorCount: Int = ThreeMFExporter.defaultColorCount) {
        let panel = NSSavePanel()
        let safe = project.name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safe.isEmpty ? "model" : safe).\(format.ext)"
        if let ut = UTType(filenameExtension: format.ext) { panel.allowedContentTypes = [ut] }
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = "Export \(format.ext.uppercased())"
        panel.begin { response in
            guard response == .OK, let dest = panel.url else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try MeshExporter.export(meshURL: meshURL, texture: texture,
                                            metallicRoughness: metallicRoughness,
                                            format: format, colorCount: colorCount, to: dest)
                    DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
                } catch {
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.messageText = "Export failed"
                        alert.informativeText = "\(error)"
                        alert.runModal()
                    }
                }
            }
        }
    }

    /// The currently-selected shape config (what the next Start/Regenerate will use),
    /// so it updates immediately when you change quality. Full quant is omitted.
    private var settingsLabel: String {
        let s = project.resolvedSettings
        let quality = project.advancedMode ? "Custom" : project.quality.label
        return s.quant == .full ? quality : "\(quality) · \(s.quant.label)"
    }

    /// Shape model dropdown: every model this input mode can use. Installed ones switch
    /// directly; missing ones start their download (progress in Settings → Models).
    private var shapeModelMenu: some View {
        let current = project.effectiveShapeModel
        return Menu {
            Section(project.inputMode.isMultiView ? "Multi-view models" : "Shape models") {
                ForEach(ShapeModel.compatible(with: project.inputMode)) { m in
                    let state = runtime.state.installState(m.modelID)
                    if state.isInstalled {
                        // A Toggle draws the system checkmark in the menu's own check column.
                        Toggle(isOn: Binding(get: { m == current },
                                             set: { if $0 { store.setShapeModel(m, for: project.id) } })) {
                            Text(m.label)
                            Text(m.detail)
                        }
                    } else {
                        Button {
                            switch state {
                            case .paused: runtime.resumeInstall(m.modelID)
                            case .notInstalled, .failed: runtime.install(m.modelID)
                            default: break
                            }
                            runtime.showModelManager()
                        } label: {
                            Text(m.label)
                            Text("\(downloadHint(state, m)) · \(m.detail)")
                        }
                    }
                }
            }
            Divider()
            Button("Manage Models…") { runtime.showModelManager() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cube")
                Text(current.label)
            }
            .font(.callout)
            .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(shapeJob.isRunning)
        .help(project.inputMode.isMultiView
              ? "Multi-view model: Turbo is fastest, Fast adds detail, Standard is best but slowest"
              : "Shape model: Small is fastest, Large adds detail, MV Turbo treats the image as the front view")
    }

    private func downloadHint(_ state: ModelInstallState, _ m: ShapeModel) -> String {
        switch state {
        case .downloading(let p): return "Downloading \(Int(p.fraction * 100))%"
        case .queued, .verifying: return "Preparing…"
        case .paused: return "Paused, click to resume"
        default: return "Download \(OnboardingView.gb(ModelCatalog.model(m.modelID).totalBytes))"
        }
    }

    /// What to show in the viewer: the latest streamed preview mesh while running,
    /// else the final mesh.
    private var displayedContent: ViewerContent? {
        if let preview = runtime.shapePreviews[project.id],
           FileManager.default.fileExists(atPath: preview.path) {
            return .mesh(preview)
        }
        // The model pane is always the (untextured) shape geometry.
        if let shape = store.shapeMeshURL(for: project) { return .mesh(shape) }
        return nil
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch shapeJob {
        case .idle:
            // Not generating, but the (large) mesh may still be loading into the view —
            // right after a run finishes, or when switching to another project.
            if objectLoading {
                statusPill("Loading object…", detail: nil, fraction: nil)
            } else if let r = runtime.lastShapeReport[project.id] {
                runReport(r)
            }
        case .failed(let stage, let message):
            FailurePill(title: "Couldn't generate — \(stage)", message: message, stage: stage,
                        model: runtime.lastShapeRunDetails[project.id]?.model,
                        seed: runtime.lastShapeRunDetails[project.id]?.seed,
                        retry: { runtime.requestGenerate(project.id) },
                        dismiss: { runtime.dispatch(.shapeFailureDismissed(project: project.id)) })
        case .denoising(let k, let n):
            statusPill("Denoising", detail: n > 0 ? "\(k)/\(n)" : nil,
                       fraction: runtime.state.shape[project.id]?.fraction)
        default:
            statusPill(AppReducer.shapeStageLabel(shapeJob), detail: nil,
                       fraction: runtime.state.shape[project.id]?.fraction)
        }
    }

    /// Time + peak memory of the run that just finished (bottom-left, unobtrusive).
    private func runReport(_ r: ShapeRunReport) -> some View {
        VStack {
            Spacer()
            HStack {
                Label(String(format: "%.0f s · peak %.1f GB%@%@", r.totalSeconds, Double(r.peakMLXBytes) / 1e9,
                             r.views > 1 ? " · \(r.views) views" : "", r.lowMemory ? " · low-memory" : ""),
                      systemImage: "gauge.with.dots.needle.33percent")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
            }
            .padding(12)
        }
        .help("Engine time and MLX peak memory of the last run")
    }

    private func statusPill(_ label: String, detail: String?, fraction: Double?) -> some View {
        VStack {
            Spacer()
            VStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let started = runtime.shapeStartedAt[project.id]
                    let elapsed = shapeJob.isRunning ? started.map { Int(ctx.date.timeIntervalSince($0)) } : nil
                    Text((detail.map { "\(label) \($0)" } ?? label)
                         + (elapsed.map { String(format: " · %d:%02d", $0 / 60, $0 % 60) } ?? ""))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                SmoothProgressBar(fraction: fraction)
                    .frame(width: 200, height: 4)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.bottom, 22)
        }
    }
}

/// §4.9 engineFailed: the sticky failure pill. Retry re-dispatches the original
/// request event (the reducer accepts a new run from Failed); Details opens a
/// popover with the full message, stage, model, and seed, plus Copy details.
private struct FailurePill: View {
    let title: String
    let message: String
    let stage: String
    let model: String?
    let seed: UInt64?
    let retry: () -> Void
    let dismiss: () -> Void
    @State private var showDetails = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(title)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            HStack(spacing: 12) {
                Button("Retry", action: retry)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Details…") { showDetails = true }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .popover(isPresented: $showDetails, arrowEdge: .bottom) { detailsView }
                Button("Dismiss", action: dismiss)
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
        .padding(16)
        .frame(maxWidth: 280)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var detailsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Failure Details").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                GridRow {
                    Text("Stage").foregroundStyle(.secondary)
                    Text(stage)
                }
                if let model {
                    GridRow {
                        Text("Model").foregroundStyle(.secondary)
                        Text(model)
                    }
                }
                if let seed {
                    GridRow {
                        Text("Seed").foregroundStyle(.secondary)
                        Text(String(seed)).monospacedDigit()
                    }
                }
            }
            .font(.caption)
            Divider()
            ScrollView {
                Text(message)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(detailsText, forType: .string)
            } label: {
                Label("Copy Details", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 320)
    }

    private var detailsText: String {
        var lines = ["Stage: \(stage)"]
        if let model { lines.append("Model: \(model)") }
        if let seed { lines.append("Seed: \(seed)") }
        lines.append("Message: \(message)")
        return lines.joined(separator: "\n")
    }
}

/// Loads an image from a (changing) URL, decoding only when the path changes — used
/// for the streaming paint view-grid so frequent status re-renders don't re-decode.
private struct StreamImage: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .task(id: url.path) {
            image = (try? Data(contentsOf: url)).flatMap(NSImage.init(data:))
        }
    }
}

/// The toolbar shows our own title (with rename), so the system one is hidden. The window
/// keeps the project name for the Window menu and Mission Control where the OS allows it.
private struct CustomToolbarTitle: ViewModifier {
    let name: String
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.navigationTitle(name).toolbar(removing: .title)
        } else {
            content.navigationTitle("")
        }
    }
}
