//
//  fanCurve.swift
//  Sensors
//
//  A user-defined fan curve that replaces the macOS one for fans set to Automatic:
//  each rule runs the fans at a speed from a temperature upwards.
//

import Cocoa
import IOKit.ps
import Kit

internal struct FanCurve: Codable {
    struct Rule: Codable, Equatable {
        var temp: Int
        var speed: Int
    }
    
    enum Conflict {
        case sameTemperature(Int)
        case slowerWhenHotter(hotter: Rule, cooler: Rule)
    }
    
    enum Preset: Int, CaseIterable {
        case silent
        case balanced
        case performance
        
        var name: String {
            switch self {
            case .silent: return "Silent"
            case .balanced: return "Balanced"
            case .performance: return "Performance"
            }
        }
        
        var rules: [Rule] {
            switch self {
            case .silent: return [Rule(temp: 55, speed: 20), Rule(temp: 65, speed: 40), Rule(temp: 75, speed: 70), Rule(temp: 85, speed: 100)]
            case .balanced: return [Rule(temp: 45, speed: 30), Rule(temp: 55, speed: 50), Rule(temp: 65, speed: 75), Rule(temp: 75, speed: 100)]
            case .performance: return [Rule(temp: 40, speed: 40), Rule(temp: 50, speed: 60), Rule(temp: 60, speed: 85), Rule(temp: 70, speed: 100)]
            }
        }
    }
    
    static let tempRange = 20...105
    static let speedRange = 0...100
    private static let storeKey = "Sensors_fanRules"
    
    var enabled: Bool = false
    var sensor: String = "Hottest CPU"
    var rules: [Rule] = [Rule(temp: 40, speed: 30), Rule(temp: 50, speed: 50), Rule(temp: 60, speed: 100)]
    var batteryRules: [Rule]? = nil
    var smooth: Bool = false
    var speedUpDelay: Int = 10
    var slowDownDelay: Int = 30
    
    init() {}
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try container.decode(Bool.self, forKey: .enabled)
        self.sensor = try container.decode(String.self, forKey: .sensor)
        self.rules = try container.decode([Rule].self, forKey: .rules)
        // Settings saved by earlier builds have none of the following.
        self.batteryRules = try container.decodeIfPresent([Rule].self, forKey: .batteryRules)
        self.smooth = try container.decodeIfPresent(Bool.self, forKey: .smooth) ?? self.smooth
        self.speedUpDelay = try container.decodeIfPresent(Int.self, forKey: .speedUpDelay) ?? self.speedUpDelay
        self.slowDownDelay = try container.decodeIfPresent(Int.self, forKey: .slowDownDelay) ?? self.slowDownDelay
    }
    
    static func load() -> FanCurve {
        guard let data = Store.shared.string(key: FanCurve.storeKey, defaultValue: "").data(using: .utf8),
              let curve = try? JSONDecoder().decode(FanCurve.self, from: data) else {
            return FanCurve()
        }
        return curve
    }
    
    func save() {
        guard let data = try? JSONEncoder().encode(self), let raw = String(data: data, encoding: .utf8) else { return }
        Store.shared.set(key: FanCurve.storeKey, value: raw)
        NotificationCenter.default.post(name: .fanCurveChanged, object: nil)
    }
    
    static func sorted(_ rules: [Rule]) -> [Rule] {
        rules.sorted(by: { $0.temp < $1.temp })
    }
    
    func rules(onBattery: Bool) -> [Rule] {
        onBattery ? self.batteryRules ?? self.rules : self.rules
    }
    
    /// Fan speed in % for a temperature, or nil below the coolest rule, where macOS keeps control.
    func speed(at temp: Double, onBattery: Bool) -> Int? {
        let rules = FanCurve.sorted(self.rules(onBattery: onBattery))
        guard let lower = rules.last(where: { Double($0.temp) <= temp }) else { return nil }
        guard self.smooth, let upper = rules.first(where: { Double($0.temp) > temp }) else { return lower.speed }
        let progress = (temp - Double(lower.temp)) / Double(upper.temp - lower.temp)
        return lower.speed + Int((Double(upper.speed - lower.speed) * progress).rounded())
    }
    
    static func conflict(in rules: [Rule]) -> Conflict? {
        let sorted = FanCurve.sorted(rules)
        for (cooler, hotter) in zip(sorted, sorted.dropFirst()) {
            if hotter.temp == cooler.temp {
                return .sameTemperature(hotter.temp)
            }
            if hotter.speed < cooler.speed {
                return .slowerWhenHotter(hotter: hotter, cooler: cooler)
            }
        }
        return nil
    }
}

extension Notification.Name {
    static let fanCurveChanged = Notification.Name("Sensors_fanCurveChanged")
}

private extension Fan {
    var followsCurve: Bool {
        self.customMode?.isAutomatic ?? true
    }
}

/// Sets the speed of every fan on Automatic from the curve, on each sensor reading.
internal final class FanCurveController: NSObject {
    struct Status {
        let temp: Double
        let speed: Int?
    }
    
    private static let systemLevel = -1
    private static let minRPMChange = 50
    
