import Darwin
import Flutter
import Foundation
import Network
import QuartzCore
import UIKit

// With Swift Package Manager, the crash reporter is a module of its own.
// With CocoaPods, it is in this module, and Swift sees its header there.
#if canImport(OodleRumCrashReporter)
  import OodleRumCrashReporter
#endif

// A trap (Int(_:) of NaN, a force unwrap of nil) ends the app, and Swift
// cannot catch it. No as!, try!, force unwrap or integer conversion of a
// floating value. A conversion of a floating value goes through
// finiteInt64 or finiteInt. A line that needs one of these has a comment
// "// force: <reason>" or "// trap-free: <reason>" on the line before it.

/// The integer of a floating value. NaN gives 0, and a value out of range
/// gives the nearest bound: Int64(_:) traps on them.
func finiteInt64(_ value: Double) -> Int64 {
  guard value.isFinite else { return 0 }
  if value >= 9.2e18 { return Int64.max }
  if value <= -9.2e18 { return Int64.min }
  // trap-free: finite and in range.
  return Int64(value)
}

/// As finiteInt64. On iOS, Int has 64 bits.
func finiteInt(_ value: Double) -> Int {
  // trap-free: Int has 64 bits on iOS.
  Int(finiteInt64(value))
}

/// The native half of the SDK on iOS. It handles the method channel
/// `ai.oodle.rum/native` (lib/src/core/native.dart). Structured results go
/// back to Dart as JSON strings.
///
/// Flutter calls `handle` on the main thread. Dart can run on that same
/// thread, so disk work goes to a background queue, and each reply goes
/// back to the main thread.
public final class OodleRumPlugin: NSObject, FlutterPlugin {
  static let channelName = "ai.oodle.rum/native"

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(OodleRumPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    // The result must be given on the main thread, and only once.
    let reply: (Any?) -> Void = { value in
      if Thread.isMainThread {
        result(value)
      } else {
        DispatchQueue.main.async { result(value) }
      }
    }
    // Each engine (add-to-app can have more than one) has its own plugin
    // object. The process has one crash reporter, one watchdog and one
    // storage directory, so all plugin objects share one core.
    let core = OodleRumNative.shared
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "getDeviceInfo":
      reply(core.deviceInfo())
    case "getStorageDir":
      core.work.async { reply(core.prepareDirectory()) }
    case "enableCrashReporting":
      core.work.async {
        guard let dir = core.prepareDirectory() else { return reply(false) }
        reply(OodleCrashReporter.install(withDirectory: dir))
      }
    case "consumePendingCrash":
      core.work.async {
        guard let dir = core.prepareDirectory() else { return reply(nil) }
        reply(OodleCrashReporter.consume(withDirectory: dir))
      }
    case "startWatchdog":
      let threshold = (args?["thresholdMs"] as? NSNumber)?.doubleValue ?? 0
      reply(core.startWatchdog(threshold))
    case "stopWatchdog":
      reply(core.stopWatchdog())
    case "drainNativeEvents":
      core.work.async { reply(core.events.drain()) }
    case "startVitals":
      core.vitals.start()
      reply(true)
    case "stopVitals":
      core.vitals.stop()
      reply(true)
    case "collectVitals":
      core.work.async { reply(OodleRumNative.json(core.vitals.collect())) }
    case "getConnectivity":
      reply(core.connectivity())
    case "beginBackgroundTask":
      reply(core.beginBackgroundTask())
    case "endBackgroundTask":
      let id = (args?["id"] as? NSNumber)?.intValue ?? -1
      reply(core.endBackgroundTask(id))
    default:
      reply(FlutterMethodNotImplemented)
    }
  }
}

/// State that the process keeps once, whatever the number of engines.
final class OodleRumNative {
  static let shared = OodleRumNative()

  /// Disk work and JSON. Serial, so the directory is made once.
  let work = DispatchQueue(label: "ai.oodle.rum.work", qos: .utility)
  let events = NativeEventQueue()
  let vitals = VitalsCollector()

