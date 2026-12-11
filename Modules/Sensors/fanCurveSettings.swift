//
//  fanCurveSettings.swift
//  Sensors
//
//  The "Fan speed curve settings" section of the Sensors settings.
//

import Cocoa
import Kit

private func setControlsEnabled(_ view: NSView, _ enabled: Bool) {
    (view as? NSControl)?.isEnabled = enabled
    view.subviews.forEach { setControlsEnabled($0, enabled) }
}

internal final class FanCurveSettings: NSObject {
    private static let delays: [KeyValue_t] = [
        KeyValue_t(key: "0", value: "No delay"),
        KeyValue_t(key: "5", value: "5 sec"),
        KeyValue_t(key: "10", value: "10 sec"),
        KeyValue_t(key: "15", value: "15 sec"),
        KeyValue_t(key: "30", value: "30 sec"),
        KeyValue_t(key: "60", value: "60 sec")
    ]
    
    let section = PreferencesSection(title: localizedString("Fan speed curve settings"))
    private let rulesView = FanCurveRulesView()
    private var helperRow: PreferencesRow?
    private var sensorRow: PreferencesRow?
    private var curveRows: [PreferencesRow] = []
    private var helperInstalled = SMCHelper.shared.isInstalled
    private var approvalTimer: Timer?
    
