import SwiftUI

/*
 Gates the real UI behind server discovery.

 While the ServerBrowser is searching or connecting it shows a status screen;
 when it gives up it shows a failure screen with a reason, a "Search Again"
 button, and a manual address entry, instead of the empty lists the app used to
 show. Once connected it hands the live Client to `content`. A browser that falls
 back to offline mode instead shows the reason and those controls above it.
 */
public struct ServerConnectionView<Content: View>: View {
    @ObservedObject private var browser: ServerBrowser
    private let content: (Client) -> Content

    public init(_ browser: ServerBrowser, @ViewBuilder content: @escaping (Client) -> Content) {
        self.browser = browser
        self.content = content
    }

    public var body: some View {
        switch browser.state {
        case .searching:
            ServerStatusView.searching(browser)
        case .connecting:
            ServerStatusView.connecting(browser)
        case .needsPairing(let pairing):
            VStack {
                PairingEntryView(pairing)
                if browser.allowsOfflineMode {
                    Button("Offline Mode") { browser.goOffline() }
                        .buttonStyle(.bordered)
                        .tint(DJTheme.neonViolet)
                        .padding(.bottom)
                }
            }
        case .failed(let reason):
            ServerStatusView.failed(reason, browser)
        case .connected(let client):
            VStack(spacing: 0) {
                // offline because the search failed: say why, and offer a way out
                if let reason = browser.searchFailure {
                    SearchFailureNotice(reason: reason, browser: browser)
                        .transition(StatusFade())
                }
                content(client)
            }
            .searchFailureMotion(browser.searchFailure)
        }
    }
}

/*
 The body of a scan screen presented over an already running (offline) client:
 search progress, the code entry screen when the server found needs pairing, or
 the failure reason with "Search Again" and manual address entry.
 */
public struct ServerScanContent: View {
    @ObservedObject private var browser: ServerBrowser

    public init(_ browser: ServerBrowser) { self.browser = browser }

    public var body: some View {
        switch browser.scanScreen {
        case .searching:
            ServerStatusView.searching(browser, showsOfflineButton: false)
        case .connecting, .connected:
            ServerStatusView.connecting(browser, showsOfflineButton: false)
        case .needsPairing(let pairing):
            PairingEntryView(pairing)
        case .failed(let reason):
            ServerStatusView.failed(reason, browser)
        }
    }
}

public extension View {
    // for the view holding a search failure's notice and what is below it
    func searchFailureMotion(_ reason: String?) -> some View {
        modifier(StatusAnimation(current: searchFailureKey(reason)))
    }
}

// whether there is a notice; a different reason changes its text in place
func searchFailureKey(_ reason: String?) -> StatusMotion<Bool> {
    StatusMotion(shown: reason != nil)
}

// A compact card above the offline UI after a failed search.
struct SearchFailureNotice: View {
    let reason: String
    @ObservedObject var browser: ServerBrowser

    var body: some View {
        VStack(spacing: 8) {
            Text(reason)
                .font(.footnote)
                .foregroundStyle(DJTheme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Search Again") { browser.searchAgain() }
                Button("Dismiss") { browser.dismissSearchFailure() }
            }
            ManualAddressEntry(browser: browser)
        }
        .frame(maxWidth: .infinity)
        .djCard()
        .padding([.horizontal, .top], 10)
    }
}

struct ServerStatusView: View {
    let glyph: String
    let title: String
    let message: String
    let isBusy: Bool
    var showsOfflineButton = true
    @ObservedObject var browser: ServerBrowser

    static func searching(_ browser: ServerBrowser, showsOfflineButton: Bool = true) -> ServerStatusView {
        ServerStatusView(glyph: "📡",
                         title: "Looking for DJukebox…",
                         message: "Searching your WiFi network for a DJukebox server.",
                         isBusy: true,
                         showsOfflineButton: showsOfflineButton,
                         browser: browser)
    }

    static func connecting(_ browser: ServerBrowser, showsOfflineButton: Bool = true) -> ServerStatusView {
        ServerStatusView(glyph: "📡",
                         title: "Connecting…",
                         message: "Found a DJukebox server, connecting to it.",
                         isBusy: true,
                         showsOfflineButton: showsOfflineButton,
                         browser: browser)
    }

    static func failed(_ reason: String, _ browser: ServerBrowser) -> ServerStatusView {
        ServerStatusView(glyph: "⚠️",
                         title: "No DJukebox server found",
                         message: reason,
                         isBusy: false,
                         browser: browser)
    }

    var body: some View {
        VStack {
            Spacer()

            VStack(spacing: 16) {
                Text(glyph)
                    .font(.system(size: 52))

                Text(title)
                    .font(.title)
                    .bold()
                    .foregroundStyle(DJTheme.textPrimary)

                Text(message)
                    .font(.body)
                    .foregroundStyle(DJTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 420)

                if isBusy {
                    busyIndicator

                    // let the user stop waiting and go offline when they know
                    // there's no server around (iOS only)
                    if showsOfflineButton, browser.allowsOfflineMode {
                        Button("Offline Mode") { browser.goOffline() }
                            .buttonStyle(.bordered)
                            .tint(DJTheme.neonViolet)
                            .padding(.top)
                    }
                } else {
                    Button("Search Again") { browser.searchAgain() }
                        .buttonStyle(.borderedProminent)
                        .tint(DJTheme.neonViolet)

                    ManualAddressEntry(browser: browser)
                }
            }
            .padding(28)
            .frame(maxWidth: 460)
            .djCard(padding: 4)

            Spacer()

            // the mac windows already show this in their header bar
            #if os(iOS)
            VersionLabel()
            #endif
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var busyIndicator: some View {
        ProgressView()
    }
}

// "Enter address manually": a toggle revealing a host field and Connect.
struct ManualAddressEntry: View {
    @ObservedObject var browser: ServerBrowser

    @State private var manualAddress: String = ""
    @State private var showManualEntry: Bool = false

    var body: some View {
        VStack(spacing: 8) {
            Button(showManualEntry ? "Hide manual entry" : "Enter address manually") {
                showManualEntry.toggle()
            }
            .font(.footnote)

            if showManualEntry {
                HStack {
                    TextField("e.g. 192.168.1.10 or 192.168.1.10:8080", text: $manualAddress)
                        .textFieldStyle(.plain)
                        .djField()
                    Button("Connect", action: connectManually)
                        .buttonStyle(.borderedProminent)
                        .tint(DJTheme.neonViolet)
                        .disabled(manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .frame(maxWidth: 420)
            }
        }
    }

    private func connectManually() {
        let trimmed = manualAddress.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        // accept "host", "host:port", or a full "http://..." url
        var host = trimmed
        var port = 8080
        if !trimmed.lowercased().hasPrefix("http"),
           let colon = trimmed.lastIndex(of: ":"),
           let parsedPort = Int(trimmed[trimmed.index(after: colon)...]) {
            host = String(trimmed[..<colon])
            port = parsedPort
        }
        browser.connectManually(toHost: host, port: port)
    }
}
