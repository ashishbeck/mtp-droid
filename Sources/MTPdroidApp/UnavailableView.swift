import AppKit
import MTPKit
import SwiftUI

/// What the window shows instead of files when the phone can't be used: what's wrong in one line, then how to fix it.
/// The app keeps trying every 2 s, so each screen ends with a spinner instead of a button to try again.
struct UnavailableView: View {
    let problem: any Error

    var body: some View {
        switch (problem as? MTPError)?.reason {
        case .noPhone?:
            Notice(title: Text("Connect your Android phone")) {
                Symbol(name: "smartphone")
            } content: {
                VStack(alignment: .leading, spacing: 14) {
                    Step(number: 1, text: "Plug it into this Mac with a USB cable")
                    Step(number: 2, text: "Unlock it")
                    Step(number: 3, text: "Choose **File transfer** in its **USB** notification")
                }
                Waiting(label: "Looking for your phone…")
            }
        case .noStorage?:
            // A locked phone and one set to Charging only look the same over USB, so this asks for both.
            Notice(title: Text("Your phone isn't sharing its files")) {
                Symbol(name: "smartphone")
            } content: {
                VStack(alignment: .leading, spacing: 14) {
                    Step(number: 1, text: "Unlock it")
                    Step(number: 2, text: "Choose **File transfer** in its **USB** notification")
                }
                Waiting(label: "Waiting for your phone…")
            }
        case .heldBy(let apps)?:
            HeldBy(apps: apps)
        case .heldByCameraService(let pid)?:
            Notice(title: Text("macOS is still holding your phone"),
                   message: "Image Capture, Photos or Preview used it a moment ago. macOS lets go of it within about a minute, or right away with Release Now.") {
                Symbol(name: "hourglass")
            } content: {
                Button("Release Now") { releaseCameraService(pid: pid) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                Waiting(label: "Waiting for macOS…")
            }
        case nil:
            Notice(title: Text("Can't open your phone"), message: firstLine(BrowserModel.message(problem))) {
                Symbol(name: "exclamationmark.triangle")
            } content: {
                Waiting(label: "Trying again…")
            }
        }
    }

    // The rest of an error's text is the connection hint, which the other screens show as steps.
    private func firstLine(_ text: String) -> String { String(text.prefix { $0 != "\n" }) }
}

/// Another app has the phone: its icon, its name in bold, and a button to quit it.
private struct HeldBy: View {
    let apps: [HoldingApp]

    var body: some View {
        let quittable = apps.filter { $0.path != nil }
        if apps.isEmpty {
            Notice(title: Text("Another app is using your phone"),
                   message: "Quit apps that talk to phones or cameras, such as Android File Transfer, OpenMTP or Image Capture.") {
                Symbol(name: "smartphone")
            } content: {
                Waiting(label: "Waiting for your phone…")
            }
        } else {
            Notice(title: Text("\(Text(boldNames)) \(apps.count == 1 ? "is" : "are") using your phone"),
                   message: "Only one app can use the phone at a time. MTPdroid connects as soon as \(apps.count == 1 ? "it quits" : "they quit").") {
                HStack(spacing: 16) {
                    ForEach(apps, id: \.self) { app in
                        Group {
                            if let path = app.path {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable()
                            } else {
                                Image(systemName: "terminal").resizable().scaledToFit().padding(12).foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 80, height: 80)
                        .accessibilityLabel(app.name)
                    }
                }
            } content: {
                if !quittable.isEmpty {
                    Button("Quit \(ListFormatter.localizedString(byJoining: quittable.map(\.name)))") { quit(quittable) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
        }
    }

    /// "Image Capture and Preview", with the names in bold and the "and" not.
    private var boldNames: AttributedString {
        var text = AttributedString(ListFormatter.localizedString(byJoining: apps.map(\.name)))
        for app in apps {
            if let range = text.range(of: app.name) { text[range].inlinePresentationIntent = .stronglyEmphasized }
        }
        return text
    }

    /// Asks each app to quit, as its Quit menu item would, so it can still ask to save documents.
    private func quit(_ apps: [HoldingApp]) {
        let bundles = apps.compactMap(\.path)
        for running in NSWorkspace.shared.runningApplications {
            // Apps inside the bundle too: Android File Transfer's agent holds the phone, not the app itself.
            guard let path = running.bundleURL?.path, bundles.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
            running.terminate()
        }
    }
}

/// The layout every screen shares: a picture, a title, a line of explanation, then what to do.
private struct Notice<Hero: View, Content: View>: View {
    let title: Text
    var message: String?
    @ViewBuilder let hero: Hero
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 24) {
            hero.frame(height: 80)
            VStack(spacing: 8) {
                title.font(.title2)
                if let message { Text(message).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.center)
            content
        }
        .frame(maxWidth: 420)
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Symbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 56, weight: .light))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

private struct Step: View {
    let number: Int
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(.quaternary, in: Circle())
            Text(text)
        }
    }
}

/// The app checks for the phone every 2 s; this says so, so nobody hunts for a retry button.
private struct Waiting: View {
    let label: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}
