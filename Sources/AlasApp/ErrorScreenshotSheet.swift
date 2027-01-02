import SwiftUI
import AppKit

/// Context for the inline failure-screenshot preview opened from a clicked
/// `log/error/<ts>` path in the Log Terminal.
struct ErrorScreenshotPreview: Identifiable {
    let id = UUID()
    let directory: URL
    let images: [URL]
}

struct ErrorScreenshotSheet: View {
    let preview: ErrorScreenshotPreview
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0

    private var currentImage: URL? {
        guard preview.images.indices.contains(index) else { return nil }
        return preview.images[index]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Screenshot preview")
                    .font(.headline)
                if let url = currentImage {
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.black)
                if let url = currentImage, let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .padding(8)
                        .accessibilityLabel(Text("Screenshot"))
                } else {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 8) {
                if preview.images.count > 1 {
                    Button {
                        index = max(0, index - 1)
                    } label: {
                        Label("Previous screenshot", systemImage: "chevron.left")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(index <= 0)

                    Button {
                        index = min(preview.images.count - 1, index + 1)
                    } label: {
                        Label("Next screenshot", systemImage: "chevron.right")
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .disabled(index >= preview.images.count - 1)

                    Text(verbatim: "\(index + 1) / \(preview.images.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    if let url = currentImage {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .disabled(currentImage == nil)
                Button("Close") {
                    dismiss()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 720, minHeight: 540)
        .background(AlasBackdropView(isFloatingSurface: true))
    }
}
