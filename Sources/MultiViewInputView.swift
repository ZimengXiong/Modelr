import SwiftUI
import AppKit
import ImageIO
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

/// A file-backed image that reloads only when its URL changes. Decode + downsampling run off
/// the main thread; the thumbnail is sized to roughly twice the on-screen size.
struct FileImage: View {
    let url: URL?
    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height)
            let scale = displayScale
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Color.clear
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .task(id: url?.path) {
                guard let url else {
                    image = nil
                    return
                }
                let maxPixel = side > 1 ? Int((side * scale * 2).rounded()) : 1024
                let cg = await Task.detached(priority: .userInitiated) {
                    FileImage.loadThumbnail(url, maxPixelSize: max(maxPixel, 64))
                }.value
                guard !Task.isCancelled else { return }
                image = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }
        }
    }

    nonisolated private static func loadThumbnail(_ url: URL, maxPixelSize: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }
}

// MARK: - Multi View

/// Serial async gate: at most one full-res view import (load + Vision cutout) runs at a time;
/// the rest wait in order while their tiles show a spinner.
private actor ImportGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

private let viewImportGate = ImportGate()

struct MultiViewInputView: View {
    @Environment(ProjectStore.self) private var store
    let project: Project
    var locked: Bool
    @State private var importing: Set<ViewSide> = []
    @State private var errorMessage: String?
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 10) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow { tile(.front); tile(.back) }
                GridRow { tile(.left); tile(.right) }
            }
            footnote
            if project.viewImages.isEmpty, importing.isEmpty, !locked, !Examples.views.isEmpty {
                TryExampleButton {
                    importViews(Examples.views.map(DroppedImage.url), startingAt: .front)
                }
            }
            if let notice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
    }

    private func tile(_ side: ViewSide) -> some View {
        ViewSlotTile(side: side,
                     url: store.viewImageURL(side, for: project),
                     occupied: Set(project.viewImages.keys),
                     locked: locked,
                     importing: importing.contains(side),
                     onImport: { images in importViews(images, startingAt: side) },
                     onRemove: { store.removeViewImage(side, for: project.id) },
                     onMove: { to in store.moveViewImage(side, to: to, for: project.id) })
    }

    /// Several images at once: the first goes to the tile they were dropped on, the rest fill the
    /// empty slots in order (front, left, back, right). Images beyond the free slots are skipped.
    private func importViews(_ images: [DroppedImage], startingAt side: ViewSide) {
        guard !images.isEmpty else { return }
        let free = ViewSide.allCases.filter {
            $0 != side && project.viewImages[$0] == nil && !importing.contains($0)
        }
        let targets = [side] + free
        for (image, target) in zip(images, targets) { importView(image, side: target) }
        let skipped = images.count - min(images.count, targets.count)
        notice = skipped > 0
            ? "Skipped \(skipped) image\(skipped == 1 ? "" : "s"): only \(ViewSide.allCases.count) views are used."
            : nil
    }

    /// Import off the main thread (load, Vision cutout, PNG encode live in ProjectStore's
    /// async setters) and show a spinner on that tile until it finishes.
    private func importView(_ dropped: DroppedImage, side: ViewSide) {
        guard !importing.contains(side) else { return }
        let id = project.id
        importing.insert(side)
        errorMessage = nil
        Task {
            await viewImportGate.acquire()
            switch dropped {
            case .url(let u):
                // Hold security-scoped access until the async import has finished reading.
                let scoped = u.startAccessingSecurityScopedResource()
                await store.setViewImage(fromURL: u, side: side, for: id)
                if scoped { u.stopAccessingSecurityScopedResource() }
            case .image(let img):
                if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    await store.setViewImage(cg, side: side, for: id)
                } else {
                    errorMessage = "Couldn't read the dropped image."
                }
            }
            await viewImportGate.release()
            importing.remove(side)
        }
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
    let occupied: Set<ViewSide>
    let locked: Bool
    let importing: Bool
    let onImport: ([DroppedImage]) -> Void
    let onRemove: () -> Void
    let onMove: (ViewSide) -> Void
    @State private var targeted = false
    @State private var showImporter = false
    @State private var importError: String?

    private var busy: Bool { locked || importing }

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.quaternary.opacity(url == nil ? 0.35 : 0.2))
            if let url {
                FileImage(url: url).padding(14)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "plus.viewfinder").font(.system(size: 22, weight: .light))
                    Text(side.hint).font(.caption2)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { if !busy { showImporter = true } }
            }
            if importing {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial.opacity(0.5))
                    .allowsHitTesting(false)
            }
            HStack {
                Text(side.label)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                if url != nil && !busy { menu }
            }
            .padding(8)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(url == nil ? 0.25 : 0.12),
                              style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: url == nil ? [5] : []))
        )
        .frame(minWidth: 120, maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
        .onDrop(of: DropLoader.types, isTargeted: $targeted) { providers in
            guard !busy, !providers.isEmpty else { return false }
            DropLoader.load(providers) { images in onImport(images) }
            return true
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                onImport(urls.map(DroppedImage.url))
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    importError = error.localizedDescription
                }
            }
        }
        .alert("Couldn't import image", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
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
        .accessibilityLabel("\(side.label) view options")
    }
}