  private let directory: URL
  /// True when the directory exists. Read and written on `work` only.
  private var directoryReady = false
  private var watchdog: HangWatchdog?
  private let pathMonitor = NWPathMonitor()
  private let lock = NSLock()
  private var connection = "unknown"
  /// The background tasks that Dart started and did not end. Main thread only.
  private var backgroundTasks = Set<Int>()

  /// How long a background task can keep the app running after it leaves
  /// the screen, so the requests that Dart sends as it goes get their
  /// answers. It is the request timeout of the transport: a shorter window
  /// left a slow request unanswered. iOS may end the task sooner, and its
  /// expiration handler ends it then; the batch id lets the collector drop
  /// a body sent again after that.
  private static let uploadWindow: TimeInterval = 30

  private init() {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    directory = base.appendingPathComponent("oodle-rum", isDirectory: true)
    pathMonitor.pathUpdateHandler = { [weak self] path in
      let value: String
      if path.status != .satisfied {
        value = "none"
      } else if path.usesInterfaceType(.wifi) {
        value = "wifi"
      } else if path.usesInterfaceType(.cellular) {
        value = "cellular"
      } else if path.usesInterfaceType(.wiredEthernet) {
        value = "ethernet"
      } else {
        value = "other"
      }
      self?.lock.lock()
      self?.connection = value
      self?.lock.unlock()
    }
    pathMonitor.start(queue: DispatchQueue(label: "ai.oodle.rum.network", qos: .utility))
    NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { [weak self] _ in
      self?.events.add(["type": "memory_warning", "timestamp": Self.nowMs(), "message": "Memory warning"])
    }
  }

  static func nowMs() -> Int64 {
    finiteInt64(Date().timeIntervalSince1970 * 1000)
  }

