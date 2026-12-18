import SwiftUI

/// Pinned to the bottom of the main window while a model downloads or verifies: what is
/// downloading, how far along, and an X to cancel (stops and discards the partial files).
struct DownloadBar: View {
    @Environment(AppRuntime.self) private var runtime

    var body: some View {
        if let model = activeModel {
            let state = runtime.state.installState(model)
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title(model, state)).font(.callout.weight(.medium))
                        Text(detail(state)).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        if let fraction = fraction(state) {
                            Text("\(Int(fraction * 100))%")
                                .font(.callout.weight(.semibold).monospacedDigit())
                        }
                    }
                    .lineLimit(1)
                    if let fraction = fraction(state) {
                        ProgressView(value: fraction).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                Button {
                    runtime.cancelInstall(model)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(.quaternary, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isVerifying(state))
                .help("Cancel download and discard the partial files")
                .accessibilityLabel("Cancel download")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.10)))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
            .padding(14)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The download in progress, else the one being verified.
    private var activeModel: ModelID? {
        if let m = runtime.state.activeInstall { return m }
        return ModelID.allCases.first {
            if case .verifying = runtime.state.installState($0) { return true }
            return false
        }
    }

    private func title(_ model: ModelID, _ state: ModelInstallState) -> String {
        let name = ModelCatalog.model(model).displayName
        return isVerifying(state) ? "Verifying \(name)" : "Downloading \(name)"
    }

    private func detail(_ state: ModelInstallState) -> String {
        var parts: [String] = []
        if case .downloading(let p) = state {
            if p.fileCount > 1 { parts.append("file \(p.fileIndex) of \(p.fileCount)") }
            if p.totalExpected > 0 {
                parts.append("\(OnboardingView.gb(p.totalBytes)) of \(OnboardingView.gb(p.totalExpected))")
            }
        }
        let queued = runtime.state.installQueue.count
        if queued > 0 { parts.append("\(queued) more queued") }
        return parts.joined(separator: " · ")
    }

    private func fraction(_ state: ModelInstallState) -> Double? {
        if case .downloading(let p) = state { return p.fraction }
        return nil
    }

    private func isVerifying(_ state: ModelInstallState) -> Bool {
        if case .verifying = state { return true }
        return false
    }
}