// MARK: - Image Sheet

struct SheetInputView: View {
    @Environment(ProjectStore.self) private var store
    let project: Project
    var locked: Bool

    @State private var draft: [SheetRegion] = []
    @State private var working = false
    @State private var activeExtracts = 0
    @State private var extractGeneration = 0
    @State private var message: String?
    @State private var showImporter = false
    @State private var importingSheet = false

    private var sheetURL: URL? { store.sheetImageURL(for: project) }

    var body: some View {
        Group {
            if let sheetURL {
                editor(sheetURL)
                    // Dropping onto the editor replaces the sheet (first image; the rest are skipped).
                    .onDrop(of: DropLoader.types, isTargeted: nil) { providers in
                        guard !(locked || working || importingSheet), !providers.isEmpty else { return false }
                        DropLoader.load(providers) { images in
                            if let first = images.first { importSheet(first) }
                        }
                        return true
                    }
            } else {
                ImageDropView(imageURL: nil, onDrop: { dropped in importSheet(dropped) },
                              onTryExample: Examples.sheet.map { url in { importSheet(.url(url)) } })
                .overlay {
                    if importingSheet { ProgressView().controlSize(.small) }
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

    /// Copy/encode the sheet off the main thread (async store setter), then split it.
    private func importSheet(_ dropped: DroppedImage) {
        guard !importingSheet else { return }
        importingSheet = true
        message = nil
        let id = project.id
        Task {
            let url: URL?
            switch dropped {
            case .url(let u):
                // Hold security-scoped access until the async copy has finished reading.
                let scoped = u.startAccessingSecurityScopedResource()
                url = await store.setSheetImage(fromURL: u, for: id)
                if scoped { u.stopAccessingSecurityScopedResource() }
            case .image(let img):
                url = await store.setSheetImage(img, for: id)
            }
            importingSheet = false
            if let url {
                split(url, grid: nil, ocr: true)
            } else {
                message = store.importErrors[id] ?? "Couldn't import the sheet image."
            }
        }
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
                if working || importingSheet || activeExtracts > 0 { ProgressView().controlSize(.small) }
                Button { showImporter = true } label: { Image(systemName: "photo.badge.plus") }
                    .help("Replace the sheet image")
                    .accessibilityLabel("Replace sheet image")
            }
            .disabled(locked || working || importingSheet)

            SheetCanvas(url: url, regions: $draft, locked: locked || working || importingSheet,
                        onReplace: { showImporter = true }) { edited in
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
            switch result {
            case .success(let u):
                importSheet(.url(u))
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    message = error.localizedDescription
                }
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
                            FileImage(url: store.viewImageURL(side, for: project)).padding(4)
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
        extractGeneration += 1
        let generation = extractGeneration
        let id = project.id
        Task.detached(priority: .userInitiated) {
            guard let cg = SheetSplitter.loadCGImage(url) else {
                await MainActor.run {
                    guard generation == extractGeneration else { return }
                    working = false
                    message = "Couldn't read the sheet image."
                }
                return
            }
            let g = grid ?? SheetSplitter.guessGrid(cg)
            let regions = SheetSplitter.initialRegions(url: url, image: cg, grid: g, ocr: ocr)
            let views = SheetSplitter.extract(url: url, image: cg, regions: regions)
            await MainActor.run {
                guard generation == extractGeneration else { return }
                store.applySheetSplit(grid: g, regions: regions, views: views, for: id)
                working = false
                let unassigned = regions.filter { $0.side == nil }.count
                message = unassigned == 0 ? nil
                    : "\(unassigned) cell\(unassigned == 1 ? "" : "s") without a readable view label: assign each one (sheets don't share a fixed order)."
            }
        }
    }

    /// Re-extract only the regions whose rect or side changed; unchanged views keep their file
    /// on disk. Last commit wins: an older extraction that finishes late is dropped (generation
    /// check), so the editor stays interactive between drags instead of locking on every commit.
    private func reextract(_ url: URL, regions: [SheetRegion]) {
        let id = project.id, grid = project.sheetGrid ?? .grid2x2
        let previous = project.sheetRegions
        let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Unchanged region (same id, rect and side) with an existing PNG on disk: keep it.
        let keptSides = Set(regions.compactMap { r -> ViewSide? in
            guard let side = r.side, let old = previousByID[r.id],
                  old.side == side, old.rect == r.rect,
                  store.viewImageURL(side, for: project) != nil else { return nil }
            return side
        })
        let toExtract = regions.filter { r in
            guard let side = r.side else { return false }
            return !keptSides.contains(side)
        }

        // A newer commit supersedes any in-flight older one, even when it changes nothing.
        extractGeneration += 1
        let generation = extractGeneration
        let unchanged = previous.count == regions.count && toExtract.isEmpty
            && regions.allSatisfy { r in
                previousByID[r.id].map { $0.side == r.side && $0.rect == r.rect } ?? false
            }
        if unchanged { return }

        activeExtracts += 1
        message = nil
        Task.detached(priority: .userInitiated) {
            var views: [ViewSide: Data] = [:]
            if !toExtract.isEmpty {
                guard let cg = SheetSplitter.loadCGImage(url) else {
                    await MainActor.run {
                        activeExtracts -= 1
                        if generation == extractGeneration { message = "Couldn't read the sheet image." }
                    }
                    return
                }
                views = SheetSplitter.extract(url: url, image: cg, regions: toExtract)
            }
            let extracted = views
            await MainActor.run {
                activeExtracts -= 1
                guard generation == extractGeneration else { return }
                store.applySheetSplit(grid: grid, regions: regions, views: extracted, unchangedSides: keptSides, for: id)
                let assigned = regions.filter { $0.side != nil }
                message = assigned.count > extracted.count + keptSides.count
                    ? "Some cells had no object after background removal: adjust their crop." : nil
            }
        }
    }
}

/// The sheet image with editable crop rectangles (drag to move, corner handle to resize).
private struct SheetCanvas: View {
    let url: URL
    @Binding var regions: [SheetRegion]
    let locked: Bool
    let onReplace: () -> Void
    let onCommit: ([SheetRegion]) -> Void
    @State private var size: CGSize?
    @State private var loadFailed = false
    @State private var dragStart: DragStart?

    private struct DragStart {
        let id: Int
        let rect: CGRect
        let location: CGPoint      // identifies the drag, so a cancelled one is never reused
    }

    private static let minSide: CGFloat = 24

    var body: some View {
        Group {
            if let size {
                GeometryReader { geo in
                    canvas(imageSize: size, container: geo.size)
                }
            } else if loadFailed {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title3).foregroundStyle(.orange)
                    Text("Couldn't read the sheet image")
                        .font(.callout)
                    Button("Replace…", action: onReplace)
                        .disabled(locked)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url.path) {
            size = nil
            loadFailed = false
            let loaded = await Task.detached(priority: .userInitiated) {
                SheetCanvas.orientedPixelSize(url)
            }.value
            guard !Task.isCancelled else { return }
            if let loaded {
                size = CGSize(width: max(loaded.width, 1), height: max(loaded.height, 1))
            } else {
                loadFailed = true
            }
        }
    }

    /// Pixel size in the upright (EXIF-oriented) space SheetSplitter/BackgroundRemover load into,
    /// read from image properties without decoding the pixels.
    nonisolated private static func orientedPixelSize(_ url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    private func canvas(imageSize img: CGSize, container: CGSize) -> some View {
        let scale = min(container.width / img.width, container.height / img.height)
        let origin = CGPoint(x: (container.width - img.width * scale) / 2,
                             y: (container.height - img.height * scale) / 2)
        return ZStack(alignment: .topLeading) {
            FileImage(url: url)
                .frame(width: img.width * scale, height: img.height * scale)
                .offset(x: origin.x, y: origin.y)
            ForEach(regions) { r in
                regionView(r, scale: scale, origin: origin, imageSize: img)
            }
        }
        .coordinateSpace(name: Self.canvasSpace)
    }

    /// Drags are measured here, not in the dragged box (which moves with the drag and would
    /// feed its own offset back into the translation, making the box jitter).
    private static let canvasSpace = "sheetCanvas"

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
                .accessibilityLabel("Resize \(r.side?.label ?? "unassigned") crop")
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .offset(x: rect.minX, y: rect.minY)
        .allowsHitTesting(!locked)
    }

    private func drag(_ id: Int, scale: CGFloat, imageSize: CGSize, resize: Bool) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.canvasSpace))
            .onChanged { g in
                guard let i = regions.firstIndex(where: { $0.id == id }) else { return }
                if dragStart?.id != id || dragStart?.location != g.startLocation {
                    dragStart = DragStart(id: id, rect: regions[i].rect, location: g.startLocation)
                }
                guard let start = dragStart else { return }
                let dx = g.translation.width / scale, dy = g.translation.height / scale
                var r = start.rect
                if resize {
                    // Clamp the origin first, then the size, so the box never leaves the image.
                    r.origin.x = max(0, min(r.origin.x, max(0, imageSize.width - Self.minSide)))
                    r.origin.y = max(0, min(r.origin.y, max(0, imageSize.height - Self.minSide)))
                    r.size.width = max(Self.minSide,
                                       min(imageSize.width - r.origin.x, start.rect.width + dx))
                    r.size.height = max(Self.minSide,
                                        min(imageSize.height - r.origin.y, start.rect.height + dy))
                } else {
                    r.size.width = min(max(r.size.width, Self.minSide), imageSize.width)
                    r.size.height = min(max(r.size.height, Self.minSide), imageSize.height)
                    r.origin.x = max(0, min(imageSize.width - r.size.width, start.rect.minX + dx))
                    r.origin.y = max(0, min(imageSize.height - r.size.height, start.rect.minY + dy))
                }
                var snapped = r.integral
                snapped.origin.x = max(0, min(snapped.origin.x, imageSize.width - Self.minSide))
                snapped.origin.y = max(0, min(snapped.origin.y, imageSize.height - Self.minSide))
                snapped.size.width = max(Self.minSide, min(snapped.width, imageSize.width - snapped.origin.x))
                snapped.size.height = max(Self.minSide, min(snapped.height, imageSize.height - snapped.origin.y))
                regions[i].rect = snapped
            }
            .onEnded { _ in
                dragStart = nil
                onCommit(regions)
            }
    }
}