  /// Keys are sorted, so the same object always gives the same text.
  static func json(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8)
    else { return "{}" }
    return text
  }

  // MARK: Storage

  /// Makes the SDK directory and gives its path, or nil when it does not
  /// exist. Runs on `work`.
  func prepareDirectory() -> String? {
    if directoryReady { return directory.path }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
          isDirectory.boolValue
    else { return nil }
    // The outbox, the session and the saved user stay on this device. A
    // backup restored on another device would send its events again, and
    // continue its session there.
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var backupTarget = directory
    try? backupTarget.setResourceValues(excluded)
    directoryReady = true
    return directory.path
  }

  // MARK: Device

  /// Main thread: it reads UIKit.
  func deviceInfo() -> String {
    let bundle = Bundle.main
    let screen = Self.currentScreen()
    var info: [String: Any] = [
      "brand": "Apple",
      "model": Self.modelIdentifier(),
      "osName": UIDevice.current.systemName == "iPadOS" ? "iPadOS" : "iOS",
      "osVersion": UIDevice.current.systemVersion,
      "appVersion": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
      "appBuild": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
      "bundleId": bundle.bundleIdentifier ?? "",
      "deviceType": UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile",
      // Points, which are the logical pixels of Flutter.
      "screenWidth": Double(screen.bounds.width),
      "screenHeight": Double(screen.bounds.height),
      "scale": Double(screen.scale),
      "locale": Locale.preferredLanguages.first ?? "",
    ]
    info["processStartMs"] = Self.processStartMs()
    return Self.json(info)
  }

  /// The screen of the first window scene. A scene has its screen before
  /// the first frame; the main screen is only the fallback.
  private static func currentScreen() -> UIScreen {
    for scene in UIApplication.shared.connectedScenes {
      if let windowScene = scene as? UIWindowScene { return windowScene.screen }
    }
    return UIScreen.main
  }

  /// "iPhone15,2". The simulator reports the model it simulates.
  static func modelIdentifier() -> String {
    if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
      return simulated
    }
    var system = utsname()
    uname(&system)
    let mirror = Mirror(reflecting: system.machine)
    return mirror.children.reduce(into: "") { result, element in
      if let value = element.value as? Int8, value != 0 {
        result.append(Character(UnicodeScalar(UInt8(bitPattern: value))))
      }
    }
  }

  /// Wall clock time the process started, or 0 when the system started the
  /// process early ("prewarming"); a start measured from then is not a
  /// launch the user waited for.
  static func processStartMs() -> Double {
    if ProcessInfo.processInfo.environment["ActivePrewarm"] == "1" { return 0 }
    var kinfo = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&mib, u_int(mib.count), &kinfo, &size, nil, 0) == 0 else { return 0 }
    let start = kinfo.kp_proc.p_un.__p_starttime
    return Double(start.tv_sec) * 1000 + Double(start.tv_usec) / 1000
  }

  // MARK: Watchdog, connectivity

  func startWatchdog(_ thresholdMs: Double) -> Bool {
    // Int(_:) traps on Infinity and NaN.
    let ms = thresholdMs.isFinite && thresholdMs > 0 ? min(thresholdMs, 60_000) : 2000
    // An app that iOS starts in the background (a push, a background
    // fetch) gets no didEnterBackground notification, so the watchdog
    // must read the state now. Flutter calls this on the main thread,
    // where the state can be read.
    let foreground: Bool? = Thread.isMainThread ? UIApplication.shared.applicationState != .background : nil
    lock.lock()
    defer { lock.unlock() }
    if let w = watchdog {
      w.configure(thresholdMs: ms, foreground: foreground)
      w.setEnabled(true)
    } else {
      let w = HangWatchdog(thresholdMs: ms, events: events, directory: directory)
      w.configure(thresholdMs: ms, foreground: foreground)
      w.start()
      watchdog = w
    }
    return true
  }

  /// The session is not sampled: its hangs would not be sent.
  func stopWatchdog() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    watchdog?.setEnabled(false)
    return true
  }

  func connectivity() -> String {
    lock.lock()
    defer { lock.unlock() }
    return connection
  }

  // MARK: Background task

  /// iOS suspends an app seconds after it leaves the screen. Dart sends its
  /// last events then, and keeps each request in the outbox until its
  /// answer arrives. An answer that arrives after the suspension is never
  /// read, so the next start sends the request again and the collector
  /// stores its events twice. A background task keeps the app running for
  /// `uploadWindow`, which these requests need. The task ends when Dart
  /// ends it, when iOS says that its time expires, or after
  /// `uploadWindow`, whichever comes first. Main thread.
  func beginBackgroundTask() -> Int {
    // The expiration handler needs the id, which is known only after the
    // call returns.
    let box = BackgroundTaskBox()
    let task = UIApplication.shared.beginBackgroundTask(withName: "ai.oodle.rum.upload") { [weak self] in
      // iOS ends the app when a task is still open at expiry.
      _ = self?.endBackgroundTask(box.id)
    }
    guard task != .invalid else { return -1 }
    let id = task.rawValue
    box.id = id
    backgroundTasks.insert(id)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.uploadWindow) { [weak self] in
      _ = self?.endBackgroundTask(id)
    }
    return id
  }

  /// Ends a task that `beginBackgroundTask` started, once. Another id is
  /// not the SDK's, and stays open. Main thread.
  func endBackgroundTask(_ id: Int) -> Bool {
    guard backgroundTasks.remove(id) != nil else { return false }
    UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: id))
    return true
  }
}

/// The id of one background task. iOS calls the expiration handler on the
/// main thread, and the id is set on the main thread before that.
private final class BackgroundTaskBox: @unchecked Sendable {
  var id = -1
}

// MARK: - Native events

final class NativeEventQueue {
  private let lock = NSLock()
  private var items: [[String: Any]] = []
  private let max = 50

  func add(_ event: [String: Any]) {
    lock.lock()
    if items.count >= max { items.removeFirst() }
    items.append(event)
    lock.unlock()
  }

  func drain() -> String {
    lock.lock()
    let out = items
    items.removeAll()
    lock.unlock()
    guard JSONSerialization.isValidJSONObject(out),
          let data = try? JSONSerialization.data(withJSONObject: out)
    else { return "[]" }
    return String(data: data, encoding: .utf8) ?? "[]"
  }
}

// MARK: - Hang watchdog

