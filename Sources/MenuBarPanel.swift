import AppKit

/// Панель со значками приложений «в панели» — как Bartender Bar.
///
/// Только показывает и сообщает о выборе; спрятать/показать значок в строке меню и
/// нажать его — забота `MenuBarHider`. Картинки — настоящие снимки значков (если уже
/// сняты), иначе иконка приложения. Закрывается кликом мимо панели и Escape.
final class MenuBarPanel {
    struct Item {
        let bundleID: String
        let index: Int            // какой по счёту значок приложения (слева направо)
        let image: NSImage
        let isSnapshot: Bool      // настоящий снимок значка или иконка приложения
        let name: String
        let available: Bool       // false — приложение не из /Applications, показать нельзя
    }

    var onSelect: ((Item) -> Void)?
    private(set) var isShown = false

    private var panel: NSPanel?
    private var items: [Item] = []
    private var outsideClickMonitor: Any?
    private var keyMonitor: Any?
    private var anchor: (point: NSPoint, screen: NSScreen)?

    /// Показать под строкой меню, горизонтально — у `point` (обычно значок Familiar).
    func show(_ items: [Item], near point: NSPoint, on screen: NSScreen) {
        anchor = (point, screen)
        self.items = items
        rebuild()
        guard let panel else { return }
        panel.orderFrontRegardless()
        isShown = true
        // Клик где угодно мимо панели — закрыть (как у меню).
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.close(); return nil }   // Escape
            return event
        }
    }

    /// Обновить картинки, не закрывая панель (пришли настоящие снимки).
    func update(_ items: [Item]) {
        guard isShown else { return }
        self.items = items
        rebuild()
    }

    func close() {
        guard isShown else { return }
        isShown = false
        panel?.orderOut(nil)
        outsideClickMonitor.map(NSEvent.removeMonitor)
        keyMonitor.map(NSEvent.removeMonitor)
        outsideClickMonitor = nil
        keyMonitor = nil
    }

    // MARK: - Окно

    private func rebuild() {
        guard let anchor else { return }
        let barHeight = MenuBarCurtain.menuBarHeight(anchor.screen)
        let buttons = items.enumerated().map { offset, item -> NSButton in
            let button = NSButton(image: item.image, target: self, action: #selector(itemClicked(_:)))
            button.tag = offset
            button.isBordered = false
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = item.available ? item.name : "\(item.name) — не из /Applications, показать нельзя"
            button.isEnabled = item.available
            button.alphaValue = item.available ? 1 : 0.4
            let size = item.isSnapshot ? item.image.size : NSSize(width: 18, height: 18)
            button.widthAnchor.constraint(equalToConstant: max(size.width, 18) + 8).isActive = true
            button.heightAnchor.constraint(equalToConstant: barHeight - 4).isActive = true
            return button
        }
        let stack = NSStackView(views: buttons.isEmpty ? [Self.emptyLabel()] : buttons)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        let size = effect.fittingSize

        // Под строкой меню, по центру у якоря, не вылезая за края экрана.
        let screen = anchor.screen.frame
        var x = anchor.point.x - size.width / 2
        x = min(max(x, screen.minX + 8), screen.maxX - size.width - 8)
        let frame = NSRect(x: x, y: screen.maxY - barHeight - size.height - 6, width: size.width, height: size.height)

        let panel = self.panel ?? Self.makePanel()
        panel.setFrame(frame, display: false)
        panel.contentView = effect
        self.panel = panel
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    private static func emptyLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "Нет запущенных приложений «в панели»")
        label.textColor = .secondaryLabelColor
        return label
    }

    @objc private func itemClicked(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        close()
        onSelect?(item)
    }
}
