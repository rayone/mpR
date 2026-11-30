import SwiftUI

/// The About window (mpR ▸ About mpR). It replaces the system About panel, which ignores the app's palette, so every window
/// the listener opens is TokyoNight, Night or Day by the system appearance.
struct AboutView: View {
    /// What the bundle says about itself. Passed in so a test can show known values.
    struct Facts: Equatable {
        var version: String
        var build: String
        var revision: String

        static var bundle: Facts {
            let info = Bundle.main.infoDictionary ?? [:]
            return Facts(version: info["CFBundleShortVersionString"] as? String ?? "development",
                         build: info["CFBundleVersion"] as? String ?? "-", revision: info["SCMRevision"] as? String ?? "-")
        }
    }

    var facts = Facts.bundle
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
            VStack(spacing: 4) {
                Text("mpR").font(.system(size: 22, weight: .semibold))
                Text("Version \(facts.version) (build \(facts.build))").font(.system(size: 12)).foregroundStyle(p.secondary)
                Text("Revision \(facts.revision)").font(.system(size: 11)).foregroundStyle(p.muted)
            }
            Rectangle().fill(p.hairline.opacity(0.55)).frame(width: 220, height: 1)
            Text("An automatic DJ for the music on this Mac. A research project: it is not sold and not supported as a service.")
                .font(.system(size: 12)).foregroundStyle(p.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text("MIT licence. Third-party models and packages keep their own terms, listed in THIRD_PARTY_NOTICES.md inside the app bundle.")
                .font(.system(size: 11)).foregroundStyle(p.muted).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .padding(28).frame(width: 360).background(p.canvas).foregroundStyle(p.foreground)
    }
}
