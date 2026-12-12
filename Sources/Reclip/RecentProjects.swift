import SwiftUI
import AppKit

/// The clips this Mac has edited, most recent first.
///
/// Recordly has a project browser; the native equivalent of "where was I?" is a recents
/// list on the launch screen. Entries that no longer exist on disk are dropped on read
/// rather than offered and then failing to open.
@MainActor
final class RecentProjects: ObservableObject {
    private static let key = "reclip.recentProjects"
    private static let limit = 8

    @Published private(set) var urls: [URL] = []

    init() { reload() }

    func reload() {
        let paths = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        urls = paths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Records a clip as most-recently-opened, de-duplicated and capped.
    func remember(_ url: URL) {
        var paths = (UserDefaults.standard.stringArray(forKey: Self.key) ?? [])
            .filter { $0 != url.path }
        paths.insert(url.path, at: 0)
        paths = Array(paths.prefix(Self.limit))
        UserDefaults.standard.set(paths, forKey: Self.key)
        reload()
    }

    func forget(_ url: URL) {
        let paths = (UserDefaults.standard.stringArray(forKey: Self.key) ?? [])
            .filter { $0 != url.path }
        UserDefaults.standard.set(paths, forKey: Self.key)
        reload()
    }

    func clear() {
        UserDefaults.standard.removeObject(forKey: Self.key)
        reload()
    }

    /// True when a saved `.reclip` sits beside the clip, so the row can say so.
    func hasProject(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: ReclipProject.projectURL(for: url).path)
    }
}

/// The recents list on the launch screen.
struct RecentProjectsCard: View {
    @ObservedObject var recents: RecentProjects
    var disabled: Bool

    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(alignment: .firstTextBaseline) {
                SectionHeader(title: "Recent")
                Spacer(minLength: Space.s)
                Button(L("Clear")) { recents.clear() }
                    .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
            }

            VStack(spacing: Space.xs) {
                ForEach(recents.urls, id: \.path) { url in
                    RecentRow(url: url,
                              hasProject: recents.hasProject(url),
                              forget: { recents.forget(url) })
                        .transition(.row(reduce))
                }
            }
        }
        .card(padding: Space.m)
        .disabled(disabled)
        .animation(Motion.move(reduce), value: recents.urls)
    }
}

/// One entry in the recents list.
///
/// It is a row-shaped button, so it answers to the pointer the way every other
/// row in the app does: a highlight the moment the pointer is over it, and the
/// press scale underneath. Without the hover the list read as a static receipt
/// rather than a set of things you can open.
private struct RecentRow: View {
    let url: URL
    let hasProject: Bool
    let forget: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: Space.s) {
            Button {
                EditorWindow.show(for: url)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: hasProject ? "doc.badge.gearshape" : "film")
                        .font(.system(size: 11))
                        .foregroundStyle(hasProject ? Palette.accent : .secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.lastPathComponent)
                            .controlLabelType()
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(url.deletingLastPathComponent().lastPathComponent)
                            .microType(.regular)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle(scale: 0.99))
            .help(url.path)

            Button(action: forget) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
            .accessibilityLabel(L("Remove %@ from recents", url.lastPathComponent))
        }
        .padding(.vertical, 3)
        .padding(.horizontal, Space.s)
        .background(Color.primary.opacity(hovering ? 0.075 : 0.04),
                    in: RoundedRectangle(cornerRadius: Radius.inset, style: .continuous))
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
    }
}
