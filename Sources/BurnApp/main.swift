// Burn: a menu-bar app showing the Claude and Codex burn rate. The box samples (`burn sampler`, Sampler.swift: Factory's
// pace engine on the machine that never sleeps); this app only shows it. Every minute it fetches the box's report over
// ssh (`burn report`) and pushes it into two web views running Factory's pace UI (web/, bundled as
// Resources/index.html): the Chip's toast in the menu-bar drop-down and PacePage in the window. The laptop's own logs
// and Control reach the box through `burn reader`, a LaunchAgent here. Cmd+8 shows or hides the window.
import AppKit
import BurnAppSupport
import BurnCore
import SwiftUI
import WebKit

/// One web view on the bundled page. It never navigates away; the page's messages (web/burn/main.tsx: "open the
/// window", "close it", the toast's size) come back through the "burn" handler.
@MainActor
final class Page: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let view: WKWebView
    var onOpen: () -> Void = {}
    var onClose: () -> Void = {}
    var onSize: (CGSize) -> Void = { _ in }
    private let html: String
    private let base: URL?
    private var ready = false
    private var latest: String?

    init(compact: Bool) {
        let config = WKWebViewConfiguration()
        // Nothing on disk: Burn writes only its own folder.
        config.websiteDataStore = .nonPersistent()
        view = WKWebView(frame: .zero, configuration: config)
        html = Bundle.main.url(forResource: "index", withExtension: "html").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "<p>Burn is missing Resources/index.html; build with scripts/build-app.sh.</p>"
        // The query is how the page picks its mode (main.tsx reads location.search).
        base = URL(string: compact ? "https://burn.local/?view=compact" : "https://burn.local/")
        super.init()
        config.userContentController.add(self, name: "burn")
        view.navigationDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.loadHTMLString(html, baseURL: base)
    }

    /// Hands the page the latest views; held until the page says it is ready.
    func push(_ json: String) {
        latest = json
        if ready { view.evaluateJavaScript("window.burn.push(\(json))") }
    }

    /// A crashed page (macOS kills web content under memory pressure) loads again, and says it is ready again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        webView.loadHTMLString(html, baseURL: base)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.navigationType == .other ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if body["ready"] != nil {
            ready = true
            if let latest { push(latest) }
        }
        if body["open"] != nil { onOpen() }
        if body["close"] != nil { onClose() }
        if let w = body["width"] as? Double, let h = body["height"] as? Double { onSize(CGSize(width: w, height: h)) }
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var title = "Burn"
    /// What the drop-down says under the toast: the box unreachable or its sampler stopped, and the box's own notes.
    @Published var notes: [String] = []
    /// The drop-down's web view fits the Chip's toast; this is its size until the page reports it.
    @Published var compactSize = CGSize(width: 360, height: 80)
    let compact = Page(compact: true)
    let page = Page(compact: false)
    private var timer: Timer?
    private var fetching = false

    func start() {
        guard timer == nil else { return }
        compact.onSize = { [weak self] size in self?.compactSize = size }
        page.onClose = { [weak self] in self?.page.view.window?.orderOut(nil) }
        Task { await fetch() }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in await self?.fetch() } }
    }

    /// The box's latest report into both pages. On a failure the last report stays up and the drop-down says why.
    func fetch() async {
        guard !fetching else { return }
        fetching = true
        defer { fetching = false }
        do {
            let json = try await offPool { try Remote.box.report() }
            let r = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
            compact.push(json)
            page.push(json)
            if let t = r["title"] as? String { title = t }
            notes = [stale(upTo: atOf(json), now: nowMs()).map { "Box sampler: \($0)" }].compactMap { $0 } + (r["notes"] as? [String] ?? [])
        } catch {
            notes = ["Box: \(error)"]
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let presenter = MainActor.assumeIsolated { WindowPresenter() }
    let hotKey = MainActor.assumeIsolated { HotKey() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            do {
                try hotKey.register { [presenter] in presenter.toggle() }
            } catch {
                NSLog("Burn: Cmd+8 is taken (\(error))")
            }
        }
    }

    /// Opening Burn again (Finder, Spotlight, `open`) shows the window, as Cmd+8 does.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { presenter.show() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { hotKey.shutdown() }
    }
}

/// Puts a Page's web view in SwiftUI. The view is the Page's own, so it keeps its state across openings.
struct WebHost: NSViewRepresentable {
    let page: Page
    func makeNSView(context: Context) -> WKWebView { page.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// The menu-bar title. It is the only view up at launch, so it starts the model and installs openWindow: without
/// that, Cmd+8 did nothing until the drop-down had been opened once.
struct MenuTitle: View {
    @ObservedObject var model: Model
    let presenter: WindowPresenter
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.title).onAppear {
            presenter.installOpenWindowAction { openWindow(id: WindowPresenter.windowID) }
            model.compact.onOpen = { [weak model, presenter] in
                model?.compact.view.window?.orderOut(nil)
                presenter.show()
            }
            model.start()
        }
    }
}

/// The drop-down: the Chip's toast (Factory's usage chip), then a quiet native footer (the page has no way to quit the app).
struct Dropdown: View {
    @ObservedObject var model: Model
    let presenter: WindowPresenter

    var body: some View {
        VStack(spacing: 0) {
            WebHost(page: model.compact).frame(width: model.compactSize.width, height: model.compactSize.height)
            ForEach(model.notes, id: \.self) { e in
                Text(e).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 8).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Open  (Cmd+8)") { presenter.show() }
                Spacer()
                Button("Quit Burn") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 16).padding(.bottom, 12)
        }
        .frame(width: model.compactSize.width)
    }
}

struct BurnApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        MenuBarExtra {
            Dropdown(model: model, presenter: delegate.presenter)
        } label: {
            MenuTitle(model: model, presenter: delegate.presenter)
        }
        .menuBarExtraStyle(.window)
        Window(WindowPresenter.title, id: WindowPresenter.windowID) {
            WebHost(page: model.page)
                .frame(minWidth: 760, idealWidth: 1456, minHeight: 560, idealHeight: 900)
        }
        // Factory lays the page out to fit 1456 x 900 with no scrolling.
        .defaultSize(width: 1456, height: 900)
    }
}

BurnApp.main()
