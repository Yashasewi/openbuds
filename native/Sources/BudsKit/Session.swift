import CoreBluetooth
import Foundation
import IOBluetooth
import Observation

public enum ConnectionIssue: Equatable, Sendable {
  case none
  case bluetoothUnauthorized
  case bluetoothOff
  case retrying
  case generic
}

public enum ConnectionStep: Int, Equatable, Sendable {
  case finding = 1
  case linking = 2
  case reading = 3
}

public nonisolated func summarizeWearing(_ wearing: [Part: WearState]) -> String? {
  let leftInEar = wearing[.left]?.inEar == true
  let rightInEar = wearing[.right]?.inEar == true
  if leftInEar && rightInEar { return "In both ears" }
  if leftInEar { return "Left in ear" }
  if rightInEar { return "Right in ear" }
  if wearing[.left]?.inCase == true && wearing[.right]?.inCase == true { return "In the case" }
  return nil
}

/// Local snapshot of the last connected pair so the standby panel keeps the user's earbuds and last battery visible.
public struct LastKnownBuds: Codable, Equatable, Sendable {
  public let pairId: String?
  public let productId: String?
  public let name: String
  public let left: Int?
  public let right: Int?
  public let chargingCase: Int?
  public let firmware: String?
  public let seenAt: Date

  public init(
    pairId: String? = nil,
    productId: String? = nil,
    name: String,
    left: Int?,
    right: Int?,
    chargingCase: Int?,
    firmware: String?,
    seenAt: Date
  ) {
    self.pairId = pairId
    self.productId = productId
    self.name = name
    self.left = left
    self.right = right
    self.chargingCase = chargingCase
    self.firmware = firmware
    self.seenAt = seenAt
  }

  /// Only inherit readings when both snapshots carry the same per-pair identifier.
  /// Legacy snapshots without a `pairId` never reuse cached readings across pairs.
  public func matches(pairId: String?) -> Bool {
    guard let stored = self.pairId, !stored.isEmpty,
      let pairId, !pairId.isEmpty
    else { return false }
    return stored.caseInsensitiveCompare(pairId) == .orderedSame
  }

  public func level(for part: Part) -> BatteryLevel? {
    let pct: Int? = switch part {
    case .left: left
    case .right: right
    case .chargingCase: chargingCase
    }
    return pct.map { BatteryLevel(percent: $0, charging: false) }
  }

  public var hasBattery: Bool {
    left != nil || right != nil || chargingCase != nil
  }
}

/// Swift port of app/src/lib/session.ts: one request at a time, replies matched by sequence,
/// live pushes applied to state, and every change verified by reading it back.
@MainActor
@Observable
public final class BudsSession {
  public enum Connection: Equatable {
    case searching
    case selecting
    case connecting(String)
    case connected(String)
    case unavailable(String)
  }

  public private(set) var connection: Connection = .searching
  public private(set) var connectionIssue: ConnectionIssue = .none
  public private(set) var connectionStep: ConnectionStep = .finding
  public private(set) var pausedByUser = false
  public private(set) var pairedName: String?
  public private(set) var pairedAudioConnected = false
  public private(set) var availableDevices: [ConnectedBudsDevice] = []
  public private(set) var activeDeviceID: UUID?
  public private(set) var activeBluetoothName: String?
  public private(set) var preferredDeviceID: UUID?
  public private(set) var switchingDevice = false
  public private(set) var lastKnown: LastKnownBuds?
  public private(set) var knownSnapshots: [UUID: LastKnownBuds] = [:]
  /// The allow-list in force: identity reads only until the product id has a profile (`ModelProfile.probe`).
  public private(set) var profile: ModelProfile = .probe
  /// Set for a product id with no profile; the session is then read-only.
  public private(set) var unsupported: UnsupportedInfo?
  public private(set) var battery: [Part: BatteryLevel] = [:]
  public private(set) var wearing: [Part: WearState] = [:]
  public private(set) var firmware: String?
  public private(set) var noise: NoiseState?
  public private(set) var smartLevel: NoiseMode?
  public private(set) var eq: Int?
  public private(set) var customPresets: [Preset] = []
  public private(set) var holdCycle: Set<HoldMode>?
  public private(set) var gestures: [GestureSlot] = []
  public private(set) var features: [UInt8: UInt8] = [:]
  public private(set) var devices: [HostDevice]?
  public private(set) var codec: Int?
  public private(set) var bass: Int?
  public private(set) var promptVolume: Int?
  public private(set) var golden: GoldenRecord?
  public private(set) var fit: FitResult?
  public private(set) var hearingNote: String?
  public private(set) var updatedAt: Date?
  public private(set) var busy = false
  public private(set) var lastError: String?

  public enum ChangeStatus: Equatable {
    case pending
    case done(String?)
    case failed(String)
  }
  /// Per-control status, keyed by the caller ("noise", "switch-6", "gesture-left-2", …).
  public private(set) var status: [String: ChangeStatus] = [:]

  public var isConnected: Bool { if case .connected = connection { true } else { false } }
  public var presets: [Preset] { profile.eqPresets + (profile.customEq ? customPresets : []) }
  public func isOn(_ s: Switch) -> Bool? { features[s.rawValue].map { $0 == 1 } }
  /// Offered by the earbuds' bitmap and allowed by the model's profile.
  public func supports(_ command: UInt16) -> Bool { (caps?.supports(command) ?? false) && profile.allows(command: command) }
  /// Hi-Res needs LHDC on this link; macOS only offers SBC and AAC.
  public var hiResAvailable: Bool { codec == 7 || codec == 8 }
  /// Lowest earbud level, for the menu-bar icon.
  public var lowestBud: Int? { [battery[.left]?.percent, battery[.right]?.percent].compactMap { $0 }.min() }
  /// True when another connected pair shares the active pair's Bluetooth name.
  public var isActiveNameDuplicate: Bool {
    guard let id = activeDeviceID, let active = availableDevices.first(where: { $0.id == id }) else { return false }
    return hasDuplicateBudsName(availableDevices, for: active)
  }
  /// Plain-English wear status for the popover header (Human Pattern).
  public var wearingSummary: String? {
    summarizeWearing(wearing)
  }

