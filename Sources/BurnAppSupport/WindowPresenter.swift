// Shows or hides Burn's window (the original Control app's MainWindowPresenter): hides the app when the window is already
// frontmost, else brings the window to the current Space, opening it first when SwiftUI has not made it yet.
import AppKit

@MainActor
public protocol WindowHandle: AnyObject {
    var identifier: String? { get }
    var title: String { get }
    var isMiniaturized: Bool { get }
    var isVisible: Bool { get }
    var collectionBehavior: NSWindow.CollectionBehavior { get set }
    func deminiaturize()
    func makeKeyAndOrderFront()
}

@MainActor
public protocol WindowEnvironment: AnyObject {
    var windows: [any WindowHandle] { get }
    var isActive: Bool { get }
    func hide()
    func unhide()
    func activate()
    func scheduleRetry(_ action: @escaping @MainActor () -> Void)
}

@MainActor
public final class WindowPresenter {
    /// The SwiftUI Window id; its NSWindow identifier starts with it.
    public static let windowID = "main"
    public static let title = "Burn"

    private let environment: any WindowEnvironment
    private var openWindowAction: (@MainActor () -> Void)?
    private var isWaitingForWindow = false

    public init(environment: any WindowEnvironment = AppKitWindowEnvironment()) {
        self.environment = environment
    }

    /// SwiftUI's openWindow(id:), installed once the scene is up.
    public func installOpenWindowAction(_ action: @escaping @MainActor () -> Void) {
        openWindowAction = action
    }

    public func toggle() {
        if let window, environment.isActive, window.isVisible, !window.isMiniaturized {
            environment.hide()
            return
        }
        show()
    }

    public func show() {
        if let window {
            present(window)
            return
        }
        guard !isWaitingForWindow else { return }
        isWaitingForWindow = true
        openWindowAction?()
        if let window {
            isWaitingForWindow = false
            present(window)
            return
        }
        environment.scheduleRetry { [weak self] in
            guard let self else { return }
            self.isWaitingForWindow = false
            if let window = self.window { self.present(window) }
        }
    }

    private var window: (any WindowHandle)? {
        environment.windows.first { $0.identifier == Self.windowID || $0.identifier?.hasPrefix("\(Self.windowID)-") == true }
            ?? environment.windows.first { $0.title == Self.title }
    }

    private func present(_ window: any WindowHandle) {
        environment.unhide()
        environment.activate()
        if window.isMiniaturized { window.deminiaturize() }
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        window.makeKeyAndOrderFront()
    }
}

@MainActor
public final class AppKitWindowEnvironment: WindowEnvironment {
    public init() {}
    public var windows: [any WindowHandle] { NSApp.windows.map(AppKitWindowHandle.init) }
    public var isActive: Bool { NSApp.isActive }
    public func hide() { NSApp.hide(nil) }
    public func unhide() { NSApp.unhide(nil) }
    public func activate() { NSApp.activate() }
    public func scheduleRetry(_ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { action() } }
    }
}

@MainActor
private final class AppKitWindowHandle: WindowHandle {
    private let window: NSWindow
    init(_ window: NSWindow) { self.window = window }
    var identifier: String? { window.identifier?.rawValue }
    var title: String { window.title }
    var isMiniaturized: Bool { window.isMiniaturized }
    var isVisible: Bool { window.isVisible }
    var collectionBehavior: NSWindow.CollectionBehavior {
        get { window.collectionBehavior }
        set { window.collectionBehavior = newValue }
    }
    func deminiaturize() { window.deminiaturize(nil) }
    func makeKeyAndOrderFront() { window.makeKeyAndOrderFront(nil) }
}
