import SwiftUI
import ScreenCaptureKit
import AppKit

/// A still of what a capture source currently looks like, plus the owning app's icon.
///
/// A source list of "Display 1 · 3456×2234" and "Chrome · Untitled" asks the reader to
/// remember which window is which. A picture answers it. Recordly shows the same thing on
/// its source picker; here the frames come from ScreenCaptureKit rather than Electron's
/// desktopCapturer.
struct SourcePreview: Equatable {
    var image: NSImage?
    var appIcon: NSImage?
}

@MainActor
final class SourceThumbnails: ObservableObject {
    /// Keyed by the source's identifier, so a re-render doesn't re-capture.
    @Published private(set) var previews: [String: SourcePreview] = [:]

    private var inflight: Set<String> = []

    static func key(display: SCDisplay) -> String { "display-\(display.displayID)" }
    static func key(window: SCWindow) -> String { "window-\(window.windowID)" }

    func preview(forKey key: String) -> SourcePreview? { previews[key] }

    /// Captures a small still of each display. Fails quietly — a missing thumbnail should
    /// degrade to the text label, never block the picker.
    func load(displays: [SCDisplay]) {
        for display in displays {
            let key = Self.key(display: display)
            guard !inflight.contains(key) else { continue }
            inflight.insert(key)
            Task { [weak self] in
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let image = await Self.capture(filter: filter,
                                               width: display.width, height: display.height)
                await MainActor.run {
                    self?.previews[key] = SourcePreview(image: image, appIcon: nil)
                    self?.inflight.remove(key)
                }
            }
        }
    }

    func load(windows: [SCWindow]) {
        for window in windows {
            let key = Self.key(window: window)
            guard !inflight.contains(key) else { continue }
            inflight.insert(key)
            let icon = window.owningApplication.flatMap { app in
                NSRunningApplication(processIdentifier: pid_t(app.processID))?.icon
            }
            Task { [weak self] in
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let image = await Self.capture(filter: filter,
                                               width: Int(window.frame.width),
                                               height: Int(window.frame.height))
                await MainActor.run {
                    self?.previews[key] = SourcePreview(image: image, appIcon: icon)
                    self?.inflight.remove(key)
                }
            }
        }
    }

    /// One screenshot through SCScreenshotManager, scaled down to thumbnail size.
    private static func capture(filter: SCContentFilter, width: Int, height: Int) async -> NSImage? {
        guard width > 0, height > 0 else { return nil }
        let config = SCStreamConfiguration()
        // Cap the long edge; a full-resolution grab per source would be wasteful for a
        // picture that is drawn ~160pt wide.
        let scale = min(1.0, 480.0 / Double(max(width, height)))
        config.width = max(2, Int(Double(width) * scale))
        config.height = max(2, Int(Double(height) * scale))
        config.showsCursor = false
        config.captureResolution = .nominal
        guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                   configuration: config) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func clear() {
        previews.removeAll()
        inflight.removeAll()
    }
}

/// A selectable source tile: the live thumbnail, the app icon, and the label.
struct SourceTile: View {
    let title: String
    let subtitle: String
    let preview: SourcePreview?
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                    if let image = preview?.image {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: Radius.control - 1,
                                                        style: .continuous))
                    } else {
                        // Loading, or a source that refused to be captured.
                        Image(systemName: "rectangle.dashed")
                            .font(.system(size: 16))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 74)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .strokeBorder(isSelected ? Palette.accent : Color.primary.opacity(0.12),
                                      lineWidth: isSelected ? 2 : 1))
                .overlay(alignment: .bottomTrailing) {
                    if let icon = preview?.appIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 20, height: 20)
                            .padding(4)
                    }
                }

                HStack(spacing: 4) {
                    Text(title)
                        .controlLabelType()
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                Text(subtitle)
                    .microType(.regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(5)
            .background(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.05 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.98))
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .accessibilityLabel("\(title). \(subtitle)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
