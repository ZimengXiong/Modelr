import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Input-mode UI: Single View (the original ImageDropView), Multi View (four tagged slots) and
// Image Sheet (one image split into per-view crops). Views only read the store and call its
// intents; heavy image work (OCR, cut-outs) runs off the main thread in SheetSplitter.

/// Single View · Multi View · Image Sheet.
struct InputModePicker: View {
    @Environment(ProjectStore.self) private var store
    let project: Project
    var disabled: Bool

    var body: some View {
        Picker("", selection: Binding(get: { project.inputMode },
                                      set: { store.setInputMode($0, for: project.id) })) {
            ForEach(InputMode.allCases) { m in
                Label(m.label, systemImage: m.icon).tag(m)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(disabled)
        .help("Single View: one photo · Multi View: up to four reference views · Image Sheet: one image with several views")
    }
}

/// A file-backed image that reloads only when its path or version changes.
struct FileImage: View {
    let url: URL?
    var reloadKey: Int = 0
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .task(id: "\(url?.path ?? "-")#\(reloadKey)") {
            image = url.flatMap { (try? Data(contentsOf: $0)).flatMap(NSImage.init(data:)) }
        }
    }
}

// MARK: - Multi View

struct MultiViewInputView: View {
    @Environment(ProjectStore.self) private var store
    let project: Project
    var locked: Bool

    var body: some View {
        VStack(spacing: 10) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow { tile(.front); tile(.back) }
                GridRow { tile(.left); tile(.right) }
            }
            footnote
        }
        .padding(16)
    }

    private func tile(_ side: ViewSide) -> some View {
        ViewSlotTile(side: side,
                     url: store.viewImageURL(side, for: project),
                     reloadKey: store.inputVersion(project.id),
                     occupied: Set(project.viewImages.keys),
                     locked: locked,
                     onImport: { dropped in
                         switch dropped {
                         case .url(let u): store.setViewImage(fromURL: u, side: side, for: project.id)
                         case .image(let img):
                             if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                                 store.setViewImage(cg, side: side, for: project.id)
                             }
                         }
                     },
                     onRemove: { store.removeViewImage(side, for: project.id) },
                     onMove: { to in store.moveViewImage(side, to: to, for: project.id) })
    }

    private var footnote: some View {
        let n = project.viewImages.count
        return HStack(spacing: 6) {
            Image(systemName: n == 0 ? "info.circle" : "checkmark.circle")
                .foregroundStyle(n == 0 ? Color.secondary : Color.green)
            Text(n == 0 ? "Add 1–4 views of the same object. Opaque photos get their background removed."
                        : "\(n) view\(n == 1 ? "" : "s") · Left/Right = the side the object's front points to in the image")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
    }
}

/// One reference-view slot: drop/choose to replace, menu to move/swap or remove.
private struct ViewSlotTile: View {
    let side: ViewSide
    let url: URL?
    let reloadKey: Int
    let occupied: Set<ViewSide>
    let locked: Bool
    let onImport: (DroppedImage) -> Void
    let onRemove: () -> Void
    let onMove: (ViewSide) -> Void
    @State private var targeted = false
    @State private var showImporter = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.quaternary.opacity(url == nil ? 0.35 : 0.2))
            if let url {
                FileImage(url: url, reloadKey: reloadKey).padding(14)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "plus.viewfinder").font(.system(size: 22, weight: .light))
                    Text(side.hint).font(.caption2)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { if !locked { showImporter = true } }
            }
            HStack {
                Text(side.label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                if url != nil && !locked { menu }
            }
            .padding(8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(url == nil ? 0.25 : 0.12),
                              style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: url == nil ? [5] : []))
        )
        .frame(minWidth: 120, maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
        .onDrop(of: [.fileURL, .image], isTargeted: $targeted) { providers in
            guard !locked else { return false }
            return Self.handleDrop(providers, onImport)
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image]) { result in
            if case .success(let u) = result {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                onImport(.url(u))
            }
        }
        .help("\(side.label) view: \(side.hint.lowercased())")
    }

    private var menu: some View {
        Menu {
            Button("Replace…") { showImporter = true }
            Menu("Move to") {
                ForEach(ViewSide.allCases.filter { $0 != side }) { other in
                    Button(occupied.contains(other) ? "\(other.label) (swap)" : other.label) { onMove(other) }
                }
            }
            Divider()
            Button("Remove", role: .destructive, action: onRemove)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(.ultraThinMaterial, in: Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    static func handleDrop(_ providers: [NSItemProvider], _ onImport: @escaping (DroppedImage) -> Void) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                var url: URL?
                if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else if let u = item as? URL { url = u }
                if let url { DispatchQueue.main.async { onImport(.url(url)) } }
            }
            return true
        }
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { obj, _ in
                if let img = obj as? NSImage { DispatchQueue.main.async { onImport(.image(img)) } }
            }
            return true
        }
        return false
    }
}