    override init() {
        super.init()
        
        let curve = FanCurve.load()
        let helperRow = PreferencesRow(
            localizedString("Install fan helper"),
            component: self.targeted(self.section.buttonView(#selector(self.installHelper), text: localizedString("Install")))
        )
        let sensorRow = PreferencesRow(localizedString("Temperature sensor"), component: self.sensorSelect(
            [KeyValue_t(key: curve.sensor, value: curve.sensor)],
            selected: curve.sensor
        ))
        let curveRows = [
            PreferencesRow(
                localizedString("Control fans by temperature"),
                localizedString("Use to override the default macOS fan curve setting."),
                component: self.targeted(self.section.switchView(action: #selector(self.toggleCurve), state: curve.enabled))
            ),
            sensorRow,
            PreferencesRow(localizedString("Speed up delay"), component: self.targeted(self.section.selectView(
                action: #selector(self.changeSpeedUpDelay),
                items: FanCurveSettings.delays,
                selected: "\(curve.speedUpDelay)"
            ))),
            PreferencesRow(localizedString("Speed down delay"), component: self.targeted(self.section.selectView(
                action: #selector(self.changeSlowDownDelay),
                items: FanCurveSettings.delays,
                selected: "\(curve.slowDownDelay)"
            ))),
            PreferencesRow(
                localizedString("Smooth fan curves"),
                component: self.targeted(self.section.switchView(action: #selector(self.toggleSmooth), state: curve.smooth))
            ),
            PreferencesRow(
                localizedString("Separate rules on battery"),
                component: self.targeted(self.section.switchView(action: #selector(self.toggleBatteryRules), state: curve.batteryRules != nil))
            )
        ]
        
        self.section.add(helperRow)
        curveRows.forEach { self.section.add($0) }
        self.section.add(self.rulesView)
        
        self.helperRow = helperRow
        self.sensorRow = sensorRow
        self.curveRows = curveRows
        self.updateHelperState()
        
        NotificationCenter.default.addObserver(self, selector: #selector(self.helperStateChanged), name: .fanHelperState, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.recheckHelper), name: NSApplication.didBecomeActiveNotification, object: nil)
    }
    
    deinit {
        self.approvalTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }
    
    func setSensors(_ sensors: [Sensor_p]) {
        let temperatures = sensors.filter({ $0.type == .temperature && $0.group != .unknown })
        guard !temperatures.isEmpty else { return }
        self.sensorRow?.replaceComponent(with: self.sensorSelect(
            temperatures.map({ KeyValue_t(key: $0.key, value: $0.name) }),
            selected: FanCurve.load().sensor
        ))
        self.updateHelperState()
    }
    
    @objc func recheckHelper() {
        let installed = SMCHelper.shared.isInstalled
        guard installed != self.helperInstalled else { return }
        self.helperInstalled = installed
        self.updateHelperState()
    }
    
    /// Kit's control builders target the view they're called on; these controls report to this object.
    private func targeted<Control: NSControl>(_ control: Control) -> Control {
        control.target = self
        return control
    }
    
    private func sensorSelect(_ items: [KeyValue_t], selected: String) -> NSPopUpButton {
        self.targeted(self.section.selectView(action: #selector(self.changeSensor), items: items, selected: selected))
    }
    
    // MARK: - Fan helper
    
    /// Like the Sensors popup: until the fan helper is installed, the settings are locked and the install button shows.
    private func updateHelperState() {
        let installed = self.helperInstalled
        if let row = self.helperRow {
            self.section.setRowVisibility(row, newState: !installed)
        }
        self.curveRows.forEach { row in
            row.alphaValue = installed ? 1 : 0.4
            setControlsEnabled(row, installed)
        }
        self.rulesView.isEnabled = installed
    }
    
    @objc private func helperStateChanged(_ notification: Notification) {
        guard let state = notification.userInfo?["state"] as? Bool else { return }
        DispatchQueue.main.async {
            self.helperInstalled = state
            self.updateHelperState()
        }
    }
    
    @objc private func installHelper() {
        SMCHelper.shared.install { state in
            DispatchQueue.main.async {
                switch state {
                case .enabled:
                    NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": true])
                case .requiresApproval:
                    self.waitForApproval()
                    self.offerLoginItems(
                        localizedString("Fan helper needs your approval"),
                        localizedString("To control the fans, enable Stats in System Settings ▸ Login Items.")
                    )
                case .failed:
                    NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": false])
                    self.offerLoginItems(
                        localizedString("Could not enable the fan helper"),
                        localizedString("Open System Settings ▸ Login Items, make sure Stats is allowed in the background, then try again.")
                    )
                }
            }
        }
    }
    
    private func offerLoginItems(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: localizedString("Open Login Items"))
        alert.addButton(withTitle: localizedString("Cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            SMCHelper.shared.openLoginItems()
        }
    }
    
    /// Unlocks the settings, and the popup, as soon as the helper is approved in System Settings.
    private func waitForApproval() {
        self.approvalTimer?.invalidate()
        let started = Date()
        self.approvalTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            if SMCHelper.shared.isInstalled {
                NotificationCenter.default.post(name: .fanHelperState, object: nil, userInfo: ["state": true])
            } else if Date().timeIntervalSince(started) < 60 {
                return
            }
            timer.invalidate()
            self?.approvalTimer = nil
        }
    }
    
    // MARK: - Curve settings
    
    private func update(_ change: (inout FanCurve) -> Void) {
        var curve = FanCurve.load()
        change(&curve)
        curve.save()
    }
    
    @objc private func toggleCurve(_ sender: NSControl) {
        self.update { $0.enabled = controlState(sender) }
    }
    
    @objc private func changeSensor(_ sender: NSPopUpButton) {
        guard let key = sender.selectedItem?.representedObject as? String else { return }
        self.update { $0.sensor = key }
    }
    
    @objc private func changeSpeedUpDelay(_ sender: NSPopUpButton) {
        guard let key = sender.selectedItem?.representedObject as? String, let seconds = Int(key) else { return }
        self.update { $0.speedUpDelay = seconds }
    }
    
    @objc private func changeSlowDownDelay(_ sender: NSPopUpButton) {
        guard let key = sender.selectedItem?.representedObject as? String, let seconds = Int(key) else { return }
        self.update { $0.slowDownDelay = seconds }
    }
    
    @objc private func toggleSmooth(_ sender: NSControl) {
        self.update { $0.smooth = controlState(sender) }
    }
    
    @objc private func toggleBatteryRules(_ sender: NSControl) {
        let separate = controlState(sender)
        self.update { $0.batteryRules = separate ? $0.rules : nil }
        self.rulesView.showsBatteryRules = separate
    }
}

/// Editable rows of "At X °C or hotter, fans at Y %", kept sorted from coolest to hottest.
private final class FanCurveRulesView: NSStackView {
    private struct Row {
        let id = UUID()
        var rule: FanCurve.Rule
    }
    
    private enum Field: Int {
        case temp
        case speed
    }
    
    private var rows: [Row] = []
    private var editingBattery = false
    private let listSelector = NSSegmentedControl()
    private let presetsButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let rowsView = NSStackView()
    private let warningField = NSTextField(wrappingLabelWithString: "")
    private let addButton = NSButton(title: localizedString("Add row"), target: nil, action: nil)
    
    var isEnabled = true {
        didSet {
            guard self.isEnabled != oldValue else { return }
            self.window?.makeFirstResponder(nil)
            self.rebuild()
        }
    }
    
    var showsBatteryRules = FanCurve.load().batteryRules != nil {
        didSet {
            self.listSelector.isHidden = !self.showsBatteryRules
            self.listSelector.selectedSegment = 0
            self.selectList()
        }
    }
    
    init() {
        super.init(frame: .zero)
        self.orientation = .vertical
        self.alignment = .leading
        self.spacing = 6
        self.edgeInsets = NSEdgeInsets(top: Constants.Settings.margin/2, left: 0, bottom: Constants.Settings.margin/2, right: 0)
        // Hug the rows more loosely than the section stretches its rows, so it spans the section like the other rows.
        self.setHuggingPriority(NSLayoutConstraint.Priority(rawValue: NSLayoutConstraint.Priority.defaultLow.rawValue - 1), for: .horizontal)
        
        self.listSelector.segmentCount = 2
        self.listSelector.setLabel(localizedString("On charger"), forSegment: 0)
        self.listSelector.setLabel(localizedString("On battery"), forSegment: 1)
        self.listSelector.trackingMode = .selectOne
        self.listSelector.controlSize = .small
        self.listSelector.selectedSegment = 0
        self.listSelector.target = self
        self.listSelector.action = #selector(self.selectList)
        self.listSelector.isHidden = !self.showsBatteryRules
        
        self.presetsButton.controlSize = .small
        self.presetsButton.addItem(withTitle: localizedString("Presets"))
        self.presetsButton.lastItem?.tag = -1
        FanCurve.Preset.allCases.forEach { preset in
            self.presetsButton.addItem(withTitle: localizedString(preset.name))
            self.presetsButton.lastItem?.tag = preset.rawValue
        }
        self.presetsButton.target = self
        self.presetsButton.action = #selector(self.applyPreset)
        
        let header = NSStackView(views: [self.listSelector, NSView(), self.presetsButton])
        header.orientation = .horizontal
        
        self.rowsView.orientation = .vertical
        self.rowsView.alignment = .leading
        self.rowsView.spacing = 6
        
        self.warningField.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        self.warningField.textColor = .systemRed
        self.warningField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        
        self.addButton.target = self
        self.addButton.action = #selector(self.addRow)
        self.addButton.bezelStyle = .rounded
        self.addButton.controlSize = .small
        
        self.addArrangedSubview(header)
        self.addArrangedSubview(self.rowsView)
        self.addArrangedSubview(self.warningField)
        self.addArrangedSubview(self.addButton)
        header.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        self.warningField.widthAnchor.constraint(lessThanOrEqualTo: self.widthAnchor).isActive = true
        
        self.selectList()
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func layout() {
        // Lets the warning wrap to whatever width the settings window has.
        self.warningField.preferredMaxLayoutWidth = self.bounds.width
        super.layout()
    }
    
    @objc private func selectList() {
        self.window?.makeFirstResponder(nil)
        self.editingBattery = self.showsBatteryRules && self.listSelector.selectedSegment == 1
        self.rows = FanCurve.sorted(FanCurve.load().rules(onBattery: self.editingBattery)).map({ Row(rule: $0) })
        // Rows saved by an earlier build may conflict.
        self.showConflict(FanCurve.conflict(in: self.rows.map({ $0.rule })))
        self.rebuild()
    }
    
    private func rebuild() {
        self.rowsView.arrangedSubviews.forEach { $0.removeFromSuperview() }
        self.rows.forEach { self.rowsView.addArrangedSubview(self.rowView($0)) }
        self.alphaValue = self.isEnabled ? 1 : 0.4
        [self.listSelector, self.presetsButton, self.addButton].forEach { $0.isEnabled = self.isEnabled }
    }
    
    private func rowView(_ row: Row) -> NSView {
        let view = NSStackView()
        view.orientation = .horizontal
        view.alignment = .centerY
        view.spacing = 6
        
        let remove = NSButton(image: iconFromSymbol(name: "minus.circle", scale: .medium), target: self, action: #selector(self.removeRow))
        remove.identifier = NSUserInterfaceItemIdentifier(row.id.uuidString)
        remove.isBordered = false
        remove.toolTip = localizedString("Remove row")
        remove.isEnabled = self.isEnabled && self.rows.count > 1
        
        view.addArrangedSubview(self.label(localizedString("At")))
        view.addArrangedSubview(self.numberField(row, .temp))
        view.addArrangedSubview(self.label(localizedString("°C or hotter, fans at")))
        view.addArrangedSubview(self.numberField(row, .speed))
        view.addArrangedSubview(self.label("%"))
        view.addArrangedSubview(remove)
        return view
    }
    
    private func label(_ text: String) -> NSTextField {
        let field: NSTextField = TextView()
        field.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        field.stringValue = text
        return field
    }
    
    private func numberField(_ row: Row, _ kind: Field) -> NSTextField {
        let formatter = NumberFormatter()
        formatter.allowsFloats = false
        
        let field = NSTextField()
        field.formatter = formatter
        field.integerValue = kind == .temp ? row.rule.temp : row.rule.speed
        field.alignment = .right
        field.identifier = NSUserInterfaceItemIdentifier(row.id.uuidString)
        field.tag = kind.rawValue
        field.isEnabled = self.isEnabled
        field.target = self
        field.action = #selector(self.valueChanged)
        field.cell?.sendsActionOnEndEditing = true
        field.widthAnchor.constraint(equalToConstant: 48).isActive = true
        return field
    }
    
    private func index(of control: NSControl) -> Int? {
        self.rows.firstIndex(where: { $0.id.uuidString == control.identifier?.rawValue })
    }
    
    @objc private func valueChanged(_ sender: NSTextField) {
        guard let index = self.index(of: sender), let kind = Field(rawValue: sender.tag) else { return }
        var updated = self.rows
        switch kind {
        case .temp:
            updated[index].rule.temp = sender.integerValue.clamped(to: FanCurve.tempRange)
        case .speed:
            updated[index].rule.speed = sender.integerValue.clamped(to: FanCurve.speedRange)
        }
        guard updated.map({ $0.rule }) != self.rows.map({ $0.rule }) else { return }
        self.commit(updated)
    }
    
    @objc private func addRow() {
        // Keep a value still being typed before changing the rows.
        self.window?.makeFirstResponder(nil)
        guard let hottest = self.rows.last?.rule else { return }
        let rule = FanCurve.Rule(
            temp: (hottest.temp + 10).clamped(to: FanCurve.tempRange),
            speed: (hottest.speed + 10).clamped(to: FanCurve.speedRange)
        )
        self.commit(self.rows + [Row(rule: rule)])
    }
    
    @objc private func removeRow(_ sender: NSButton) {
        self.window?.makeFirstResponder(nil)
        guard let index = self.index(of: sender) else { return }
        var updated = self.rows
        updated.remove(at: index)
        self.commit(updated)
    }
    
    @objc private func applyPreset(_ sender: NSPopUpButton) {
        self.window?.makeFirstResponder(nil)
        guard let preset = FanCurve.Preset(rawValue: sender.selectedTag()) else { return }
        self.commit(preset.rules.map({ Row(rule: $0) }))
    }
    
    private func commit(_ updated: [Row]) {
        if let conflict = FanCurve.conflict(in: updated.map({ $0.rule })) {
            self.showConflict(conflict)
            self.rebuild()
            return
        }
        self.rows = updated.sorted(by: { $0.rule.temp < $1.rule.temp })
        var curve = FanCurve.load()
        if self.editingBattery {
            curve.batteryRules = self.rows.map({ $0.rule })
        } else {
            curve.rules = self.rows.map({ $0.rule })
        }
        curve.save()
        self.showConflict(nil)
        self.rebuild()
    }
    
    private func showConflict(_ conflict: FanCurve.Conflict?) {
        switch conflict {
        case .sameTemperature(let temp):
            self.warningField.stringValue = localizedString("%0 °C already exists.", "\(temp)")
        case .slowerWhenHotter(let hotter, let cooler):
            self.warningField.stringValue = localizedString(
                "A hotter row can't have a lower fan speed: %0 °C is set to %1 %, but %2 °C is already at %3 %.",
                "\(hotter.temp)", "\(hotter.speed)", "\(cooler.temp)", "\(cooler.speed)"
            )
        case nil:
            self.warningField.stringValue = ""
        }
        self.warningField.isHidden = conflict == nil
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