/// Sends a block to the main queue and waits for it to run. A main thread
/// that does not run it within the threshold is a hang. Flutter runs Dart
/// on the main thread, so a long Dart task is a hang too, as the user sees
/// it. The thread waits, and does not wake, while the app is in the
/// background or the session is not sampled.
final class HangWatchdog {
  private let events: NativeEventQueue
  private let pending: PendingHang
  private var thread: Thread?
  private let condition = NSCondition()
  // Guarded by `condition`.
  private var thresholdMs: Double
  private var enabled = true
  private var foreground = true
  /// Counts the moves to the background. A block sent just before iOS
  /// suspends the app runs only after the app comes back; the watchdog
  /// then sees the foreground again, and the time that the app was
  /// suspended looks like a hang. A stall during which this count changed
  /// is not recorded.
  private var pauses = 0

  init(thresholdMs: Double, events: NativeEventQueue, directory: URL) {
    self.thresholdMs = thresholdMs
    self.events = events
    // The name that OodleCrashReporter reads at the next start.
    pending = PendingHang(file: directory.appendingPathComponent("crash-hang.json"))
    let center = NotificationCenter.default
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
      self?.update {
        $0.foreground = false
        $0.pauses &+= 1
      }
      // iOS can end an app in the background at any time. That is not a hang.
      self?.pending.clear()
    }
    center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
      self?.update { $0.foreground = true }
    }
  }

  func setEnabled(_ on: Bool) {
    update { $0.enabled = on }
  }

  /// A new threshold, and the app state when the caller knows it.
  func configure(thresholdMs: Double, foreground: Bool?) {
    update {
      $0.thresholdMs = thresholdMs
      if let foreground = foreground {
        if $0.foreground && !foreground { $0.pauses &+= 1 }
        $0.foreground = foreground
      }
    }
  }

  private func update(_ change: (HangWatchdog) -> Void) {
    condition.lock()
    change(self)
    condition.signal()
    condition.unlock()
  }

  /// True when a stall that started at [epoch] is a hang the user saw.
  private func counts(since epoch: Int) -> Bool {
    condition.lock()
    defer { condition.unlock() }
    return enabled && foreground && pauses == epoch
  }

  func start() {
    let t = Thread { [weak self] in self?.run() }
    t.name = "oodle-rum-watchdog"
    t.qualityOfService = .utility
    t.start()
    thread = t
  }

  private func run() {
    while true {
      condition.lock()
      while !(enabled && foreground) { condition.wait() }
      let epoch = pauses
      let threshold = thresholdMs
      condition.unlock()
      let semaphore = DispatchSemaphore(value: 0)
      let postedAt = CACurrentMediaTime()
      let probe = pending.nextProbe()
      DispatchQueue.main.async { [pending] in
        // The main thread removes the record itself: iOS can suspend the app
        // before the watchdog thread runs again.
        pending.end(probe)
        semaphore.signal()
      }
      if semaphore.wait(timeout: .now() + .milliseconds(finiteInt(threshold))) == .timedOut {
        // The app can end before the main thread runs again, so the hang goes
        // to disk now. A debugger blocks the main thread on purpose.
        if counts(since: epoch) && !HangWatchdog.isDebugged() {
          let blockedMs = (CACurrentMediaTime() - postedAt) * 1000
          pending.record(probe, startedAt: OodleRumNative.nowMs() - finiteInt64(blockedMs))
        }
        // Still blocked: wait for the end so the event has the full duration.
        semaphore.wait()
        let blockedMs = (CACurrentMediaTime() - postedAt) * 1000
        // A stall in the background is the system's, not a hang the user saw.
        if counts(since: epoch) {
          events.add([
            "type": "app_hang",
            "timestamp": OodleRumNative.nowMs() - finiteInt64(blockedMs),
            "duration_ms": finiteInt64(blockedMs),
          ])
        }
      }
      Thread.sleep(forTimeInterval: 0.5)
    }
  }

  private static func isDebugged() -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0 else { return false }
    return info.kp_proc.p_flag & P_TRACED != 0
  }
}

/// The record on disk of a hang that has not ended. It is still there at the
/// next start only when the app ended while its main thread was blocked.
final class PendingHang {
  private let file: URL
  private let lock = NSLock()
  // Guarded by `lock`.
  private var probe = 0
  private var ended = 0
  private var written = false