// MARK: - Image Sheet

struct SheetInputView: View {
    @Environment(ProjectStore.self) private var store
    let project: Project
    var locked: Bool

    @State private var draft: [SheetRegion] = []
    @State private var working = false
    @State private var message: String?
    @State private var showImporter = false

    private var sheetURL: URL? { store.sheetImageURL(for: project) }

    var body: some View {
        Group {
            if let sheetURL {
                editor(sheetURL)
            } else {
                ImageDropView(imageURL: nil) { dropped in
                    let url: URL?
                    switch dropped {
                    case .url(let u): url = store.setSheetImage(fromURL: u, for: project.id)
                    case .image(let img): url = store.setSheetImage(img, for: project.id)
                    }
                    if let url { split(url, grid: nil, ocr: true) }
                }
                .overlay(alignment: .bottom) {
                    Text("Drop one image with up to four views (2 × 2, 1 × 4 or 4 × 1)")
                        .font(.caption).foregroundStyle(.secondary).padding(.bottom, 40)
                }
            }
        }
        .onAppear { draft = project.sheetRegions }
        .onChange(of: project.sheetRegions) { _, new in draft = new }
    }

    private func editor(_ url: URL) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Picker("Layout", selection: Binding(
                    get: { project.sheetGrid ?? .grid2x2 },
                    set: { split(url, grid: $0, ocr: true) })) {
                    ForEach(SheetGrid.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Button {
                    split(url, grid: project.sheetGrid, ocr: true)
                } label: { Label("Detect Labels", systemImage: "text.viewfinder") }
                    .help("Re-split the grid and read view labels with Apple Vision (OCR)")
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button { showImporter = true } label: { Image(systemName: "photo.badge.plus") }
                    .help("Replace the sheet image")
            }
            .disabled(locked || working)

            SheetCanvas(url: url, regions: $draft, locked: locked || working) { edited in
                reextract(url, regions: edited)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            previews(url)

            if let message {
                Label(message, systemImage: "exclamationmark.bubble")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image]) { result in
            if case .success(let u) = result {
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                if let dest = store.setSheetImage(fromURL: u, for: project.id) { split(dest, grid: nil, ocr: true) }
            }
        }
    }

    /// One thumbnail per grid cell: the extracted cut-out + its view assignment.
    private func previews(_ url: URL) -> some View {
        HStack(spacing: 8) {
            ForEach(draft) { region in
                VStack(spacing: 4) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.3))
                        if let side = region.side {
                            FileImage(url: store.viewImageURL(side, for: project),
                                      reloadKey: store.inputVersion(project.id)).padding(4)
                        } else {
                            Image(systemName: "questionmark").foregroundStyle(.tertiary)
                        }
                    }
                    .frame(height: 64)
                    Menu {
                        ForEach(ViewSide.allCases) { s in
                            Button(s.label) { assign(s, to: region.id, url: url) }
                        }
                        Divider()
                        Button("Unused") { assign(nil, to: region.id, url: url) }
                    } label: {
                        Text(region.side?.label ?? "Assign…")
                            .font(.caption.weight(region.side == nil ? .regular : .semibold))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(locked || working)
                    .help(region.detectedText.map { "Detected label: \"\($0)\"" } ?? "Choose which view this cell shows")
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// Assign a view to a cell; a view already used elsewhere is swapped.
    private func assign(_ side: ViewSide?, to id: Int, url: URL) {
        var regions = draft
        guard let i = regions.firstIndex(where: { $0.id == id }) else { return }
        if let side, let j = regions.firstIndex(where: { $0.side == side && $0.id != id }) {
            regions[j].side = regions[i].side
        }
        regions[i].side = side
        draft = regions
        reextract(url, regions: regions)
    }

    private func split(_ url: URL, grid: SheetGrid?, ocr: Bool) {
        working = true
        message = nil
        let id = project.id
        Task.detached(priority: .userInitiated) {
            guard let cg = SheetSplitter.loadCGImage(url) else {
                await MainActor.run { working = false; message = "Couldn't read the sheet image." }
                return
            }
            let g = grid ?? SheetSplitter.guessGrid(cg)
            let regions = SheetSplitter.initialRegions(url: url, image: cg, grid: g, ocr: ocr)
            let views = SheetSplitter.extract(url: url, image: cg, regions: regions)
            await MainActor.run {
                store.applySheetSplit(grid: g, regions: regions, views: views, for: id)
                working = false
                let unassigned = regions.filter { $0.side == nil }.count
                message = unassigned == 0 ? nil
                    : "\(unassigned) cell\(unassigned == 1 ? "" : "s") without a readable view label: assign each one (sheets don't share a fixed order)."
            }
        }
    }

    private func reextract(_ url: URL, regions: [SheetRegion]) {
        working = true
        let id = project.id, grid = project.sheetGrid ?? .grid2x2
        Task.detached(priority: .userInitiated) {
            guard let cg = SheetSplitter.loadCGImage(url) else { await MainActor.run { working = false }; return }
            let views = SheetSplitter.extract(url: url, image: cg, regions: regions)
            await MainActor.run {
                store.applySheetSplit(grid: grid, regions: regions, views: views, for: id)
                working = false
                let assigned = regions.filter { $0.side != nil }
                message = assigned.count > views.count ? "Some cells had no object after background removal: adjust their crop." : nil
            }
        }
    }
}

/// The sheet image with editable crop rectangles (drag to move, corner handle to resize).
private struct SheetCanvas: View {
    let url: URL
    @Binding var regions: [SheetRegion]
    let locked: Bool
    let onCommit: ([SheetRegion]) -> Void
    @State private var size: CGSize?
    @State private var dragStart: [Int: CGRect] = [:]