  public func lastKnown(for id: UUID) -> LastKnownBuds? {
    knownSnapshots[id]
  }

  public func isDuplicateName(_ candidate: ConnectedBudsDevice) -> Bool {
    hasDuplicateBudsName(availableDevices, for: candidate)
  }

  public func displayLabel(for candidate: ConnectedBudsDevice) -> String {
    if hasDuplicateBudsName(availableDevices, for: candidate) {
      return "\(candidate.name) \(candidate.shortTag)"
    }
    return candidate.name
  }

  @ObservationIgnored private let link = GATTLink()
  @ObservationIgnored private let watcher = DeviceWatcher()
  @ObservationIgnored private var device: IOBluetoothDevice?
  @ObservationIgnored private var framer = Framer()
  @ObservationIgnored private var caps: Capabilities?
  @ObservationIgnored private var sequence: UInt8 = 1
  @ObservationIgnored private var pending: [UInt32: CheckedContinuation<Bytes, Error>] = [:]
  @ObservationIgnored private var locked = false
  @ObservationIgnored private var lockWaiters: [CheckedContinuation<Void, Never>] = []
  @ObservationIgnored private var userDisconnected = false
  @ObservationIgnored private var connecting = false
  @ObservationIgnored private var connectionGeneration = 0
  @ObservationIgnored private var switchToken = 0
  @ObservationIgnored private var batteryTimer: DispatchWorkItem?
  @ObservationIgnored private var retryTimer: DispatchWorkItem?
  @ObservationIgnored private var subscribed: [UInt8] = []
  @ObservationIgnored private var fitWaiter: CheckedContinuation<FitResult, Error>?
  @ObservationIgnored private var statusTimers: [String: DispatchWorkItem] = [:]

  private static let lastKnownKey = "openbuds.lastKnownBuds"
  private static let knownSnapshotsKey = "openbuds.knownBudsByPair"
  private static let preferredDeviceKey = "openbuds.preferredDeviceID"