    private static var onBattery: Bool {
        let source = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo().takeRetainedValue())?.takeUnretainedValue()
        return (source as String?) == kIOPSBatteryPowerValue
    }
    
    private let queue = DispatchQueue(label: "eu.exelban.Stats.Sensors.FanCurve")
    private var curve = FanCurve.load()
    private var fans: [Fan] = []
    private var applied: [Int: Int] = [:]
    private var level = FanCurveController.systemLevel
    private var history: [(time: TimeInterval, level: Int)] = []
    private var applyImmediately = true
    private var releaseEveryFan = true
    private var asleep = false
    private var currentStatus: Status? = nil
    
    var isEnabled: Bool {
        self.queue.sync { self.curve.enabled }
    }
    
    /// What the curve is doing for fans on Automatic, or nil when it isn't controlling any.
    var status: Status? {
        self.queue.sync { self.currentStatus }
    }
    
    override init() {
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(self.didWake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.curveChanged), name: .fanCurveChanged, object: nil)
    }
    
    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }
    
    func update(_ sensors: [Sensor_p]) {
        // A fan whose limits could not be read reports 1 RPM for both.
        let fans = sensors.compactMap({ $0 as? Fan }).filter({ !$0.isComputed && $0.maxSpeed > $0.minSpeed })
        self.queue.async {
            self.fans = fans
            let temp = sensors.first(where: { $0.key == self.curve.sensor && $0.type == .temperature })?.value
            self.apply(temp: temp)
        }
    }
    
    func stop() {
        self.queue.sync { self.releaseAll() }
    }
    
    private func apply(temp: Double?) {
        guard !self.asleep else { return }
        self.currentStatus = nil
        guard self.curve.enabled, let temp else {
            self.releaseAll()
            return
        }
        
        // Manual, Off and Turbo belong to the popup.
        let fans = self.fans.filter({ $0.followsCurve })
        self.applied = self.applied.filter({ id, _ in fans.contains(where: { $0.id == id }) })
        guard !fans.isEmpty else {
            self.resetLevel()
            return
        }
        guard SMCHelper.shared.isInstalled else { return }
        
        self.updateLevel(wanted: self.curve.speed(at: temp, onBattery: FanCurveController.onBattery) ?? FanCurveController.systemLevel)
        if self.level == FanCurveController.systemLevel {
            fans.forEach { self.release($0.id) }
            self.currentStatus = Status(temp: temp, speed: nil)
        } else {
            fans.forEach { self.set($0, percent: self.level) }
            self.currentStatus = Status(temp: temp, speed: self.level)
        }
    }
    
    /// Speeds up only when every reading in the speed up delay wants a faster speed, and slows down
    /// only when every reading in the speed down delay wants a slower one, so short swings are ignored.
    private func updateLevel(wanted: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        self.history.append((now, wanted))
        let window = Double(max(self.curve.speedUpDelay, self.curve.slowDownDelay))
        while self.history.count > 1 && self.history[1].time <= now - window {
            self.history.removeFirst()
        }
        
        if self.applyImmediately {
            self.applyImmediately = false
            self.level = wanted
        } else if let faster = self.levels(since: now - Double(self.curve.speedUpDelay))?.min(), faster > self.level {
            self.level = faster
        } else if let slower = self.levels(since: now - Double(self.curve.slowDownDelay))?.max(), slower < self.level {
            self.level = slower
        }
    }
    
    /// Levels wanted since `start`, or nil while the readings don't go back that far.
    private func levels(since start: TimeInterval) -> [Int]? {
        guard let first = self.history.lastIndex(where: { $0.time <= start }) else { return nil }
        return self.history[first...].map({ $0.level })
    }
    
    private func resetLevel() {
        self.level = FanCurveController.systemLevel
        self.history.removeAll()
        self.applyImmediately = true
    }
    
    private func set(_ fan: Fan, percent: Int) {
        let rpm = Int(min(fan.maxSpeed, max(fan.minSpeed, fan.maxSpeed * Double(percent) / 100)))
        if let last = self.applied[fan.id] {
            guard abs(last - rpm) >= FanCurveController.minRPMChange else { return }
        } else {
            SMCHelper.shared.setFanMode(fan.id, mode: FanMode.forced.rawValue)
        }
        SMCHelper.shared.setFanSpeed(fan.id, speed: rpm)
        self.applied[fan.id] = rpm
    }
    
    private func release(_ id: Int) {
        guard self.applied.removeValue(forKey: id) != nil else { return }
        SMCHelper.shared.setFanMode(id, mode: FanMode.automatic.rawValue)
        if self.applied.isEmpty {
            self.returnControlToSystem()
        }
    }
    
    private func releaseAll() {
        self.resetLevel()
        var ids = Set(self.applied.keys)
        // After a force quit the fans can still be at a curve speed this run never set.
        if self.releaseEveryFan && !self.fans.isEmpty && SMCHelper.shared.isInstalled {
            ids.formUnion(self.fans.filter({ $0.followsCurve }).map({ $0.id }))
            self.releaseEveryFan = false
        }
        self.applied.removeAll()
        guard !ids.isEmpty else { return }
        ids.forEach { SMCHelper.shared.setFanMode($0, mode: FanMode.automatic.rawValue) }
        self.returnControlToSystem()
    }
    
    private func returnControlToSystem() {
        #if arch(arm64)
        if self.fans.allSatisfy({ $0.followsCurve }) {
            SMCHelper.shared.resetFanControl()
        }
        #endif
    }
    
    @objc private func willSleep() {
        self.queue.sync {
            self.asleep = true
            self.currentStatus = nil
            self.releaseAll()
        }
    }
    
    @objc private func didWake() {
        // The popup also waits 3 s after wake before touching the fans.
        self.queue.asyncAfter(deadline: .now() + 3) {
            self.asleep = false
        }
    }
    
    @objc private func curveChanged() {
        let curve = FanCurve.load()
        self.queue.async {
            self.curve = curve
            if curve.enabled {
                self.history.removeAll()
                self.applyImmediately = true
            } else {
                self.releaseEveryFan = true
                self.releaseAll()
            }
        }
    }
}
