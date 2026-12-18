import SwiftUI
import UniformTypeIdentifiers

enum DroppedImage {
    case url(URL)
    case image(NSImage)
}

/// Reads every item of a drop, keeping the drop order and skipping anything that is not an image.
enum DropLoader {
    static let types: [UTType] = [.fileURL, .image]

    static func load(_ providers: [NSItemProvider], completion: @escaping ([DroppedImage]) -> Void) {
        var slots = [DroppedImage?](repeating: nil, count: providers.count)
        let lock = NSLock()
        let group = DispatchGroup()
        for (i, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, _ in
                    var url: URL?
                    if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                    else if let u = item as? URL { url = u }
                    if let url, isImageFile(url) { lock.withLock { slots[i] = .url(url) } }
                    group.leave()
                }
            } else if provider.canLoadObject(ofClass: NSImage.self) {
                group.enter()
                _ = provider.loadObject(ofClass: NSImage.self) { object, _ in
                    if let image = object as? NSImage { lock.withLock { slots[i] = .image(image) } }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { completion(slots.compactMap { $0 }) }
    }

    static func isImageFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }
}

/// Minimal image input: a clean preview when set, a subtle dashed target when empty.
struct ImageDropView: View {
    let imageURL: URL?
    var reloadKey: Int = 0
    let onDrop: (DroppedImage) -> Void
    /// Shows a "Try Example" button in the empty state when set.
    var onTryExample: (() -> Void)? = nil
    /// While a run uses the image it can't be replaced (button hidden, drops refused).
    var locked = false

    @State private var targeted = false
    @State private var showImporter = false
    @State private var loaded: NSImage?

    /// Re-loads only when the file path or its version changes — not on every render.
    private var cacheKey: String { "\(imageURL?.path ?? "none")#\(reloadKey)" }

    var body: some View {
        ZStack {
            if let image = loaded {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(24)
                if !locked {
                    replaceButton
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 18)
                }
            } else if imageURL == nil {
                VStack(spacing: 16) {
                    Image(systemName: "photo")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("Drag an image, or")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button { showImporter = true } label: {
                        Label("Choose Image…", systemImage: "photo.badge.plus")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    if let onTryExample {
                        TryExampleButton(action: onTryExample)
                    }
                }
            }
        }
        .task(id: cacheKey) {
            loaded = imageURL.flatMap { url in
                (try? Data(contentsOf: url)).flatMap(NSImage.init(data:))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                onDrop(.url(url))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    targeted ? Color.accentColor
                             : (imageURL == nil ? Color.secondary.opacity(0.22) : Color.clear),
                    style: StrokeStyle(lineWidth: targeted ? 2 : 1.5,
                                       dash: (imageURL == nil && !targeted) ? [6] : [])
                )
                .padding(18)
                .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.15), value: targeted)
        .onDrop(of: DropLoader.types, isTargeted: $targeted) { providers in
            guard !locked else { return false }
            return handleDrop(providers)
        }
    }

    /// Swap the image for another: opens the picker (dropping a new image works too).
    private var replaceButton: some View {
        Button { showImporter = true } label: {
            Label("Replace Image…", systemImage: "arrow.triangle.2.circlepath")
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.10)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .help("Choose another image, or drop one here")
    }

    /// One image here: the first image of the drop is used, the rest are skipped.
    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        DropLoader.load(providers) { images in
            if let first = images.first { onDrop(first) }
        }
        return true
    }
}

/// Secondary empty-state action that fills the input with the bundled sample images.
struct TryExampleButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Try Example", systemImage: "sparkles")
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Load sample images to see how it works")
    }
}
