import SwiftUI

/// A project's own logo when its folder has one; otherwise a letter tile.
/// "Other" (no folder recorded) and the home folder get neutral symbols. Folders macOS guards are only searched
/// when Settings allows it, so the panel never sets off a permission prompt on its own.
struct ProjectIcon: View {
    let project: ProjectSpend
    var size: CGFloat = 14

    @Environment(\.appSettings) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var readProtected: Bool { settings?.readProtectedFolders == true }
    private var slot: ProjectIconStore.Slot? {
        project.path.isEmpty ? nil : ProjectIconStore.shared.slot(for: project.path)
    }

    var body: some View {
        content
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            .task(id: "\(project.path)|\(readProtected)") {
                guard !project.path.isEmpty, project.path != URL.homeDirectory.path else { return }
                ProjectIconStore.shared.load(project.path, readProtected: readProtected, reduceMotion: reduceMotion)
            }
    }

    @ViewBuilder private var content: some View {
        if project.path.isEmpty {
            symbol("ellipsis")
        } else if project.path == URL.homeDirectory.path {
            symbol("house.fill")
        } else if let image = slot?.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .clipShape(.rect(cornerRadius: size * 0.25, style: .continuous))
                .transition(.opacity)
        } else {
            let letter = project.name.split(separator: "/").last?.first.map { String($0).uppercased() } ?? "?"
            RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                .fill(Self.tint(for: project.path).gradient)
                .overlay {
                    Text(letter)
                        .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
        }
    }

    private func symbol(_ name: String) -> some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            .fill(.quaternary)
            .overlay {
                Image(systemName: name)
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
    }

    /// Stable across launches (unlike `hashValue`), so a project keeps its color.
    private static func tint(for path: String) -> Color {
        let hash = path.unicodeScalars.reduce(UInt32(2_166_136_261)) { ($0 ^ $1.value) &* 16_777_619 }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.5, brightness: 0.72)
    }
}

extension EnvironmentValues {
    /// The spend rows read and offer to turn on `readProtectedFolders`.
    @Entry var appSettings: AppSettings? = nil
}

/// Logos found so far, kept for the app's lifetime; each folder is searched once, off the main actor.
/// Per-path observable slots ensure one finished icon only invalidates its own `ProjectIcon` view.
final class ProjectIconStore {
    static let shared = ProjectIconStore()

    @Observable final class Slot {
        var image: CGImage?
    }

    private var slots: [String: Slot] = [:]
    /// Highest `readProtected` level already searched per project path, so enabling protected folders re-checks.
    private var requested: [String: Bool] = [:]

    func slot(for path: String) -> Slot {
        if let existing = slots[path] { return existing }
        let created = Slot()
        slots[path] = created
        return created
    }

    func load(_ path: String, readProtected: Bool, reduceMotion: Bool = false) {
        guard !path.isEmpty else { return }
        if let previous = requested[path], previous || !readProtected { return }
        requested[path] = readProtected
        let targetSlot = slot(for: path)
        Task {
            let image = await Task.detached(priority: .utility) {
                ProjectIcons.image(forProject: path, readProtected: readProtected)
            }.value
            guard let image else { return }
            if reduceMotion {
                targetSlot.image = image
            } else {
                withAnimation(.easeOut(duration: 0.2)) { targetSlot.image = image }
            }
        }
    }
}
