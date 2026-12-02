import AppKit
import BurnAppSupport
import Testing

@MainActor
@Suite("Main window presentation")
struct WindowPresenterTests {
    @Test("an active visible window toggles out without presentation work")
    func hidesActiveVisibleWindow() {
        let environment = FakeWindowEnvironment()
        environment.isActive = true
        let window = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: false,
            isVisible: true,
            collectionBehavior: .managed
        )
        environment.windows = [window]
        var openCount = 0
        let presenter = WindowPresenter(environment: environment)
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.toggle()

        #expect(environment.hideCount == 1)
        #expect(openCount == 0)
        #expect(environment.unhideCount == 0)
        #expect(environment.activateCount == 0)
        #expect(window.deminiaturizeCount == 0)
        #expect(window.makeKeyAndOrderFrontCount == 0)
    }

    @Test("an active app with an auxiliary window still toggles out")
    func hidesWhileAuxiliaryWindowIsPresent() {
        let environment = FakeWindowEnvironment()
        environment.isActive = true
        let auxiliaryWindow = FakeWindow(
            identifier: "burn-auxiliary",
            title: "Confirmation",
            isMiniaturized: false,
            isVisible: true,
            collectionBehavior: []
        )
        let mainWindow = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: false,
            isVisible: true,
            collectionBehavior: .managed
        )
        environment.windows = [auxiliaryWindow, mainWindow]
        var openCount = 0
        let presenter = WindowPresenter(environment: environment)
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.toggle()

        #expect(environment.hideCount == 1)
        #expect(openCount == 0)
        #expect(environment.unhideCount == 0)
        #expect(environment.activateCount == 0)
        #expect(auxiliaryWindow.makeKeyAndOrderFrontCount == 0)
        #expect(mainWindow.makeKeyAndOrderFrontCount == 0)
    }

    @Test("a visible background window toggles to the front instead of hiding")
    func showsVisibleBackgroundWindow() {
        let environment = FakeWindowEnvironment()
        let window = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: false,
            isVisible: true,
            collectionBehavior: .managed
        )
        environment.windows = [window]
        let presenter = WindowPresenter(environment: environment)

        presenter.toggle()

        #expect(environment.hideCount == 0)
        #expect(environment.unhideCount == 1)
        #expect(environment.activateCount == 1)
        #expect(window.makeKeyAndOrderFrontCount == 1)
    }

    @Test("an active minimized window toggles back to the front")
    func restoresMinimizedWindow() {
        let environment = FakeWindowEnvironment()
        environment.isActive = true
        let window = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: true,
            isVisible: true,
            collectionBehavior: .managed
        )
        environment.windows = [window]
        let presenter = WindowPresenter(environment: environment)

        presenter.toggle()

        #expect(environment.hideCount == 0)
        #expect(environment.unhideCount == 1)
        #expect(environment.activateCount == 1)
        #expect(window.deminiaturizeCount == 1)
        #expect(window.makeKeyAndOrderFrontCount == 1)
    }

    @Test("an ordered-out window toggles back to the front")
    func restoresOrderedOutWindow() {
        let environment = FakeWindowEnvironment()
        environment.isActive = true
        let window = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: false,
            isVisible: false,
            collectionBehavior: .managed
        )
        environment.windows = [window]
        let presenter = WindowPresenter(environment: environment)

        presenter.toggle()

        #expect(environment.hideCount == 0)
        #expect(environment.unhideCount == 1)
        #expect(environment.activateCount == 1)
        #expect(window.makeKeyAndOrderFrontCount == 1)
    }

    @Test("a closed window toggles open and presents after the bounded retry")
    func opensClosedWindowFromToggle() {
        let environment = FakeWindowEnvironment()
        var openCount = 0
        let presenter = WindowPresenter(environment: environment)
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.toggle()

        #expect(openCount == 1)
        #expect(environment.retries.count == 1)
        let recreated = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Burn",
            isMiniaturized: false,
            isVisible: true,
            collectionBehavior: []
        )
        environment.windows = [recreated]
        environment.runRetry()

        #expect(environment.activateCount == 1)
        #expect(recreated.makeKeyAndOrderFrontCount == 1)
    }

    @Test("an existing minimized window is restored immediately without changing its other behavior")
    func restoresExistingWindow() {
        let environment = FakeWindowEnvironment()
        let window = FakeWindow(
            identifier: WindowPresenter.windowID,
            title: "Different localized title",
            isMiniaturized: true,
            collectionBehavior: .managed
        )
        environment.windows = [window]
        var openCount = 0
        let presenter = WindowPresenter(environment: environment)
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.show()

        #expect(openCount == 0)
        #expect(environment.unhideCount == 1)
        #expect(environment.activateCount == 1)
        #expect(window.deminiaturizeCount == 1)
        #expect(window.makeKeyAndOrderFrontCount == 1)
        #expect(window.collectionBehavior.contains(.managed))
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @Test("a closed window is opened once and presented after one bounded retry")
    func opensClosedWindow() {
        let environment = FakeWindowEnvironment()
        var openCount = 0
        let presenter = WindowPresenter(environment: environment)
        presenter.installOpenWindowAction { openCount += 1 }

        presenter.show()
        presenter.show()

        #expect(openCount == 1)
        #expect(environment.retries.count == 1)
        let recreated = FakeWindow(
            identifier: nil,
            title: "Burn",
            isMiniaturized: false,
            collectionBehavior: []
        )
        environment.windows = [recreated]
        environment.runRetry()

        #expect(recreated.makeKeyAndOrderFrontCount == 1)
        #expect(environment.activateCount == 1)
        #expect(environment.retries.isEmpty)
    }
}

@MainActor
private final class FakeWindowEnvironment: WindowEnvironment {
    var windows: [any WindowHandle] = []
    var isActive = false
    private(set) var unhideCount = 0
    private(set) var activateCount = 0
    private(set) var hideCount = 0
    private(set) var retries: [@MainActor () -> Void] = []

    func unhide() { unhideCount += 1 }
    func activate() { activateCount += 1 }
    func hide() { hideCount += 1 }
    func scheduleRetry(_ action: @escaping @MainActor () -> Void) {
        retries.append(action)
    }

    func runRetry() {
        retries.removeFirst()()
    }
}

@MainActor
private final class FakeWindow: WindowHandle {
    let identifier: String?
    let title: String
    var isMiniaturized: Bool
    var isVisible: Bool
    var collectionBehavior: NSWindow.CollectionBehavior
    private(set) var deminiaturizeCount = 0
    private(set) var makeKeyAndOrderFrontCount = 0

    init(
        identifier: String?,
        title: String,
        isMiniaturized: Bool,
        isVisible: Bool = true,
        collectionBehavior: NSWindow.CollectionBehavior
    ) {
        self.identifier = identifier
        self.title = title
        self.isMiniaturized = isMiniaturized
        self.isVisible = isVisible
        self.collectionBehavior = collectionBehavior
    }

    func deminiaturize() {
        isMiniaturized = false
        deminiaturizeCount += 1
    }

    func makeKeyAndOrderFront() {
        makeKeyAndOrderFrontCount += 1
    }
}