  public init() {
    if let data = UserDefaults.standard.data(forKey: Self.lastKnownKey),
       let saved = try? JSONDecoder().decode(LastKnownBuds.self, from: data)
    {
      lastKnown = saved
    }
    if let data = UserDefaults.standard.data(forKey: Self.knownSnapshotsKey),
       let raw = try? JSONDecoder().decode([String: LastKnownBuds].self, from: data)
    {
      var mapped: [UUID: LastKnownBuds] = [:]
      for (key, value) in raw {
        if let uuid = UUID(uuidString: key) { mapped[uuid] = value }
      }
      knownSnapshots = mapped
    }
    if let raw = UserDefaults.standard.string(forKey: Self.preferredDeviceKey),
       let uuid = UUID(uuidString: raw)
    {
      preferredDeviceID = uuid
    }
    link.onData = { [weak self] bytes in self?.received(bytes) }
    link.onClose = { [weak self] in
      guard let self else { return }
      self.closed(reason: "They reconnect by themselves when you take them out of the case.")
      Task { await self.recoverAfterDisconnect() }
    }
    watcher.onConnect = { [weak self] device in
      guard let self, RFCOMMLink.candidates().contains(where: { $0.addressString == device.addressString }) else { return }
      self.refreshPairedState()
      // Give the buds a moment to bring up their services after the baseband connects.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        MainActor.assumeIsolated {
          if self.isConnected {
            Task { await self.refreshAvailableDevices() }
          } else {
            self.autoConnect()
          }
        }
      }
    }
    watcher.onDisconnect = { [weak self] _ in
      guard let self else { return }
      self.refreshPairedState()
      Task { await self.handleClassicDisconnect() }
    }
  }

  public func start() {
    refreshPairedState()
    watcher.start()
    autoConnect()
  }

  private func refreshPairedState() {
    let candidates = RFCOMMLink.candidates()
    let connected = candidates.filter { $0.isConnected() }
    pairedName = connected.first?.name ?? candidates.first?.name
    pairedAudioConnected = !connected.isEmpty
    watcher.watchDisconnect(of: connected)
  }

  private func setPreferredDevice(_ id: UUID?) {
    preferredDeviceID = id
    if let id {
      UserDefaults.standard.set(id.uuidString, forKey: Self.preferredDeviceKey)
    } else {
      UserDefaults.standard.removeObject(forKey: Self.preferredDeviceKey)
    }
  }

  private func persistKnownSnapshots() {
    var raw: [String: LastKnownBuds] = [:]
    for (id, snapshot) in knownSnapshots {
      raw[id.uuidString] = snapshot
    }
    if let data = try? JSONEncoder().encode(raw) {
      UserDefaults.standard.set(data, forKey: Self.knownSnapshotsKey)
    }
  }

  private func recordLastKnown() {
    guard isConnected, unsupported == nil, profile.isKnown else { return }
    let pairId = activeDeviceID?.uuidString ?? device?.addressString
    let previous = activeDeviceID.flatMap { knownSnapshots[$0] }
      ?? lastKnown.flatMap { $0.matches(pairId: pairId) ? $0 : nil }
    let snapshot = LastKnownBuds(
      pairId: pairId,
      productId: profile.productId,
      name: profile.displayName,
      left: battery[.left]?.percent ?? previous?.left,
      right: battery[.right]?.percent ?? previous?.right,
      chargingCase: battery[.chargingCase]?.percent ?? previous?.chargingCase,
      firmware: firmware ?? previous?.firmware,
      seenAt: Date()
    )
    lastKnown = snapshot
    if let activeDeviceID {
      knownSnapshots[activeDeviceID] = snapshot
      persistKnownSnapshots()
    }
    if let data = try? JSONEncoder().encode(snapshot) {
      UserDefaults.standard.set(data, forKey: Self.lastKnownKey)
    }
  }

  private func autoConnect() {
    guard !userDisconnected else { return }
    Task { await attempt(retrying: false, userInitiated: false) }
  }

  public func clearError() {
    lastError = nil
  }

  public func connect() async {
    userDisconnected = false
    pausedByUser = false
    await attempt(retrying: false, userInitiated: true)
  }

  /// Connects directly to a specific connected peripheral UUID, cleanly switching if another pair is active.
  public func selectDevice(_ id: UUID) async {
    if isConnected, activeDeviceID == id { return }
    let (generation, token) = beginDeviceSwitch(to: id)
    defer { finishDeviceSwitch(token: token) }
    await attempt(retrying: false, explicitID: id, userInitiated: true, supersedingGeneration: generation)
  }

  @discardableResult
  func advanceConnectionGeneration() -> Int {
    connectionGeneration += 1
    return connectionGeneration
  }

  /// Supersedes any in-flight connect, `refresh()`, `subscribeEvents()`, or delayed battery read
  /// and tears down an active session so the replacement attempt can take ownership immediately.
  @discardableResult
  func beginDeviceSwitch(to id: UUID) -> (generation: Int, switchToken: Int) {
    setPreferredDevice(id)
    userDisconnected = false
    pausedByUser = false
    retryTimer?.cancel()
    let hadSession = isConnected || connecting
    let generation = advanceConnectionGeneration()
    switchToken += 1
    let token = switchToken
    switchingDevice = true
    if hadSession {
      recordLastKnown()
      batteryTimer?.cancel()
      failPending()
      link.close()
      device = nil
      activeDeviceID = nil
      activeBluetoothName = nil
      resetDeviceState()
      connection = .searching
      connecting = false
    }
    return (generation, token)
  }

  func finishDeviceSwitch(token: Int) {
    if switchToken == token {
      switchingDevice = false
    }
  }

  /// Refreshes the list of currently connected earbuds without interrupting an active connection.
  public func refreshAvailableDevices() async {
    refreshPairedState()
    guard Self.currentBluetoothIssue() == nil else {
      availableDevices = []
      return
    }
    guard pairedAudioConnected || CBManager.authorization == .allowedAlways || isConnected || connection == .selecting else {
      availableDevices = []
      return
    }
    guard let found = try? await link.connectedDevices() else { return }
    availableDevices = found

    if isConnected, let activeID = activeDeviceID, !found.contains(where: { $0.id == activeID }) {
      retryTimer?.cancel()
      link.close()
      closed(reason: "They reconnect by themselves when you take them out of the case.")
      await recoverAfterDisconnect()
      return
    }

    if connection == .selecting, !userDisconnected {
      if found.count == 1, let only = found.first {
        await attempt(retrying: false, explicitID: only.id, userInitiated: false)
      } else if found.isEmpty {
        connectionIssue = .none
        connectionStep = .finding
        connection = .unavailable("Connect your OnePlus earbuds to this Mac in Bluetooth settings.")
      }
    }
  }

  private func handleClassicDisconnect() async {
    if isConnected, let activeID = activeDeviceID {
      // Only tear down the active GATT link if the active peripheral itself disappeared.
      if let found = try? await link.connectedDevices() {
        availableDevices = found
        if found.contains(where: { $0.id == activeID }) {
          return
        }
      }
      retryTimer?.cancel()
      link.close()
      closed(reason: "They reconnect by themselves when you take them out of the case.")
      await recoverAfterDisconnect()
      return
    }
    if connection == .selecting || connecting {
      await refreshAvailableDevices()
    }
  }

  private func recoverAfterDisconnect() async {
    guard !userDisconnected, !switchingDevice else { return }
    guard let found = try? await link.connectedDevices() else { return }
    availableDevices = found
    if found.count == 1, let remaining = found.first {
      await attempt(retrying: false, explicitID: remaining.id, userInitiated: false)
    } else if found.count > 1 {
      connectionIssue = .none
      connectionStep = .finding
      connection = .selecting
    }
  }

  nonisolated static func issue(for error: Error) -> ConnectionIssue {
    if let gatt = error as? GATTError {
      switch gatt {
      case .unauthorized: return .bluetoothUnauthorized
      case .poweredOff: return .bluetoothOff
      default: return gatt.retries ? .retrying : .generic
      }
    }
    return .generic
  }

  private static func currentBluetoothIssue() -> (issue: ConnectionIssue, message: String)? {
    switch CBManager.authorization {
    case .denied, .restricted:
      return (.bluetoothUnauthorized, GATTError.unauthorized.localizedDescription)
    default:
      break
    }
    if let controller = IOBluetoothHostController.default(),
       controller.powerState == kBluetoothHCIPowerStateOFF
    {
      return (.bluetoothOff, GATTError.poweredOff.localizedDescription)
    }
    return nil
  }

  /// A retry keeps the last error on screen instead of flashing "Connecting" every few seconds.
  private func attempt(
    retrying: Bool,
    explicitID: UUID? = nil,
    userInitiated: Bool = false,
    supersedingGeneration: Int? = nil
  ) async {
    let generation: Int
    if let supersedingGeneration {
      guard connectionGeneration == supersedingGeneration, !userDisconnected else { return }
      generation = supersedingGeneration
    } else {
      guard !isConnected, !connecting, !userDisconnected else { return }
      generation = advanceConnectionGeneration()
    }
    retryTimer?.cancel()
    refreshPairedState()
    connectionStep = .finding
    if !retrying { connectionIssue = .none }

    if let radio = Self.currentBluetoothIssue() {
      availableDevices = []
      connectionIssue = radio.issue
      connection = .unavailable(radio.message)
      return
    }

    // Avoid triggering a macOS Bluetooth permission prompt on first launch when no paired buds are connected yet.
    if !pairedAudioConnected, CBManager.authorization == .notDetermined, explicitID == nil, !userInitiated {
      availableDevices = []
      connectionStep = .finding
      connectionIssue = .none
      connection = .unavailable("Connect your OnePlus earbuds to this Mac in Bluetooth settings.")
      return
    }

    let found: [ConnectedBudsDevice]
    do {
      found = try await link.connectedDevices()
    } catch {
      guard connectionGeneration == generation, !userDisconnected else { return }
      availableDevices = []
      connectionIssue = Self.issue(for: error)
      connection = .unavailable(error.localizedDescription)
      if (error as? GATTError)?.retries == true { scheduleRetry() }
      return
    }

    guard connectionGeneration == generation, !userDisconnected else { return }
    availableDevices = found
    let selection = resolveBudsSelection(available: found, explicitID: explicitID, preferredID: preferredDeviceID)

    switch selection {
    case .none:
      if pairedAudioConnected {
        connectionStep = .finding
        connectionIssue = .retrying
        connection = .unavailable(GATTError.notFound.localizedDescription)
        scheduleRetry()
      } else {
        connectionStep = .finding
        connectionIssue = .none
        connection = .unavailable("Connect your OnePlus earbuds to this Mac in Bluetooth settings.")
      }
      return

    case .choose:
      connectionIssue = .none
      connectionStep = .finding
      connection = .selecting
      return

    case .connect(let picked):
      await connectPeripheral(picked, retrying: retrying, generation: generation)
    }
  }

  private func connectPeripheral(_ picked: ConnectedBudsDevice, retrying: Bool, generation: Int) async {
    guard connectionGeneration == generation else { return }
    connecting = true
    defer {
      if connectionGeneration == generation {
        connecting = false
      }
    }
    let label = displayLabel(for: picked)
    if !retrying { connection = .connecting(label) }
    lastError = nil
    do {
      // GATT, not RFCOMM: channel 15 allows one program per Mac, and the website uses it.
      connectionStep = .linking
      try await link.connect(peripheralID: picked.id)
      guard connectionGeneration == generation else { return }
      connectionStep = .reading
      activeDeviceID = picked.id
      activeBluetoothName = picked.name
      setPreferredDevice(picked.id)
      let connectedClassic = RFCOMMLink.candidates().filter { $0.isConnected() }
      let exactClassic = connectedClassic.filter { $0.name == picked.name }
      device = exactClassic.count == 1 ? exactClassic.first : nil
      watcher.watchDisconnect(of: connectedClassic)
      framer = Framer()
      resetDeviceState()
      let capabilitiesReply = try await query(0x0100)
      guard connectionGeneration == generation else { return }
      caps = try decodeCapabilities(capabilitiesReply)
      let modelReply = try await query(0x0103)
      guard connectionGeneration == generation else { return }
      let model = try decodeModel(modelReply)
      guard let known = ModelProfile.profile(for: model) else {
        // No profile, no setting changes: read the identity and show a report the owner can send us.
        // A disconnect during the reads goes to the catch below instead of showing Connected.
        try await diagnose(model: model, bitmap: caps?.bitmap ?? [], generation: generation)
        guard connectionGeneration == generation, activeDeviceID != nil else { throw BudsError.disconnected }
        connectionIssue = .none
        connection = .connected(picked.name)
        return
      }
      profile = known
      connectionIssue = .none
      connection = .connected(picked.name)
      await refresh(generation: generation)
      guard connectionGeneration == generation else { return }
      try? await subscribeEvents(generation: generation)
    } catch {
      guard connectionGeneration == generation else { return }
      link.close()
      failPending()
      activeDeviceID = nil
      activeBluetoothName = nil
      device = nil
      guard !userDisconnected else { return }
      connectionIssue = Self.issue(for: error)
      connection = .unavailable(error.localizedDescription)
      // Right after the buds connect, their GATT service can lag behind the audio link,
      // and nothing else would prompt another attempt.
      if (error as? GATTError)?.retries == true { scheduleRetry() }
    }
  }

  /// Replies from the identity allow-list only; a failed read just leaves a gap, but a
  /// disconnect is passed up so the session doesn't claim to be connected.
  private func diagnose(model: String, bitmap: Bytes, generation: Int) async throws {
    var info = UnsupportedInfo(productId: model, bitmap: bitmap)
    if let p = try await optionalRead(0x0105), connectionGeneration == generation { info.firmware = try? decodeFirmware(p) }
    if let p = try await optionalRead(0x0200), connectionGeneration == generation, p.count > 2 { info.offeredEvents = Array(p[2...]) }
    let featureReply = try await optionalRead(0x010D, profile.featurePayload)
    guard connectionGeneration == generation else { throw BudsError.disconnected }
    info.features = featureReply
    firmware = info.firmware
    unsupported = info
  }

  private func optionalRead(_ command: UInt16, _ payload: Bytes = []) async throws -> Bytes? {
    do { return try await query(command, payload) } catch BudsError.disconnected { throw BudsError.disconnected } catch { return nil }
  }

  private func scheduleRetry() {
    retryTimer?.cancel()
    connectionIssue = .retrying
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        Task { await self.attempt(retrying: true) }
      }
    }
    retryTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
  }

  public func disconnect() {
    recordLastKnown()
    _ = advanceConnectionGeneration()
    switchToken += 1
    userDisconnected = true
    pausedByUser = true
    switchingDevice = false
    retryTimer?.cancel()
    link.close()
    refreshPairedState()
    connectionIssue = .none
    connectionStep = .finding
    closed(reason: "You disconnected them. Click Connect to reconnect.")
  }

  private func closed(reason: String) {
    guard isConnected || connecting else { return }
    recordLastKnown()
    _ = advanceConnectionGeneration()
    connecting = false
    batteryTimer?.cancel()
    failPending()
    device = nil
    activeDeviceID = nil
    activeBluetoothName = nil
    resetDeviceState()
    connectionIssue = .none
    connectionStep = .finding
    connection = .unavailable(reason)
  }

  /// Clears everything learned from the last pair, so switching models in one app session
  /// (Buds 4, then Buds 3 or an unknown id) never shows the previous pair's values.
  private func resetDeviceState() {
    profile = .probe
    unsupported = nil
    caps = nil
    battery = [:]
    wearing = [:]
    firmware = nil
    noise = nil
    smartLevel = nil
    eq = nil
    customPresets = []
    holdCycle = nil
    gestures = []
    features = [:]
    devices = nil
    codec = nil
    bass = nil
    promptVolume = nil
    golden = nil
    fit = nil
    hearingNote = nil
    subscribed = []
    updatedAt = nil
    status = [:]
    statusTimers.values.forEach { $0.cancel() }
    statusTimers = [:]
  }

  private func failPending() {
    let waiting = pending
    pending = [:]
    waiting.values.forEach { $0.resume(throwing: BudsError.disconnected) }
    fitWaiter?.resume(throwing: BudsError.disconnected)
    fitWaiter = nil
  }

  // MARK: Requests

  private func lock() async {
    if !locked { locked = true; return }
    await withCheckedContinuation { lockWaiters.append($0) }
  }
  private func unlock() {
    if lockWaiters.isEmpty { locked = false } else { lockWaiters.removeFirst().resume() }
  }

  func query(_ command: UInt16, _ payload: Bytes = [], timeout: Double = 3.5) async throws -> Bytes {
    await lock()
    defer { unlock() }
    let seq = sequence
    sequence = seq == 254 ? 1 : seq + 1
    let bytes = try encode(command, seq, payload, for: profile)
    let key = UInt32(command | 0x8000) << 8 | UInt32(seq)
    let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bytes, Error>) in
      pending[key] = continuation
      do { try link.write(bytes) } catch {
        pending.removeValue(forKey: key)?.resume(throwing: error)
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        MainActor.assumeIsolated {
          guard let continuation = self.pending.removeValue(forKey: key) else { return }
          // A frame CoreBluetooth never took is a send failure, not a silent earbud.
          continuation.resume(throwing: self.link.drop(bytes) ? GATTError.notSent(bytes.count) : BudsError.timeout(command))
        }
      }
    }
    try? await Task.sleep(for: .milliseconds(150))
    return reply
  }

  public func refresh() async {
    await refresh(generation: connectionGeneration)
  }

  private func refresh(generation: Int) async {
    func isCurrent() -> Bool { isConnected && connectionGeneration == generation }
    guard isCurrent() else { return }
    if let p = try? await query(0x0106), isCurrent(), (try? requireSuccess(p, 2)) != nil, let b = decodeBattery(p, status: true) { battery = b }
    guard isCurrent() else { return }
    if supports(0x0105), let v = try? decodeFirmware(try await query(0x0105)), isCurrent() { firmware = v }
    guard isCurrent() else { return }
    if supports(0x0109), let p = try? await query(0x0109), isCurrent(), let w = decodeWearing(p) { wearing = w }
    guard isCurrent() else { return }
    // The model's allow-list decides, not just the bitmap: e.g. no hold-cycle read on a model without one.
    if supports(0x010C) {
      if profile.allows(0x010C, [1, 1]), let v = try? decodeNoise(try await query(0x010C, [1, 1])), isCurrent() { noise = v }
      guard isCurrent() else { return }
      if profile.allows(0x010C, [4, 1]), let v = try? decodeSmartLevel(try await query(0x010C, [4, 1])), isCurrent() { smartLevel = v }
      guard isCurrent() else { return }
      if profile.allows(0x010C, [2, 1]), let v = try? decodeHoldCycle(try await query(0x010C, [2, 1])), isCurrent() { holdCycle = v }
    }
    guard isCurrent() else { return }
    if supports(0x010F), let v = try? decodeByte(try await query(0x010F)), isCurrent() { eq = v }
    guard isCurrent() else { return }
    if supports(0x0122), let v = try? decodeCustomPresets(try await query(0x0122)), isCurrent() { customPresets = v }
    guard isCurrent() else { return }
    if supports(0x0108), let v = try? decodeGestures(try await query(0x0108)), isCurrent() { gestures = v }
    guard isCurrent() else { return }
    if let v = try? decodeFeatures(try await query(0x010D, profile.featurePayload)), isCurrent() { features = v }
    guard isCurrent() else { return }
    if supports(0x0112), let v = try? decodeDevices(try await query(0x0112)), isCurrent() { devices = v }
    guard isCurrent() else { return }
    if supports(0x0114), let v = try? decodeByte(try await query(0x0114)), isCurrent() { codec = v }
    guard isCurrent() else { return }
    if supports(0x0124), let v = try? decodeBass(try await query(0x0124)), isCurrent() { bass = v }
    guard isCurrent() else { return }
    if supports(0x0130), let v = try? decodeByte(try await query(0x0130)), isCurrent() { promptVolume = v }
    guard isCurrent() else { return }
    if supports(0x0115), let p = try? await query(0x0115), isCurrent() { golden = decodeGolden(p) }
    guard isCurrent() else { return }
    updatedAt = Date()
    recordLastKnown()
  }

  private func subscribeEvents(generation: Int) async throws {
    guard isConnected, connectionGeneration == generation else { return }
    let p = try await query(0x0200)
    guard isConnected, connectionGeneration == generation else { return }
    try requireSuccess(p, 2)
    guard p.count == Int(p[1]) + 2 else { return }
    var wanted: [UInt8] = [1, 2, 3]
    if supports(0x0405) { wanted.append(4) }
    if supports(0x040D) { wanted.append(8) }
    let ids = wanted.filter { p[2...].contains($0) }
    if !ids.isEmpty, supports(0x0205) {
      _ = try await query(0x0205, [UInt8(ids.count)] + ids)
      guard isConnected, connectionGeneration == generation else { return }
      subscribed = ids
    }
  }

  // MARK: Incoming

  private func received(_ bytes: Bytes) {
    for frame in framer.push(bytes) { handle(frame) }
  }

  private func handle(_ frame: Frame) {
    if let continuation = pending.removeValue(forKey: UInt32(frame.command) << 8 | UInt32(frame.sequence)) {
      continuation.resume(returning: frame.payload)
      return
    }
    let p = frame.payload
    // The buds drop the link if this goes unanswered (Nord Buds 3 Pro, QuickBuds docs/PROTOCOL.md:474-477 [CAPTURE]), so every model gets it.
    if frame.command == 0x0500 {
      // The buds ask for the time; the phone answers 00 <unix seconds u32 LE> (QuickBuds docs/PROTOCOL.md:483, [CAPTURE]).
      let now = UInt32(Date().timeIntervalSince1970)
      if let bytes = try? encode(0x8500, frame.sequence, timePayload(now), for: profile) { try? link.write(bytes) }
      return
    }
    guard profile.isKnown else { return }
    switch frame.command {
    case 0x0204 where p.first == 1:
      if let b = decodeBattery(Array(p.dropFirst()), status: false) {
        battery.merge(b) { $1 }
        recordLastKnown()
      }
    case 0x0204 where p.first == 2:
      guard let w = decodeWearing(Array(p.dropFirst())) else { return }
      let wasVisible = caseVisible(wearing)
      wearing.merge(w) { $1 }
      // The case reports battery only with its lid open, and opening it does not always push a battery event.
      if caseVisible(wearing) && !wasVisible { rereadBatterySoon() }
    case 0x0204 where p.first == 3 && p.count >= 4:
      let status: Bytes = [0] + p.dropFirst()
      if p[1] == 1, p[2] == 1, let v = try? decodeNoise(status) { noise = v }
      if p[1] == 4, p[2] == 1, let v = try? decodeSmartLevel(status) { smartLevel = v }
      if !profile.holdModes.isEmpty, p[1] == 2, p[2] == 1, let v = try? decodeHoldCycle(status) { holdCycle = v }
    case 0x0204 where p.first == 4:
      let result = decodeFit(Array(p.dropFirst()))
      fit = result
      fitWaiter?.resume(returning: result)
      fitWaiter = nil
    case 0x0204 where p.first == 5 && p.count == 2 && profile.switchesReadable.contains(Switch.gameMode.rawValue):
      features[Switch.gameMode.rawValue] = p[1]
    case 0x0204 where p.first == 8 && p.count >= 3:
      hearingNote = [5: "An earbud is out of your ear. Put it back to continue.", 6: "Earbud back in. Continue.",
        7: "The test timed out. Cancel and start again."][Int(p[2])]
    case 0x0504 where p.count == 1:
      eq = Int(p[0])
    default:
      break
    }
  }

  private func caseVisible(_ w: [Part: WearState]) -> Bool {
    w[.chargingCase]?.lidOpen == true || [Part.left, .right].contains { w[$0]?.inCase == true && w[$0]?.lidOpen == true }
  }

  nonisolated static func shouldApplyDelayedBattery(
    isConnected: Bool,
    currentGeneration: Int,
    expectedGeneration: Int,
    activeDeviceID: UUID?,
    expectedOwner: UUID?
  ) -> Bool {
    isConnected && currentGeneration == expectedGeneration && activeDeviceID == expectedOwner
  }

  @discardableResult
  func applyDelayedBattery(_ reading: [Part: BatteryLevel], generation: Int, owner: UUID?) -> Bool {
    guard Self.shouldApplyDelayedBattery(
      isConnected: isConnected,
      currentGeneration: connectionGeneration,
      expectedGeneration: generation,
      activeDeviceID: activeDeviceID,
      expectedOwner: owner
    ) else { return false }
    battery = reading
    recordLastKnown()
    return true
  }

  private func rereadBatterySoon() {
    batteryTimer?.cancel()
    let generation = connectionGeneration
    let owner = activeDeviceID
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        guard let self,
              self.isConnected,
              self.connectionGeneration == generation,
              self.activeDeviceID == owner
        else { return }
        Task {
          if let p = try? await self.query(0x0106),
             let b = decodeBattery(p, status: true)
          {
            self.applyDelayedBattery(b, generation: generation, owner: owner)
          }
        }
      }
    }
    batteryTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
  }

  // MARK: Changes

  private func setStatus(_ key: String, _ value: ChangeStatus?, clearAfter seconds: Double? = nil) {
    statusTimers[key]?.cancel()
    status[key] = value
    guard let seconds else { return }
    let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.status[key] = nil } }
    statusTimers[key] = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  /// Runs one change at a time and records its outcome under `key`.
  @discardableResult
  private func run<T>(_ key: String, success: String? = nil, _ work: () async throws -> T) async -> T? {
    guard isConnected, !busy else { return nil }
    busy = true
    lastError = nil
    setStatus(key, .pending)
    defer { busy = false }
    do {
      let result = try await work()
      setStatus(key, .done(success), clearAfter: success == nil ? 2 : 6)
      return result
    } catch {
      lastError = error.localizedDescription
      setStatus(key, .failed(error.localizedDescription), clearAfter: 9)
      return nil
    }
  }

  private func send(_ name: String, _ command: UInt16, _ payload: Bytes) async throws {
    guard supports(command) else { throw BudsError.notOffered(name) }
    try acknowledged(command, try await query(command, payload))
  }

  /// Sends a change, then reads it back: an acknowledgement alone does not prove a write took.
  private func write(_ name: String, _ command: UInt16, _ payload: Bytes, verify: () async throws -> Bool) async throws {
    try await send(name, command, payload)
    guard try await verify() else { throw BudsError.unverified(name) }
  }

  private func rereadFeatures() async throws -> [UInt8: UInt8] {
    let value = try decodeFeatures(try await query(0x010D, profile.featurePayload))
    features = value
    return value
  }
  private func rereadGestures() async throws -> [GestureSlot] {
    let value = try decodeGestures(try await query(0x0108))
    gestures = value
    return value
  }
  private func rereadPresets() async throws -> [Preset] {
    let value = try decodeCustomPresets(try await query(0x0122))
    customPresets = value
    return value
  }

  public func setNoise(_ mode: NoiseMode) async {
    await run("noise") {
      guard profile.noiseModes.contains(mode) else { throw BudsError.notOffered("\(mode.rawValue.capitalized) on \(profile.displayName)") }
      try await write("Noise control", 0x0404, noisePayload(mode)) {
        let state = try decodeNoise(try await query(0x010C, [1, 1]))
        noise = state
        if mode == .smart || mode == .anc, profile.allows(0x010C, [4, 1]) {
          smartLevel = try? decodeSmartLevel(try await query(0x010C, [4, 1]))
        }
        return mode.reports.contains(state.raw)
      }
    }
  }

  public func setEq(_ id: Int) async {
    await run("eq") {
      guard presets.contains(where: { $0.id == id }) else { throw BudsError.notOffered("Equalizer preset \(id)") }
      try await write("Equalizer", 0x0406, [UInt8(id)]) {
        let value = try decodeByte(try await query(0x010F))
        eq = value
        return value == id
      }
    }
  }

  @discardableResult
  public func setSwitch(_ s: Switch, _ on: Bool) async -> Bool {
    let key = "switch-\(s.rawValue)"
    guard isConnected, !busy else {
      if isConnected {
        setStatus(key, .failed("Another change is still in progress. Try again."), clearAfter: 4)
      }
      return false
    }
    await run(key) {
      guard profile.switchesWritable.contains(s.rawValue) else { throw BudsError.notOffered("Changing \(s.title) on \(profile.displayName)") }
      if s == .hiRes, !hiResAvailable {
        throw BudsError.notOffered("Hi-Res audio over \(codec.flatMap { codecNames[$0] } ?? "this codec")")
      }
      try await write(s.title, 0x0403, [s.rawValue, on ? 1 : 0]) { try await rereadFeatures()[s.rawValue] == (on ? 1 : 0) }
      if s == .dualConnection {
        // The phone sends this state frame after every toggle (frame captured in QuickBuds docs/PROTOCOL.md:886; the flag meanings are unverified). Observed behavior; TODO: re-verify with a capture.
        try await send("Dual connection follow-up", 0x0413, [8, 0, on ? 0 : 1])
        devices = try? decodeDevices(try await query(0x0112))
      }
    }
    return true
  }

  public func setHoldCycle(_ modes: Set<HoldMode>) async {
    await run("holdCycle") {
      guard !profile.holdModes.isEmpty else { throw BudsError.notOffered("Touch-and-hold cycle on \(profile.displayName)") }
      guard !modes.isEmpty else { throw BudsError.notOffered("An empty touch-and-hold cycle") }
      try await write("Touch-and-hold cycle", 0x0404, holdCyclePayload(modes)) {
        let value = try decodeHoldCycle(try await query(0x010C, [2, 1]))
        holdCycle = value
        return value == modes
      }
    }
  }

  public func setGesture(_ ear: Ear, action: UInt8, function: UInt8) async {
    await run("gesture-\(ear.rawValue)-\(action)") {
      try await write("\(ear.title) \(Gestures.actions[action] ?? "gesture")", 0x0401,
        try gestureTablePayload(profile, gestures, ear: ear, action: action, function: function)) {
        let slots = try await rereadGestures().filter { $0.device == ear.rawValue && $0.action == action && $0.button != 6 }
        return !slots.isEmpty && slots.allSatisfy { $0.function == function }
      }
    }
  }

  public func setCallGesture(action: UInt8, function: UInt8) async {
    await run("call-\(action)") {
      try await write("Call control", 0x0401, try callGesturePayload(profile, action: action, function: function)) {
        let slots = try await rereadGestures().filter { $0.button == 6 && $0.action == action }
        return !slots.isEmpty && slots.allSatisfy { $0.function == function }
      }
    }
  }

  public func savePreset(_ preset: Preset, isNew: Bool) async {
    await run("preset", success: "\(preset.name) \(isNew ? "created" : "saved") and confirmed") {
      if isNew {
        guard customPresets.count < eqMaxCustom else { throw BudsError.notOffered("More than \(eqMaxCustom) custom presets") }
        // Ids are renumbered after create/delete, so the new preset is found by name among unseen ids.
        let before = Set(customPresets.map(\.id))
        try await write("Create \(preset.name)", 0x0418, customEqPayload(.create, preset)) {
          try await rereadPresets().contains { !before.contains($0.id) && $0.name == preset.name }
        }
      } else {
        try await write("Save \(preset.name)", 0x0418, customEqPayload(.save, preset)) {
          try await rereadPresets().contains { $0.id == preset.id && $0.name == preset.name && $0.bands.map(\.gain) == preset.bands.map(\.gain) }
        }
      }
      eq = try? decodeByte(try await query(0x010F))
    }
  }

  public func deletePreset(_ preset: Preset) async {
    await run("preset", success: "\(preset.name) deleted") {
      let remaining = customPresets.filter { $0.id != preset.id }.count
      try await write("Delete \(preset.name)", 0x0418, customEqPayload(.delete, preset)) {
        let list = try await rereadPresets()
        return list.count == remaining && !list.contains { $0.id == preset.id && $0.name == preset.name }
      }
      eq = try? decodeByte(try await query(0x010F))
    }
  }

  public func setBass(_ level: Int) async {
    await run("bass") {
      try await write("BassWave strength", 0x041B, bassPayload(level)) {
        let value = try decodeBass(try await query(0x0124))
        bass = value
        return value == level
      }
    }
  }

  /// Every prompt-volume write plays a prompt in the ears.
  public func setPromptVolume(_ level: Int) async {
    await run("promptVolume") {
      try await write("Prompt volume", 0x0427, [UInt8(level)]) {
        let value = try decodeByte(try await query(0x0130))
        promptVolume = value
        return value == level
      }
    }
  }

  // MARK: Tools (no persistent state; only the acknowledgement can be checked)

  public func findEarbuds(_ on: Bool) async -> Bool {
    await run("find", success: on ? "Ringing. Stop when you find them." : "Stopped ringing") {
      try await send(on ? "Ring earbuds" : "Stop ringing", 0x0400, [on ? 1 : 0])
    } != nil
  }

  public func fitTest() async {
    await run("fit", success: "Fit check finished") {
      guard subscribed.contains(4) else { throw BudsError.notOffered("Fit-test results") }
      let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FitResult, Error>) in
        fitWaiter = continuation
        Task {
          do { try await send("Fit test", 0x0405, [1]) } catch {
            fitWaiter?.resume(throwing: error)
            fitWaiter = nil
          }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
          MainActor.assumeIsolated {
            self.fitWaiter?.resume(throwing: BudsError.unrecognized("no fit result in time"))
            self.fitWaiter = nil
          }
        }
      }
      try? await send("Fit test stop", 0x0405, [0])
      fit = result
    }
  }

  public func startHearingTest() async throws {
    hearingNote = nil
    try await send("Hearing test", 0x040D, [2, 1])
  }
  public func playTone(step: Int, level: Int) async {
    do {
      try await send("Stop tone", 0x040E, [4])
      try await send("Tone", 0x040E, tonePayload(side: step < 6 ? 1 : 2, frequency: UInt8(step % 6 + 1), value: hearingStops[level]))
    } catch {
      hearingNote = error.localizedDescription
    }
  }
  public func endHearingTest() async {
    guard isConnected else { return }
    try? await send("Stop tone", 0x040E, [4])
    try? await send("Hearing test stop", 0x040D, [2, 0])
  }

  /// Golden Sound apply order: read the filter (gives the enhance type), restore id, record, then the switch on. QuickBuds's apply sequence (docs/PROTOCOL.md section 20) gives restore, record, switch on; the leading filter read is observed behavior; TODO: re-verify with a capture.
  public func applyHearing(levels: [Int]) async {
    await run("hearing", success: "Golden Sound profile applied and confirmed") {
      guard levels.count == 12, supports(0x0116) else { throw BudsError.notOffered("Golden Sound") }
      let values = levels.map { hearingSnap(hearingStops[$0]) }
      let uid = UInt32.random(in: 1...UInt32.max)
      let name = Date().formatted(.verbatim("\(year: .defaultDigits)/\(month: .twoDigits)/\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)", timeZone: .current, calendar: .current))
      let type = try hearingEnhanceType(try await query(0x0116, hearingFilterPayload(uid: uid, values: values)))
      if type > 0 { try await send("Golden Sound restore", 0x0411, [1, 1, 1, 0, type]) }
      try await write("Golden Sound profile", 0x040E, hearingRecordPayload(uid: uid, name: name, values: values)) {
        let record = decodeGolden(try await query(0x0115))
        golden = record
        return record?.uid == uid && record?.values == values
      }
      try await write("Golden Sound", 0x0403, [Switch.goldenSound.rawValue, 1]) { try await rereadFeatures()[Switch.goldenSound.rawValue] == 1 }
    }
  }
}

