import AppKit
import ImageIO
import SwiftUI
import WebKit

/// The body of a Screen tab: the desktop of the machine the tab was opened beside,
/// drawn by noVNC (`NoVNC/README.md`) in a web view.
///
/// It opens watching. Clicks and keys reach the machine only after Take Control,
/// so an agent working on the screen is never fought for the mouse by accident.
struct ScreenTabView: View {
    @EnvironmentObject var store: TermioStore
    let session: Session
    let isVisible: Bool
    @StateObject private var model = ScreenTabModel()

    private var device: KnownDevice {
        store.checkout(forSession: session.id)?.device ?? .thisMac
    }

    private var showsHeader: Bool {
        if case .failed = model.phase { return false }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader {
                header
            }
            ZStack {
                ScreenWebView(model: model)
                    .opacity(model.phase == .connected ? 1 : 0)
                    .allowsHitTesting(model.phase == .connected)
                overlay
            }
            if model.notice != nil || model.lastCapture != nil {
                footer
            }
        }
        .task(id: device) { model.start(on: device) }
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text(device.name)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
            if let status = statusLabel {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 8)
            if model.phase == .connected {
                TreeHeaderButton(huge: .camera, help: localized("Save Screenshot to Desktop")) {
                    model.saveScreenshot(named: device.name)
                }
                TreeHeaderButton(
                    symbol: "cursorarrow.click",
                    help: model.viewOnly ? localized("Take Control") : localized("Release Control"),
                    isOn: !model.viewOnly
                ) {
                    model.setViewOnly(!model.viewOnly)
                }
            }
        }
        .frame(minHeight: ChromeGlyph.frame.height)
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
    }

    private var statusLabel: String? {
        switch model.phase {
        case .connecting: localized("Connecting…")
        case .connected: model.viewOnly ? localized("Watching") : localized("Controlling")
        case .needsCredentials: localized("Sign in required")
        case .failed: nil
        }
    }

    @ViewBuilder
    private var overlay: some View {
        switch model.phase {
        case .connecting:
            ProgressView().controlSize(.small)
        case .connected:
            EmptyView()
        case .needsCredentials(let types, let error):
            ScreenCredentialsForm(device: device, asksUsername: types.contains("username"), error: error) {
                model.sendCredentials(username: $0, password: $1)
            }
        case .failed(let reason):
            VStack(spacing: 12) {
                VStack(spacing: 0) {
                    HugeIconView(icon: .computer, size: 26, color: .secondary)
                        .padding(.bottom, 9)
                    Text(localized("No Screen"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
                HStack(spacing: 8) {
                    if device.isLocal && !model.everConnected {
                        Button(localized("Open Sharing Settings")) { Self.openSharingSettings() }
                    }
                    Button(localized("Try Again")) { model.start(on: device, force: true) }
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .task(id: notice) {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        if model.notice == notice { model.notice = nil }
                    }
            }
            if let capture = model.lastCapture {
                ScreenCaptureCard(
                    url: capture,
                    onNotice: { model.notice = $0 },
                    dismiss: { model.lastCapture = nil }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private static func openSharingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Asks for the machine's password once; it goes to the server and is not kept.
private struct ScreenCredentialsForm: View {
    let device: KnownDevice
    let asksUsername: Bool
    let error: String?
    let submit: (String, String) -> Void
    @State private var username = NSUserName()
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized("Sign in to \(device.name)"))
                .font(.system(size: 13, weight: .semibold))
            if asksUsername {
                TextField(localized("User Name"), text: $username)
                    .onSubmit { send() }
            }
            SecureField(localized("Password"), text: $password)
                .onSubmit { send() }
            if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(localized("Connect")) { send() }
                    .disabled(password.isEmpty)
            }
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
        .frame(width: 260)
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(InkStyle.stroke))
    }

    private func send() {
        guard !password.isEmpty else { return }
        submit(username, password)
        password = ""
    }
}

/// Small confirmation card matching `SimulatorCaptureCard` for a saved desktop screenshot.
private struct ScreenCaptureCard: View {
    let url: URL
    let onNotice: (String) -> Void
    let dismiss: () -> Void
    @EnvironmentObject private var store: TermioStore
    @State private var thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Button { CapturePreview.shared.show(url) } label: { preview }
                .buttonStyle(.plain)
                .help(localized("Preview"))
            Spacer(minLength: 4)
            TreeHeaderButton(huge: .copy, help: localized("Copy Image")) { copy() }
            TreeHeaderButton(huge: .bubbleChatAdd, help: localized("Add to Chat")) {
                if store.addPathToSelectedSessionPrompt(url) {
                    dismiss()
                } else {
                    onNotice(localized("Select a tab to add this to."))
                }
            }
            TreeHeaderButton(symbol: "trash", help: localized("Move to Trash")) { trash() }
            TreeHeaderButton(huge: .close, help: localized("Close")) { dismiss() }
        }
        .padding(.leading, 6)
        .padding(.trailing, 4)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(InkStyle.stroke))
        .contextMenu {
            Button(localized("Copy Path")) { copyPath() }
            Button(localized("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .task(id: url) {
            if let cgImage = await Self.thumbnailImage(of: url) {
                thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            } else {
                thumbnail = nil
            }
        }
    }

    private var preview: some View {
        HStack(spacing: 8) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 36, height: 22)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            VStack(alignment: .leading, spacing: 1) {
                Text(localized("Screenshot Saved"))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Text(url.lastPathComponent)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .contentShape(Rectangle())
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var items: [NSPasteboardWriting] = [url as NSURL]
        if let image = NSImage(contentsOf: url) { items.insert(image, at: 0) }
        if !pasteboard.writeObjects(items) {
            onNotice(localized("Couldn’t copy the capture."))
            return
        }
        onNotice(localized("Copied"))
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        onNotice(localized("Copied"))
    }

    private func trash() {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            dismiss()
        } catch {
            Log.screen.error("trashing a capture failed: \(error.localizedDescription, privacy: .public)")
            onNotice(error.localizedDescription)
        }
    }

    private static func thumbnailImage(of url: URL) async -> CGImage? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 160,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
    }
}

// MARK: - Model

@MainActor
final class ScreenTabModel: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case connected
        case needsCredentials(types: [String], error: String?)
        case failed(String)
    }

    /// The default VNC port: macOS Screen Sharing, and `x11vnc` on a box.
    static let port: UInt16 = 5900

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var viewOnly = true
    @Published private(set) var everConnected = false
    @Published var lastCapture: URL?
    @Published var notice: String?

    private var device: KnownDevice?
    nonisolated(unsafe) private var bridge: ScreenBridge?
    nonisolated(unsafe) private var startTask: Task<Void, Never>?
    private var connectionGeneration = 0
    private var pageReady = false
    private var bridgeFailure: ScreenBridge.Failure?
    private var failedFromDisconnect = false
    private var lastCredentialTypes: [String] = ["password"]
    private var needsReconnectForCredentials = false
    private var pendingCredentials: (username: String, password: String)?
    private var pendingConnect: (port: UInt16, token: String, generation: Int)?
    private var pendingPageLoad: (port: UInt16, token: String, generation: Int, assets: ScreenPageAssets)?
    private(set) weak var webView: WKWebView?
    private var messages: ScreenMessageProxy?
    private var navigationDelegate: ScreenNavigationDelegate?

    private static var cachedAssetsTask: Task<ScreenPageAssets, Never>?

    deinit {
        startTask?.cancel()
        bridge?.stop()
    }

    func start(on device: KnownDevice, force: Bool = false) {
        guard force || self.device != device else { return }
        self.device = device
        pendingCredentials = nil
        needsReconnectForCredentials = false
        notice = nil
        beginConnection(on: device)
    }

    func setViewOnly(_ viewOnly: Bool) {
        self.viewOnly = viewOnly
        call("termioScreen.setViewOnly(viewOnly)", ["viewOnly": viewOnly])
        if !viewOnly, let webView, ToolTabAnchor.mayTakeFocus(webView) {
            webView.window?.makeFirstResponder(webView)
        }
    }

    func sendCredentials(username: String, password: String) {
        if needsReconnectForCredentials, let device {
            // VNC servers close the TCP connection after an authentication failure, so a
            // retry needs a fresh bridge and RFB handshake carrying the submitted credentials.
            needsReconnectForCredentials = false
            pendingCredentials = (username, password)
            beginConnection(on: device)
            return
        }
        phase = .connecting
        call("termioScreen.sendCredentials(credentials)",
             ["credentials": ["username": username, "password": password]])
    }

    func saveScreenshot(named name: String) {
        guard let webView else { return }
        Task {
            do {
                let result = try await webView.callAsyncJavaScript(
                    "return termioScreen.screenshot()", arguments: [:], in: nil, contentWorld: .page)
                guard let dataURL = result as? String else {
                    notice = localized("Couldn’t save the screenshot.")
                    return
                }
                let savedURL = try await Task.detached(priority: .utility) {
                    try Self.writeScreenshot(dataURL: dataURL, machineName: name)
                }.value
                lastCapture = savedURL
            } catch {
                Log.screen.error("screenshot failed: \(error.localizedDescription, privacy: .public)")
                notice = localized("Couldn’t save the screenshot.")
            }
        }
    }

    func tearDown() {
        connectionGeneration += 1
        startTask?.cancel()
        startTask = nil
        bridge?.stop()
        bridge = nil
        pendingCredentials = nil
        pendingConnect = nil
        pendingPageLoad = nil
        pageReady = false
        lastCapture = nil
        notice = nil
        if let view = webView {
            view.configuration.userContentController.removeScriptMessageHandler(forName: ScreenMessageProxy.name)
            view.navigationDelegate = nil
            view.evaluateJavaScript("window.termioScreen?.disconnect()", completionHandler: nil)
            view.stopLoading()
            view.loadHTMLString("", baseURL: nil)
        }
        webView = nil
        messages = nil
        navigationDelegate = nil
    }

    // MARK: Page

    func makeWebView() -> WKWebView {
        pageReady = false
        pendingConnect = nil
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let proxy = ScreenMessageProxy(model: self)
        messages = proxy
        configuration.userContentController.add(proxy, name: ScreenMessageProxy.name)
        let delegate = ScreenNavigationDelegate()
        navigationDelegate = delegate
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = delegate
        view.setValue(false, forKey: "drawsBackground")
        webView = view
        if let queued = pendingPageLoad {
            pendingPageLoad = nil
            loadPage(port: queued.port, token: queued.token, generation: queued.generation, assets: queued.assets)
        }
        return view
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any],
              let event = message["event"] as? String,
              let generation = message["generation"] as? Int,
              generation == connectionGeneration
        else { return }

        switch event {
        case "ready":
            pageReady = true
            if let pending = pendingConnect, pending.generation == connectionGeneration {
                pendingConnect = nil
                connectPage(port: pending.port, token: pending.token, generation: pending.generation)
            }
        case "connect":
            everConnected = true
            pendingCredentials = nil
            needsReconnectForCredentials = false
            failedFromDisconnect = false
            phase = .connected
        case "credentials":
            let types = message["types"] as? [String] ?? ["password"]
            lastCredentialTypes = types
            if let credentials = pendingCredentials {
                pendingCredentials = nil
                call("termioScreen.sendCredentials(credentials)",
                     ["credentials": ["username": credentials.username, "password": credentials.password]])
            } else {
                phase = .needsCredentials(types: types, error: nil)
            }
        case "securityfailure":
            pendingCredentials = nil
            let reason = (message["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let messageText = reason.isEmpty ? localized("The password wasn’t accepted. Try again.") : reason
            needsReconnectForCredentials = true
            bridge?.stop()
            bridge = nil
            failedFromDisconnect = false
            phase = .needsCredentials(types: lastCredentialTypes, error: messageText)
        case "failure":
            pendingCredentials = nil
            let reason = (message["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            Log.screen.error("screen page failure: \(reason, privacy: .public)")
            failedFromDisconnect = false
            phase = .failed(reason.isEmpty
                            ? localized("Screen Sharing disconnected. Try again once the server is running.")
                            : reason)
        case "disconnect":
            pendingCredentials = nil
            if case .failed = phase { return }
            if case .needsCredentials(_, let error) = phase, error != nil { return }
            failedFromDisconnect = true
            phase = .failed(disconnectReason())
        default:
            break
        }
    }

    // MARK: Connection lifecycle

    private func beginConnection(on device: KnownDevice) {
        startTask?.cancel()
        startTask = nil
        bridge?.stop()
        bridge = nil

        connectionGeneration += 1
        let generation = connectionGeneration
        viewOnly = true
        everConnected = false
        bridgeFailure = nil
        failedFromDisconnect = false
        pendingConnect = nil
        pendingPageLoad = nil
        phase = .connecting

        let target: ScreenBridge.Target = device.alias.map { .box(alias: $0, port: Self.port) }
            ?? .thisMac(port: Self.port)
        let bridge = ScreenBridge(target: target) { [weak self] failure in
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }
                self.recordBridgeFailure(failure)
            }
        }
        self.bridge = bridge
        webView?.evaluateJavaScript("window.termioScreen?.disconnect()", completionHandler: nil)

        startTask = Task { [weak self] in
            async let assetsTask = Self.loadPageAssets()
            do {
                let port = try await bridge.start()
                let assets = await assetsTask
                guard let self, self.bridge === bridge, self.connectionGeneration == generation else {
                    bridge.stop()
                    return
                }
                self.loadPage(port: port, token: bridge.token, generation: generation, assets: assets)
            } catch {
                guard let self, self.bridge === bridge, self.connectionGeneration == generation else {
                    bridge.stop()
                    return
                }
                Log.screen.error("screen bridge did not start: \(error.localizedDescription, privacy: .public)")
                self.failedFromDisconnect = false
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    private func recordBridgeFailure(_ failure: ScreenBridge.Failure) {
        guard bridgeFailure == nil else { return }
        bridgeFailure = failure
        if failedFromDisconnect, case .failed = phase {
            phase = .failed(disconnectReason())
        }
    }

    private func loadPage(port: UInt16, token: String, generation: Int, assets: ScreenPageAssets) {
        guard let webView else {
            pendingPageLoad = (port, token, generation, assets)
            return
        }
        pageReady = false
        pendingConnect = (port, token, generation)
        navigationDelegate?.allowInitialLoad = true
        webView.loadHTMLString(assets.html(port: port, generation: generation), baseURL: nil)
    }

    private func connectPage(port: UInt16, token: String, generation: Int) {
        guard pageReady else {
            pendingConnect = (port, token, generation)
            return
        }
        call("termioScreen.connect(url, token, viewOnly, generation)",
             ["url": "ws://127.0.0.1:\(port)", "token": token, "viewOnly": viewOnly, "generation": generation])
    }

    private func disconnectReason() -> String {
        if everConnected {
            if let detail = bridgeFailure?.conciseMessage {
                return "\(detail)\n\(localized("Try again once the server is running."))"
            }
            return localized("Screen Sharing disconnected. Try again once the server is running.")
        }
        guard let device else {
            return bridgeFailure?.conciseMessage
                ?? localized("Screen Sharing disconnected. Try again once the server is running.")
        }
        if device.isLocal {
            return localized("Couldn’t connect to Screen Sharing on this Mac. Turn on Screen Sharing in System Settings.")
        }
        if let failure = bridgeFailure, failure.kind == .ssh {
            let headline = localized("Couldn’t connect to \(device.name) over SSH. Check your SSH configuration and try again.")
            if let detail = failure.conciseMessage {
                return "\(headline)\n\(detail)"
            }
            return headline
        }
        return localized("Start a VNC server on \(device.name) that listens on port 5900.")
    }

    private func call(_ script: String, _ arguments: [String: Any]) {
        guard let webView else { return }
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
            if case .failure(let error) = result {
                Log.screen.error("screen page call failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func loadPageAssets() async -> ScreenPageAssets {
        if let existing = cachedAssetsTask {
            return await existing.value
        }
        let task = Task.detached(priority: .utility) {
            ScreenPageAssets.loadFromBundle()
        }
        cachedAssetsTask = task
        return await task.value
    }

    private nonisolated static func writeScreenshot(dataURL: String, machineName: String) throws -> URL {
        guard let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              !data.isEmpty
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        let desktop = try FileManager.default.url(
            for: .desktopDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let safeName = sanitizedFileComponent(machineName)
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: ".")
        let base = "Screen \(safeName) \(stamp)"
        for index in 1...999 {
            let fileName = index == 1 ? "\(base).png" : "\(base) \(index).png"
            let candidate = desktop.appendingPathComponent(fileName)
            do {
                try data.write(to: candidate, options: .withoutOverwriting)
                return candidate
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private nonisolated static func sanitizedFileComponent(_ raw: String) -> String {
        var cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "-")
        }
        let trimmed = cleaned.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return trimmed.isEmpty ? "Machine" : trimmed
    }
}

/// Cached JS bundle sources for the Screen tab, loaded once off `@MainActor`.
private struct ScreenPageAssets: Sendable {
    let novnc: String
    let screen: String

    static func loadFromBundle() -> ScreenPageAssets {
        func asset(_ name: String) -> String {
            guard let url = Bundle.termioResources.url(forResource: name, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8)
            else {
                Log.screen.error("screen: \(name, privacy: .public).js is missing from the bundle")
                return ""
            }
            return source
        }
        return ScreenPageAssets(novnc: asset("novnc.min"), screen: asset("screen"))
    }

    /// Assembles the page with a per-connection CSP locked to the bridge's loopback port.
    /// The noVNC bundle and `screen.js` share one module script because the bundle uses
    /// top-level await; `screen.js` sits in a block so its names cannot collide with minified ones.
    func html(port: UInt16, generation: Int) -> String {
        // Not `default-src 'none'`: noVNC stops drawing the framebuffer under it. What
        // matters is that the page runs only its own inline script and reaches only
        // this tab's bridge; navigation away is refused by `ScreenNavigationDelegate`.
        let csp = "script-src 'unsafe-inline'; connect-src ws://127.0.0.1:\(port); "
            + "object-src 'none'; base-uri 'none'; form-action 'none'"
        return """
            <!doctype html>
            <html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(csp)">
            <style>
              html, body { margin: 0; height: 100%; background: transparent; overflow: hidden; }
              #screen { width: 100%; height: 100%; }
            </style>
            </head><body><div id="screen"></div>
            <script>
              window.__termioScreenGeneration = \(generation);
              window.__termioScreenBooted = false;
              window.addEventListener('contextmenu', (e) => e.preventDefault());
              window.addEventListener('error', (e) => {
                if (window.__termioScreenBooted) return;
                window.webkit.messageHandlers.termioScreen.postMessage({
                  event: 'failure',
                  reason: (e && e.message) ? String(e.message) : 'Screen script error',
                  generation: \(generation)
                });
              });
              window.addEventListener('unhandledrejection', (e) => {
                if (window.__termioScreenBooted) return;
                const err = e && e.reason;
                window.webkit.messageHandlers.termioScreen.postMessage({
                  event: 'failure',
                  reason: (err && err.message) ? String(err.message) : String(err || 'Screen load failed'),
                  generation: \(generation)
                });
              });
            </script>
            <script type="module">
            \(novnc)
            {
            \(screen)
            }
            </script>
            </body></html>
            """
    }
}

/// Blocks every navigation after the single initial `loadHTMLString`, so dropped
/// files or untrusted URLs cannot load in a web view that holds `termioScreen`.
private final class ScreenNavigationDelegate: NSObject, WKNavigationDelegate {
    var allowInitialLoad = false

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if allowInitialLoad,
           navigationAction.navigationType == .other,
           navigationAction.targetFrame?.isMainFrame == true,
           navigationAction.request.url?.absoluteString == "about:blank"
        {
            allowInitialLoad = false
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }
}

/// Holds the model weakly: a content controller keeps its handlers alive.
private final class ScreenMessageProxy: NSObject, WKScriptMessageHandler {
    static let name = "termioScreen"
    weak var model: ScreenTabModel?

    init(model: ScreenTabModel) {
        self.model = model
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { model?.receive(message.body) }
    }
}

private struct ScreenWebView: NSViewRepresentable {
    let model: ScreenTabModel

    func makeNSView(context: Context) -> WKWebView {
        let view = model.webView ?? model.makeWebView()
        ToolTabAnchor.own(view, by: context.environment.detailOwner)
        return view
    }

    func makeCoordinator() -> ScreenTabModel { model }

    func updateNSView(_ view: WKWebView, context: Context) {}

    /// Closing the tab ends the connection; hiding it does not, since a hidden
    /// group's tabs stay mounted.
    static func dismantleNSView(_ view: WKWebView, coordinator: ScreenTabModel) {
        coordinator.tearDown()
    }
}