    var body: some View {
        GeometryReader { geo in
            let img = size ?? CGSize(width: 1, height: 1)
            let scale = min(geo.size.width / img.width, geo.size.height / img.height)
            let origin = CGPoint(x: (geo.size.width - img.width * scale) / 2, y: (geo.size.height - img.height * scale) / 2)
            ZStack(alignment: .topLeading) {
                FileImage(url: url)
                    .frame(width: img.width * scale, height: img.height * scale)
                    .offset(x: origin.x, y: origin.y)
                ForEach(regions) { r in
                    regionView(r, scale: scale, origin: origin, imageSize: img)
                }
            }
        }
        .task(id: url.path) {
            if let cg = SheetSplitter.loadCGImage(url) { size = CGSize(width: cg.width, height: cg.height) }
        }
    }

    private func regionView(_ r: SheetRegion, scale: CGFloat, origin: CGPoint, imageSize: CGSize) -> some View {
        let rect = CGRect(x: origin.x + r.x * scale, y: origin.y + r.y * scale,
                          width: r.width * scale, height: r.height * scale)
        let color: Color = r.side == nil ? .orange : .accentColor
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .strokeBorder(color, style: StrokeStyle(lineWidth: 2, dash: r.side == nil ? [6] : []))
                .background(color.opacity(0.06))
                .contentShape(Rectangle())
                .gesture(drag(r.id, scale: scale, imageSize: imageSize, resize: false))
            Text(r.side?.label ?? "Unassigned")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(color, in: Capsule())
                .padding(4)
                .allowsHitTesting(false)
            Circle()
                .fill(color)
                .frame(width: 12, height: 12)
                .offset(x: rect.width - 8, y: rect.height - 8)
                .gesture(drag(r.id, scale: scale, imageSize: imageSize, resize: true))
                .help("Drag to resize the crop")
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .offset(x: rect.minX, y: rect.minY)
        .allowsHitTesting(!locked)
    }

    private func drag(_ id: Int, scale: CGFloat, imageSize: CGSize, resize: Bool) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { g in
                guard let i = regions.firstIndex(where: { $0.id == id }) else { return }
                let start = dragStart[id] ?? regions[i].rect
                if dragStart[id] == nil { dragStart[id] = start }
                let dx = g.translation.width / scale, dy = g.translation.height / scale
                var r = start
                if resize {
                    r.size.width = max(24, min(imageSize.width - r.minX, start.width + dx))
                    r.size.height = max(24, min(imageSize.height - r.minY, start.height + dy))
                } else {
                    r.origin.x = max(0, min(imageSize.width - r.width, start.minX + dx))
                    r.origin.y = max(0, min(imageSize.height - r.height, start.minY + dy))
                }
                regions[i].rect = r.integral
            }
            .onEnded { _ in
                dragStart[id] = nil
                onCommit(regions)
            }
    }
}
