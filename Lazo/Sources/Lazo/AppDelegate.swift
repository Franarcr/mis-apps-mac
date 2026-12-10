import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let store = LayoutStore()
    private let workspace = Workspace()
    /// Restaurar el escritorio guardado desde cualquier app.
    private let restoreShortcut = Shortcut(keyCode: kVK_ANSI_R, modifiers: optionKey | shiftKey)
    private lazy var model = AppModel(store: store)
    private var window: NSWindow!
    private let hotKeys = HotKeyManager()
    private let dragMover = DragMover()
    private var lastExternalApp: pid_t?
    private var keyMonitor: Any?
    private var permissionTimer: Timer?

    /// Abrir la ventana de Lazo (configuración y vista de las pantallas).
    private let openShortcut = Shortcut(keyCode: kVK_Space, modifiers: controlKey | optionKey | cmdKey)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()
        buildWindow()

        // Se recuerda la última app usada (no Lazo) para saber qué ventana colocar.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = app.processIdentifier }
        }
        lastExternalApp = NSWorkspace.shared.runningApplications
            .first { $0.isActive && $0.bundleIdentifier != Bundle.main.bundleIdentifier }?.processIdentifier

        watchLockAndDisplays()
        ensureLoginItem()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.quitReason = "apagado o cierre de sesión" }
        }

        model.onPlaced = { [weak self] in self?.hideWindow() }
        model.onDragSettingChanged = { [weak self] in self?.updateDragMover() }
        model.onShortcutRecordingChanged = { [weak self] in self?.updateShortcutRecording() }
        store.onChange = { [weak self] in self?.registerShortcuts() }
        model.onGridShortcutChanged = { [weak self] in self?.registerShortcuts() }
        registerShortcuts()

        if WindowControl.isTrusted {
            updateDragMover()
        } else {
            waitForPermission()
        }
        // Abierta al iniciar sesión: se queda en segundo plano (solo atajos), sin abrir la ventana,
        // y si se pidió, vuelve a dejar el escritorio como estaba (dando tiempo a que abran las apps).
        if launchedAsLoginItem {
            Log.write("Lazo abierta al iniciar sesión")
            NSApp.setActivationPolicy(.accessory)
            if workspace.restoreAtLogin {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.workspace.restore(wait: 60) }
            }
        } else {
            showWindow(fromShortcut: false)
        }
    }

    // MARK: Bloqueo y monitores

    private var screenLocked = false
    /// Hasta cuándo se siguen corrigiendo las ventanas tras desbloquear (los monitores tardan en volver).
    private var unlockWindowEnd: Date?
    private var unlockWork: [DispatchWorkItem] = []

    /// Al despertar, macOS a veces reconecta los monitores con otro acomodo y las ventanas cambian de lado.
    /// Lazo apunta dónde estaba cada una al bloquear y las devuelve a su sitio al desbloquear.
    private func watchLockAndDisplays() {
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didLock() }
        }
        distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didUnlock() }
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.workspace.rememberBeforeLock() }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Pantallas que se apagaron sin bloquear: se despierta como si se desbloqueara.
            MainActor.assumeIsolated { if self?.screenLocked == false { self?.didUnlock() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
    }

    private func didLock() {
        screenLocked = true
        cancelUnlockWork()
        unlockWindowEnd = nil
        workspace.forgetLockSnapshot()
        workspace.rememberBeforeLock()
    }

    private func didUnlock() {
        screenLocked = false
        unlockWindowEnd = Date().addingTimeInterval(20)
        cancelUnlockWork()
        // Dos pasadas: al poco de desbloquear y cuando los monitores ya se han asentado.
        for delay in [2.0, 7.0] { schedule(after: delay) { $0.workspace.restoreAfterUnlock() } }
        schedule(after: 21) { $0.workspace.forgetLockSnapshot() }
    }

    /// Un monitor se conectó, se desconectó o cambió de sitio: si acabamos de desbloquear, recolocar.
    private func screensChanged() {
        guard !screenLocked, let end = unlockWindowEnd, Date() < end else { return }
        Log.write("Monitores cambiaron: \(NSScreen.screens.map(\.localizedName).joined(separator: ", "))")
        schedule(after: 2) { $0.workspace.restoreAfterUnlock() }
    }

    private func schedule(after delay: TimeInterval, _ action: @escaping @MainActor (AppDelegate) -> Void) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        unlockWork.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelUnlockWork() {
        unlockWork.forEach { $0.cancel() }
        unlockWork.removeAll()
    }

    private var launchedAsLoginItem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        return event.eventID == kAEOpenApplication
            && event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Clic en el icono del Dock (o abrir la app otra vez): se muestra la ventana.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(fromShortcut: false)
        return true
    }

    /// Al cerrar la ventana la app sigue abierta, para que funcionen los atajos.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: Abrir sola y no cerrarse por accidente

    /// Por qué se cierra Lazo (para el registro). Si ya hay motivo, se cierra sin preguntar.
    private var quitReason: String?

    /// Lazo tiene que estar abierta para recolocar las ventanas al desbloquear: se abre sola al iniciar sesión,
    /// salvo que Fran lo haya quitado a propósito en el menú Lazo.
    private func ensureLoginItem() {
        guard !UserDefaults.standard.bool(forKey: "loginItemChosen"), SMAppService.mainApp.status != .enabled else { return }
        do {
            try SMAppService.mainApp.register()
            Log.write("Abrir al iniciar sesión: activado")
        } catch {
            Log.write("Abrir al iniciar sesión: no se pudo activar (\(error.localizedDescription))")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitReason == nil, let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == kAEQuitApplication, event.attributeDescriptor(forKeyword: kAEQuitReason) != nil {
            quitReason = "apagado, reinicio o cierre de sesión"
        }
        if quitReason != nil { return .terminateNow }
        // Cualquier otro intento de cerrar (⌘Q, Dock…): sin preguntar, solo se esconde y Lazo sigue funcionando.
        hideWindow()
        Log.write("Pedido de salir: solo se escondió la ventana")
        return .terminateCancel
    }

    /// «Salir de Lazo» del menú: la única forma de cerrarla del todo (sin preguntar).
    @objc private func quitForReal() {
        quitReason = "Fran eligió Salir de Lazo en el menú"
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.write("Lazo se cierra · motivo: \(quitReason ?? "desconocido")")
    }

    /// ⌘Q: solo esconde la ventana (Lazo sigue en segundo plano).
    @objc private func closeWindow() {
        hideWindow()
    }

    // MARK: Ventana

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 660),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Lazo"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: MainView(model: model, store: store, workspace: workspace))
        window.setFrameAutosaveName("LazoWindow")
    }

    /// Muestra la ventana preparada para colocar la ventana activa. Con el atajo, se centra sobre ella.
    private func showWindow(fromShortcut: Bool) {
        let target: AXUIElement?
        if fromShortcut {
            target = WindowControl.isTrusted ? Layout.targetWindow() : nil
        } else {
            target = lastExternalApp.flatMap { WindowControl.isTrusted ? WindowControl.focusedWindow(of: $0) : nil }
        }
        model.trusted = WindowControl.isTrusted
        model.hideAfterPlacing = fromShortcut
        if model.trusted { model.refreshWindows(preferred: target) } else { model.setTarget(nil) }
        Log.write("Abrir Lazo (\(fromShortcut ? "atajo" : "Dock")) · permiso: \(model.trusted) · ventana: \(model.targetName.isEmpty ? "ninguna" : model.targetName)")
        if fromShortcut, let frame = model.targetFrame {
            let size = window.frame.size
            let screen = WindowControl.screen(for: frame).visibleFrame
            let origin = NSPoint(x: min(max(frame.midX - size.width / 2, screen.minX), screen.maxX - size.width),
                                 y: min(max(frame.midY - size.height / 2, screen.minY), screen.maxY - size.height))
            window.setFrameOrigin(origin)
        } else if !window.isVisible, window.frame.origin == .zero {
            window.center()
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        model.recordingShortcutFor = nil
    }

    /// Esconde la ventana y el icono del Dock: Lazo sigue funcionando en segundo plano.
    private func hideWindow() {
        window.orderOut(nil)
        model.releaseImages()
        NSApp.setActivationPolicy(.accessory)
    }

    func windowWillClose(_ notification: Notification) {
        model.releaseImages()
        // Sin ventana, sin icono en el Dock (se vuelve a abrir con ⌃⌥⌘Espacio o desde Aplicaciones).
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: Atajos

    private func registerShortcuts() {
        hotKeys.unregisterAll()
        guard model.recordingShortcutFor == nil else { return } // mientras se graba un atajo, ninguno actúa
        var failed: [String] = []
        func register(_ shortcut: Shortcut, _ name: String, _ run: @escaping () -> Void) {
            if !hotKeys.register(keyCode: shortcut.keyCode, modifiers: UInt32(shortcut.modifiers), handler: run) {
                failed.append("\(shortcut.display) (\(name))")
            }
        }
        let grid = model.gridShortcut
        register(grid, "cuadrícula") { [weak self] in
            guard let self else { return }
            Log.write("Atajo \(grid.display) pulsado")
            GridOverlay.show(model: self.model)
        }
        register(openShortcut, "abrir Lazo") { [weak self] in self?.showWindow(fromShortcut: true) }
        register(restoreShortcut, "restaurar escritorio") { [weak self] in self?.workspace.restore() }
        for layout in store.layouts {
            guard let shortcut = layout.shortcut else { continue }
            let id = layout.id
            register(shortcut, layout.name) { [weak self] in
                guard let layout = self?.store.layouts.first(where: { $0.id == id }) else { return }
                Layout.apply(layout)
            }
        }
        for action in QuickAction.allCases {
            register(action.shortcut, action.title) { Layout.perform(action) }
        }
        Log.write("Atajos registrados · cuadrícula \(grid.display)" + (failed.isEmpty ? "" : " · en uso por otra app: \(failed.joined(separator: ", "))"))
        model.shortcutProblem = failed.isEmpty ? nil
            : "Estos atajos los está usando otra app o macOS: \(failed.joined(separator: ", ")). Cámbialos o cierra esa app (por ejemplo, Lasso)."
    }

    /// Mientras se graba un atajo, se escucha el teclado de la ventana (Esc cancela, ⌫ lo quita).
    private func updateShortcutRecording() {
        registerShortcuts()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard model.recordingShortcutFor != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let id = self.model.recordingShortcutFor else { return event }
                // Atajo de la cuadrícula
                if id == AppModel.gridRecordingID {
                    let mods = Shortcut.carbonModifiers(event.modifierFlags)
                    if Int(event.keyCode) != kVK_Escape {
                        guard mods & (controlKey | optionKey | cmdKey) != 0 else { NSSound.beep(); return nil }
                        self.model.gridShortcut = Shortcut(keyCode: Int(event.keyCode), modifiers: mods)
                    }
                    self.model.recordingShortcutFor = nil
                    return nil
                }
                guard let index = self.store.layouts.firstIndex(where: { $0.id == id }) else { return event }
                switch Int(event.keyCode) {
                case kVK_Escape:
                    self.model.recordingShortcutFor = nil
                case kVK_Delete, kVK_ForwardDelete where event.modifierFlags.intersection([.command, .control, .option]).isEmpty:
                    self.store.layouts[index].shortcut = nil
                    self.model.recordingShortcutFor = nil
                default:
                    let mods = Shortcut.carbonModifiers(event.modifierFlags)
                    guard mods & (controlKey | optionKey | cmdKey) != 0 else { NSSound.beep(); return nil }
                    let shortcut = Shortcut(keyCode: Int(event.keyCode), modifiers: mods)
                    // Un atajo solo puede tener una distribución.
                    for i in self.store.layouts.indices where self.store.layouts[i].shortcut == shortcut {
                        self.store.layouts[i].shortcut = nil
                    }
                    self.store.layouts[index].shortcut = shortcut
                    self.model.recordingShortcutFor = nil
                }
                return nil
            }
        }
    }

    // MARK: Permiso y arrastre

    private func waitForPermission() {
        WindowControl.requestAccess()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard WindowControl.isTrusted else { return }
                timer.invalidate()
                self?.model.trusted = true
                self?.model.refreshWindows()
                self?.updateDragMover()
            }
        }
    }

    private func updateDragMover() {
        if Settings.dragWithModifiers { dragMover.start() } else { dragMover.stop() }
    }

    // MARK: Menú

    @objc private func exportLayouts() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Distribuciones de Lazo.json"
        if panel.runModal() == .OK, let url = panel.url {
            do { try store.export(to: url) } catch { NSAlert(error: error).runModal() }
        }
    }

    @objc private func importLayouts() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            do { try store.importLayouts(from: url) } catch { NSAlert(error: error).runModal() }
        }
    }

    @objc private func resetLayouts() { store.layouts = SavedLayout.defaults }
    @objc private func saveWorkspace() { workspace.save() }
    @objc private func restoreWorkspace() { workspace.restore() }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        UserDefaults.standard.set(true, forKey: "loginItemChosen")
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { NSAlert(error: error).runModal() }
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            parent.submenu = menu
            main.addItem(parent)
        }
        func item(_ title: String, _ action: Selector, _ key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = target
            return item
        }
        let login = item("Abrir al iniciar sesión", #selector(toggleLogin(_:)), target: self)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        submenu("Lazo", [
            item("Acerca de Lazo", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(), login, .separator(),
            item("Ocultar Lazo", #selector(NSApplication.hide(_:)), "h"),
            item("Cerrar la ventana", #selector(closeWindow), "q", target: self),
            item("Salir de Lazo", #selector(quitForReal), target: self),
        ])
        submenu("Escritorio", [
            item("Guardar escritorio", #selector(saveWorkspace), "s", target: self),
            item("Restaurar escritorio (⌥⇧R)", #selector(restoreWorkspace), "r", target: self),
        ])
        submenu("Distribuciones", [
            item("Importar…", #selector(importLayouts), "o", target: self),
            item("Exportar…", #selector(exportLayouts), "e", target: self),
            .separator(),
            item("Restablecer las de serie", #selector(resetLayouts), target: self),
        ])
        submenu("Edición", [
            item("Deshacer", Selector(("undo:")), "z"),
            item("Cortar", #selector(NSText.cut(_:)), "x"),
            item("Copiar", #selector(NSText.copy(_:)), "c"),
            item("Pegar", #selector(NSText.paste(_:)), "v"),
            item("Seleccionar todo", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("Ventana", [
            item("Cerrar", #selector(NSWindow.performClose(_:)), "w"),
            item("Minimizar", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ])
        return main
    }
}