  init(file: URL) {
    self.file = file
  }

  /// The number of the next block that the watchdog sends to the main queue.
  func nextProbe() -> Int {
    lock.lock()
    defer { lock.unlock() }
    probe &+= 1
    return probe
  }

  /// Writes the record, unless the block `number` ran in the meantime.
  func record(_ number: Int, startedAt: Int64) {
    lock.lock()
    defer { lock.unlock() }
    if ended == number { return }
    let hang: [String: Any] = [
      "timestamp": startedAt,
      "type": "AppHang",
      "message": "App hang: the app ended while its main thread was blocked",
      "stack": "",
      "source": "app_hang",
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: hang) else { return }
    written = (try? data.write(to: file, options: .atomic)) != nil
  }

  /// The block `number` ran on the main thread.
  func end(_ number: Int) {
    lock.lock()
    defer { lock.unlock() }
    ended = number
    removeLocked()
  }

  func clear() {
    lock.lock()
    defer { lock.unlock() }
    removeLocked()
  }

  private func removeLocked() {
    if !written { return }
    written = false
    try? FileManager.default.removeItem(at: file)
  }
}

// MARK: - Vitals

/// Memory and CPU statistics since the last collect(). Dart measures the
/// frames, from the frame timings of Flutter.
final class VitalsCollector: NSObject {
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var memSum: Double = 0
  private var memSamples = 0
  private var memMax: UInt64 = 0
  private var intervalStart = CACurrentMediaTime()
  private var cpuStart = VitalsCollector.cpuSeconds()
  // Main thread only.
  private var started = false
  private var foreground = true
  /// A DispatchSource must be resumed as often as it was suspended.
  private var timerRunning = false

  func start() {
    onMain {
      if self.started { return }
      self.started = true
      if self.timer == nil {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(self.pause), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(self.resume), name: UIApplication.willEnterForegroundNotification, object: nil)
        self.timer = self.makeMemoryTimer()
        self.foreground = UIApplication.shared.applicationState != .background
      }
      self.apply()
    }
  }

  /// A new timer source is suspended until its first resume().
  private func makeMemoryTimer() -> DispatchSourceTimer {
    let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    t.schedule(deadline: .now(), repeating: 1.0)
    t.setEventHandler { [weak self] in self?.sampleMemory() }
    return t
  }

  /// The session is not sampled: its vitals would not be sent.
  func stop() {
    onMain {
      self.started = false
      self.apply()
    }
  }

  private func onMain(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
  }

  /// Nothing is sent in the background: the memory timer would only wake
  /// the CPU.
  @objc private func pause() {
    foreground = false
    apply()
  }

  @objc private func resume() {
    foreground = true
    apply()
  }

  /// Runs the memory timer only when started and in the foreground. Main
  /// thread.
  private func apply() {
    let on = started && foreground
    if let t = timer, on != timerRunning {
      if on { t.resume() } else { t.suspend() }
      timerRunning = on
    }
  }

  private func sampleMemory() {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      // trap-free: a mach_msg_type_number_t (UInt32) fits in Int.
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return }
    let footprint = info.phys_footprint
    lock.lock()
    memSum += Double(footprint)
    memSamples += 1
    if footprint > memMax { memMax = footprint }
    lock.unlock()
  }

  /// User plus system CPU time of this process.
  static func cpuSeconds() -> Double {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
    let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    return user + system
  }

  func collect() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    let now = CACurrentMediaTime()
    let duration = now - intervalStart
    var out: [String: Any] = [:]
    if memSamples > 0 { out["memory_avg_bytes"] = finiteInt64(memSum / Double(memSamples)) }
    if memMax > 0 { out["memory_max_bytes"] = finiteInt64(Double(memMax)) }
    let cpu = Self.cpuSeconds()
    if cpu >= 0, cpuStart >= 0, duration > 0 {
      out["cpu_ms_per_sec"] = (cpu - cpuStart) * 1000 / duration
    }
    memSum = 0
    memSamples = 0
    memMax = 0
    intervalStart = now
    cpuStart = cpu
    return out
  }
}
