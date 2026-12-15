// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import AppKit
import Observation
import os

/// Runs this Mac as the one you work on: creates the extended display and streams it to a receiver.
@MainActor
@Observable
final class SenderSession {
	/// What the sender is doing.
	enum Status: Equatable {
		case stopped
		case starting
		case needsPermission
		case waitingForCable
		case searching
		case connecting(String)
		case connected(String)
		case failed(String)
	}

	private(set) var status: Status = .stopped
	private(set) var receivers: [String] = []
	private(set) var displayDescription = "Off"
	/// Refresh rate of the virtual display, while it exists.
	private(set) var refreshRate: Int?
	private(set) var stats = SenderSnapshot()
	private(set) var lastError: String?
	private(set) var recordingURL: URL?
	/// True while Develop › Record Frame Timing is recording.
	private(set) var isRecordingTiming = false
	/// True while keyboard and trackpad sharing is on but this Mac has not been allowed to accept
	/// the other Mac's input (Privacy & Security › Accessibility).
	private(set) var inputNeedsPermission = false

	/// Whether Develop › Record Frame Timing can start: connected and not already recording.
	var canRecordTiming: Bool {
		guard case .connected = status else { return false }
		return !isRecordingTiming
	}

	/// Receiver to prefer when several are visible; remembered across launches.
	var preferredReceiver: String? {
		didSet { UserDefaults.standard.set(preferredReceiver, forKey: "preferredReceiver") }
	}

	/// Shape of the virtual display. Takes effect on the next start.
	var shape: DisplayShape {
		didSet { UserDefaults.standard.set(shape.rawValue, forKey: "displayShape") }
	}

	/// The screen of the display Mac last connected to: the size the virtual display is created
	/// at when a receiver publishes no geometry of its own.
	private(set) var receiverPanel: PanelGeometry {
		didSet { UserDefaults.standard.set(try? JSONEncoder().encode(receiverPanel), forKey: "receiverPanel") }
	}

	/// Write one CSV row per second of activity to `~/Library/Logs/MokaScreen`.
	/// Remembered across launches, so a recording left on covers a stall whenever it happens.
	var recordsStats = false {
		didSet {
			UserDefaults.standard.set(recordsStats, forKey: "recordsStats")
			updateRecorder()
		}
	}

	@ObservationIgnored private var display: VirtualDisplay?
	@ObservationIgnored private var capturer: ScreenCapturer?
	/// The latest bridge state from ``AppModel``, kept even while stopped so a start can act on it.
	@ObservationIgnored private var bridge: BridgeState?
	/// Whether bridge changes start and stop discovery; true once the display is up.
	@ObservationIgnored private var followsBridge = false
	@ObservationIgnored private var browser: BonjourBrowser?
	@ObservationIgnored private var connectTask: Task<Void, Never>?
	/// Waiting to remove the virtual display after a connection was lost.
	@ObservationIgnored private var displayRemoval: Task<Void, Never>?
	@ObservationIgnored private var statsTimer: Timer?
	@ObservationIgnored private var recorder: StatsRecorder?
	@ObservationIgnored private var loopback = false
	/// RDMA connections in a row that failed or ended within ``rdmaTrialSeconds``. At
	/// ``rdmaFailureLimit`` pixels go over TCP until the next ``start(loopback:)``.
	@ObservationIgnored private var rdmaFailures = 0
	static let rdmaFailureLimit = 2
	static let rdmaTrialSeconds = 10.0
	/// Whether the current connection carries pixels over RDMA; nil while not connected.
	@ObservationIgnored private var connectionUsesRDMA: Bool?
	/// Set while the connection is being closed to switch between RDMA and TCP, so its end is
	/// neither an error to show nor an RDMA failure.
	@ObservationIgnored private var switchingTransport = false
	/// Identifies the current virtual display, so a termination callback from one that has
	/// already been replaced is ignored.
	@ObservationIgnored private var displayGeneration = 0
	@ObservationIgnored private let senderStats = SenderStats()
	/// Repeats the display Mac's keyboard and trackpad here while sharing is on.
	@ObservationIgnored private let injector = InputInjector()
	@ObservationIgnored private var askedForInputPermission = false
	@ObservationIgnored private let link = CaptureLink()
	@ObservationIgnored private var settingsSync: SettingsSync!
	/// The last minute of per-second statistics while connected, oldest first.
	private(set) var history: [SenderSnapshot] = []
	/// The virtual display's size in pixels, such as "3456 × 2234", while it exists.
	private(set) var displaySize: String?

	init() {
		shape = UserDefaults.standard.string(forKey: "displayShape").flatMap(DisplayShape.init) ?? .fullPanel
		preferredReceiver = UserDefaults.standard.string(forKey: "preferredReceiver")
		receiverPanel = UserDefaults.standard.data(forKey: "receiverPanel").flatMap { try? JSONDecoder().decode(PanelGeometry.self, from: $0) } ?? .macBookPro16
		settingsSync = SettingsSync(send: { [link] settings in link.sendSettings(settings) }, onChange: { [weak self] _ in
			self?.updateInputForwarding()
			self?.followRDMASetting()
		})
		updateInputForwarding()
		// Property observers do not run during init, so the recorder is started by hand.
		recordsStats = UserDefaults.standard.bool(forKey: "recordsStats")
		updateRecorder()
	}

	var isRunning: Bool { status != .stopped }

	#if DEBUG
	/// Puts the session in a state for window snapshots, without a display or a connection.
	func applySnapshotState(status: Status, refreshRate: Int? = nil, stats: SenderSnapshot = SenderSnapshot(), history: [SenderSnapshot] = []) {
		self.status = status
		self.refreshRate = refreshRate
		self.stats = stats
		self.history = history
	}
	#endif

	/// One line for the main window while connected, such as "120 Hz · 8.4 ms delay": the
	/// display's refresh rate and the typical time from capture to the other Mac's screen.
	var performanceSummary: String? {
		guard case .connected = status, let refreshRate else { return nil }
		let delay = stats.recentLatency
		guard delay > 0 else { return "\(refreshRate) Hz" }
		let milliseconds = delay < 10 ? String(format: "%.1f", delay) : String(format: "%.0f", delay)
		return "\(refreshRate) Hz  ·  \(milliseconds) ms delay"
	}

	/// How long the virtual display outlives its connection. Long enough to ride out a connection
	/// that drops and comes straight back; short enough that windows left on the extended display
	/// return to this Mac's own screen soon after the cable is pulled.
	static let displayGraceSeconds = 3.0

	/// Looks for a receiver over the Thunderbolt Bridge — or, with `loopback`, in this same app —
	/// and connects to it. The virtual display is created once a receiver has answered, and
	/// exists only while one is connected.
	///
	/// Through 0.1.36 the display was created here and kept until ``stop()``. With the cable
	/// unplugged, or before the other Mac was ever found, macOS still had a second screen that
	/// nothing showed, and windows on it could not be seen.
	func start(loopback: Bool = false) {
		guard status == .stopped else { return }
		self.loopback = loopback
		rdmaFailures = 0
		status = .starting
		lastError = nil
		startStatsTimer()
		guard CGPreflightScreenCaptureAccess() else {
			CGRequestScreenCaptureAccess()
			status = .needsPermission
			return
		}
		if loopback {
			status = .searching
			startConnecting()
		} else {
			status = .waitingForCable
			followsBridge = true
			browseBridge()
		}
	}

	/// Disconnects and removes the virtual display.
	func stop() {
		connectTask?.cancel()
		connectTask = nil
		link.setSender(nil)
		followsBridge = false
		browser?.stop()
		browser = nil
		receivers = []
		statsTimer?.invalidate()
		statsTimer = nil
		history = []
		// Without the timer nothing refreshes the snapshot, so clear it rather than leave the
		// last second's rates on screen beside "Stopped".
		_ = senderStats.drain()
		stats = SenderSnapshot()
		teardownDisplay()
		status = .stopped
	}

	private func startDisplayAndCapture() async throws {
		displayGeneration += 1
		let generation = displayGeneration
		let display = try VirtualDisplay(panel: receiverPanel, shape: shape) { [weak self] in
			Task { @MainActor in self?.displayTerminated(generation: generation) }
		}
		self.display = display
		try await display.activate()
		displayDescription = display.currentModeDescription
		refreshRate = Int(display.refreshRate.rounded())
		displaySize = "\(display.pixelSize.width) × \(display.pixelSize.height)"
		try await startCapture()
	}

	private func startCapture() async throws {
		guard let display else { return }
		let size = display.currentPixelSize
		let link = link
		let stats = senderStats
		let auditor = DirtyRectAuditor.isEnabled ? DirtyRectAuditor() : nil
		let capturer = ScreenCapturer(displayID: display.displayID, width: size.width, height: size.height, onFrame: { frame in
			stats.recordCaptured()
			auditor?.audit(frame)
			link.deliver(frame)
		}, onStop: { [weak self] error in
			Task { @MainActor in self?.captureStopped(error) }
		})
		link.reset()
		try await capturer.start()
		self.capturer = capturer
	}

	/// Removes the virtual display ``displayGraceSeconds`` from now unless a connection is made
	/// first. macOS then moves its windows to this Mac's own screen.
	private func scheduleDisplayRemoval() {
		guard display != nil, displayRemoval == nil else { return }
		displayRemoval = Task { [weak self] in
			try? await Task.sleep(for: .seconds(Self.displayGraceSeconds))
			guard let self, !Task.isCancelled else { return }
			self.displayRemoval = nil
			if case .connected = self.status { return }
			Log.display.notice("Removing the virtual display: nothing has been connected for \(Self.displayGraceSeconds, privacy: .public) s")
			self.teardownDisplay()
		}
	}

	private func cancelDisplayRemoval() {
		displayRemoval?.cancel()
		displayRemoval = nil
	}

	private func teardownDisplay() {
		cancelDisplayRemoval()
		// The display's termination handler can run when it is released. Without this it would
		// take the removal for macOS's own and restart the session.
		displayGeneration += 1
		let capturer = capturer
		self.capturer = nil
		Task { await capturer?.stop() }
		link.reset()
		display = nil
		displayDescription = "Off"
		refreshRate = nil
		displaySize = nil
	}

	/// Creates the virtual display for `panel`, replacing any there is.
	///
	/// macOS moves a display's windows to another screen when it disappears; a new one has the
	/// same vendor, product, and serial number, so it takes the old one's place in the
	/// arrangement.
	private func rebuildDisplay(for panel: PanelGeometry) async throws {
		Log.display.info("Creating the virtual display for a \(panel.width, privacy: .public)×\(panel.height, privacy: .public) pt screen")
		receiverPanel = panel
		let capturer = capturer
		self.capturer = nil
		link.reset()
		await capturer?.stop()
		display = nil
		displayDescription = "Off"
		try await startDisplayAndCapture()
		// stop() may have run while this was suspended.
		guard isRunning, !Task.isCancelled else {
			teardownDisplay()
			throw CancellationError()
		}
	}

	private func displayTerminated(generation: Int) {
		guard isRunning, generation == displayGeneration else { return }
		lastError = "macOS removed the virtual display"
		stop()
		start(loopback: loopback)
	}

	/// ScreenCaptureKit stops streams on its own — after sleep, a GPU reset, or a permission
	/// change. Restart it on the same display rather than tearing the whole session down.
	private func captureStopped(_ error: Error?) {
		guard isRunning, display != nil else { return }
		capturer = nil
		Task {
			try? await Task.sleep(for: .seconds(1))
			guard isRunning, capturer == nil else { return }
			do {
				try await startCapture()
			} catch {
				lastError = "Capture: \(error)"
				captureStopped(error)
			}
		}
	}

	/// Receives every change to the Thunderbolt Bridge from ``AppModel``, whether or not the
	/// session is running. Only a change of link or interface restarts discovery.
	func bridgeChanged(_ state: BridgeState?) {
		let previous = bridge
		bridge = state
		guard followsBridge, state?.needsRestart(from: previous) ?? true else { return }
		browseBridge()
	}

	/// Restarts discovery on the current bridge, or waits for a cable if it is not usable.
	private func browseBridge() {
		let state = bridge
		browser?.stop()
		browser = nil
		receivers = []
		guard let state, state.isUsable else {
			connectTask?.cancel()
			connectTask = nil
			link.setSender(nil)
			if isRunning { status = .waitingForCable }
			scheduleDisplayRemoval()
			return
		}
		do {
			browser = try BonjourBrowser(interfaceIndex: state.index) { [weak self] names in
				self?.receivers = names
			}
			status = .searching
			startConnecting()
		} catch {
			status = .failed(String(describing: error))
		}
	}

	/// Keeps one connection up: picks a receiver, connects, and on failure waits and tries again.
	private func startConnecting() {
		connectTask?.cancel()
		connectTask = Task { [weak self] in
			while !Task.isCancelled {
				guard let self else { return }
				let error = await self.connectOnce()
				if self.switchingTransport {
					self.switchingTransport = false
				} else if let error {
					self.lastError = String(describing: error)
				}
				self.link.setSender(nil)
				if self.isRunning {
					self.scheduleDisplayRemoval()
				}
				guard !Task.isCancelled, self.isRunning else { return }
				if case .connected = self.status { self.status = .searching }
				try? await Task.sleep(for: .seconds(1))
			}
		}
	}

	/// Connects to the best receiver and returns when that connection ends.
	private func connectOnce() async -> Error? {
		let addresses: [SocketAddress]
		let name: String
		let interfaceIndex: UInt32
		var panel = receiverPanel
		if loopback {
			name = "this Mac"
			interfaceIndex = 0
			addresses = (try? SocketAddress.resolve(host: "127.0.0.1", port: Wire.port)) ?? []
		} else {
			guard let browser, let bridge, let target = preferredReceiver.flatMap({ receivers.contains($0) ? $0 : nil }) ?? receivers.first else {
				status = .searching
				return nil
			}
			name = target
			interfaceIndex = bridge.index
			status = .connecting(target)
			do {
				let service = try await browser.resolve(target)
				addresses = service.addresses
				// A receiver that publishes no geometry gets the last known size.
				panel = PanelGeometry(txtFields: service.txt) ?? receiverPanel
			} catch {
				return error
			}
		}

		// The receiver has to answer before there is a display: one that is advertised but cannot
		// be reached must not put a second screen on this Mac.
		let stream: TCPStream
		do {
			stream = try await Task.detached(priority: .userInitiated) {
				try Self.connect(addresses: addresses, interfaceIndex: interfaceIndex)
			}.value
		} catch {
			return error
		}
		cancelDisplayRemoval()
		if display == nil || display?.panel != panel || display?.shape != shape {
			do {
				try await rebuildDisplay(for: panel)
			} catch {
				stream.close()
				return error
			}
		}
		guard let display, isRunning, !Task.isCancelled else {
			stream.close()
			return nil
		}
		let size = display.currentPixelSize
		let hello = HelloMessage(width: UInt32(size.width), height: UInt32(size.height))
		// The same Mac cannot be both ends of RDMA, so the loopback test stays on TCP.
		let offersRDMA = !loopback && RDMAPreference.isOn(in: .standard) && rdmaFailures < Self.rdmaFailureLimit
		let pixels: RDMAPixelChannel?
		do {
			pixels = try await Task.detached(priority: .userInitiated) {
				try Self.handshake(on: stream, hello: hello, offersRDMA: offersRDMA, frameBytes: size.width * size.height * 4)
			}.value
		} catch {
			stream.close()
			if case TransportError.rdma = error {
				noteRDMAFailure()
			}
			return error
		}

		let closed = AsyncStream<Error>.makeStream()
		let sender = FrameSender(stream: stream, pixels: pixels, width: size.width, height: size.height, stats: senderStats, settings: SharedSettings.current, onSettings: { [weak self] settings in
			Task { @MainActor in self?.settingsSync.receive(settings) }
		}, onInput: { [injector] input in
			injector.handle(input)
		}) { error in
			closed.continuation.yield(error)
			closed.continuation.finish()
		}
		senderStats.resetRecent()
		senderStats.setPixelsOverRDMA(pixels != nil)
		connectionUsesRDMA = pixels != nil
		history = []
		link.setSender(sender)
		status = .connected(name)
		lastError = nil
		// The extending Mac's MokaScreen window is usually closed or covered, which makes the app
		// eligible for App Nap; a napping app's network I/O and thread priority are throttled. The
		// display Mac holds the same kind of activity while showing (ReceiverSession.beginShowing).
		// Idle system sleep stays allowed: streaming alone is no reason to keep this Mac awake.
		let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Streaming a display to another Mac")
		defer { ProcessInfo.processInfo.endActivity(activity) }
		Log.transport.info("Connected to \(name, privacy: .public) at \(stream.peerDescription, privacy: .public)")
		let connectedAt = Date()

		let error = await withTaskCancellationHandler {
			var iterator = closed.stream.makeAsyncIterator()
			return await iterator.next()
		} onCancel: {
			sender.stop()
		}
		sender.stop()
		injector.releaseAll()
		senderStats.setPixelsOverRDMA(nil)
		connectionUsesRDMA = nil
		if pixels != nil, !switchingTransport {
			// The display Mac closes the connection when RDMA fails on its side, so a short
			// connection counts as a failure too, whatever error this side saw.
			var failed = Date().timeIntervalSince(connectedAt) < Self.rdmaTrialSeconds
			if case TransportError.rdma? = error {
				failed = true
			}
			if failed {
				noteRDMAFailure()
			} else {
				rdmaFailures = 0
			}
		}
		Log.transport.info("Disconnected from \(name, privacy: .public): \(String(describing: error), privacy: .public)")
		return error
	}

	/// Tries each address in turn and returns a connection to the first that answers.
	nonisolated private static func connect(addresses: [SocketAddress], interfaceIndex: UInt32) throws -> TCPStream {
		var lastError: Error = TransportError.unresolvable("receiver")
		for address in addresses {
			do {
				return try TCPStream.connect(to: address, interfaceIndex: interfaceIndex)
			} catch {
				lastError = error
			}
		}
		throw lastError
	}

	private func noteRDMAFailure() {
		rdmaFailures += 1
		if rdmaFailures == Self.rdmaFailureLimit {
			Log.transport.error("RDMA failed \(Self.rdmaFailureLimit, privacy: .public) times in a row; pixels go over TCP until MokaScreen restarts")
		}
	}

	/// Performs the hello exchange, which tells the receiver the display's size, and sets up RDMA
	/// if both Macs can use it.
	/// - Returns: The channel for pixels over RDMA, or nil to send them on the stream.
	nonisolated private static func handshake(on stream: TCPStream, hello: HelloMessage, offersRDMA: Bool, frameBytes: Int) throws -> RDMAPixelChannel? {
		stream.setReadTimeout(3)
		try stream.writeHeader { hello.encode(into: $0) }
		let ack = try stream.readHeader(HelloAckMessage.decode)
		var pixels: RDMAPixelChannel?
		if ack.acceptsRDMA, offersRDMA {
			pixels = try RDMAPixelChannel.offer(on: stream, frameBytes: frameBytes)
		}
		stream.setReadTimeout(nil)
		return pixels
	}

	/// Records how every frame travels from capture to the display Mac's glass for `seconds`,
	/// then writes one CSV row per capture to `~/Library/Logs/MokaScreen` and shows it in Finder.
	func recordFrameTiming(seconds: Double = 10) {
		guard canRecordTiming, let sender = link.currentSender() else { return }
		isRecordingTiming = true
		sender.recordFrameTiming(seconds: seconds)
		Log.transport.info("Recording frame timing for \(seconds, privacy: .public) s")
		Task { [weak self] in
			// The display Mac reports each frame once it reaches the glass, a refresh or two after
			// it is drawn, so the last reports trail the end of its recording.
			try? await Task.sleep(for: .seconds(seconds + 1))
			guard let self else { return }
			self.isRecordingTiming = false
			do {
				let url = try sender.timing.write()
				Log.transport.info("Wrote frame timing to \(url.path, privacy: .public)")
				NSWorkspace.shared.activateFileViewerSelecting([url])
			} catch {
				self.lastError = "Cannot write frame timing: \(error.localizedDescription)"
			}
		}
	}

	private func startStatsTimer() {
		statsTimer?.invalidate()
		statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self else { return }
				self.stats = self.senderStats.drain()
				// Polled, as macOS sends no notice when the permission is granted.
				self.updateInputForwarding()
				if case .connected = self.status {
					self.logIfStalled(self.stats)
					self.history.append(self.stats)
					self.history.removeFirst(max(0, self.history.count - LatencyBreakdown.historyLength))
				}
				if case .connected = self.status {
					self.record(self.stats)
				}
			}
		}
	}

	/// Writes a second's figures to the system log when it was slow (see
	/// ``SenderSnapshot/isSlowSecond``). `notice` is the lowest level macOS keeps on
	/// disk, so the figures can be read back days later with
	/// `log show --predicate 'subsystem == "com.gigarip.mokascreen" AND category == "stall"'`.
	/// They tell a slow cable (low Gbps, frames superseded) from a slow display Mac (high display
	/// share, few draws) from slow capture (few frames captured).
	private func logIfStalled(_ stats: SenderSnapshot) {
		guard stats.isSlowSecond else { return }
		Log.stall.notice("Slow second: captured \(stats.capturedFrames, privacy: .public), sent \(stats.sentFrames, privacy: .public), superseded \(stats.supersededFrames, privacy: .public), \(stats.bytes, privacy: .public) bytes, slowest send \(stats.slowestSendMillis, format: .fixed(precision: 0), privacy: .public) ms for \(stats.slowestSendBytes, privacy: .public) bytes; delay p50 \(stats.latencyP50, format: .fixed(precision: 0), privacy: .public) ms, max \(stats.latencyMax, format: .fixed(precision: 0), privacy: .public) ms; display Mac share \(stats.displayDelay, format: .fixed(precision: 0), privacy: .public) ms, wait \(stats.displayWait, format: .fixed(precision: 0), privacy: .public) ms, \(stats.displayDrawsPerSecond, format: .fixed(precision: 0), privacy: .public) draws/s, \(stats.displayPresentedFPS, format: .fixed(precision: 0), privacy: .public) shown/s")
	}

	/// Reconnects when Settings › Use RDMA when available no longer matches how the connection
	/// carries pixels; either Mac's change reaches this one through ``SettingsSync``.
	private func followRDMASetting() {
		let wanted = RDMAPreference.isOn(in: .standard)
		if wanted {
			rdmaFailures = 0
		}
		guard let current = connectionUsesRDMA, current != wanted, !loopback else { return }
		// A Mac without RDMA would only reconnect to TCP again.
		guard !wanted || RDMAPixelChannel.isAvailable else { return }
		guard let sender = link.currentSender() else { return }
		Log.transport.info("Reconnecting to send pixels over \(wanted ? "RDMA" : "TCP", privacy: .public)")
		switchingTransport = true
		sender.stop()
	}

	/// Matches the injector to Settings › Share the keyboard and trackpad, and asks macOS for
	/// the permission the first time sharing is on without it.
	private func updateInputForwarding() {
		let shares = SharedSettings.current.forwardsInput
		injector.isEnabled = shares
		// Only while extending: this session also exists, stopped, on a Mac set to be the display,
		// which posts nothing and must not be asked for the permission.
		let needsPermission = shares && isRunning && !InputInjector.hasPermission
		if needsPermission, !askedForInputPermission {
			askedForInputPermission = true
			InputInjector.requestPermission()
		}
		if inputNeedsPermission != needsPermission {
			inputNeedsPermission = needsPermission
		}
	}

	private func updateRecorder() {
		if !recordsStats {
			recorder = nil
			recordingURL = nil
		}
	}

	/// Appends a connected second to the recording. The file is created with the first row, so a
	/// launch that never connects leaves no empty file behind now that the setting persists.
	private func record(_ stats: SenderSnapshot) {
		guard recordsStats else { return }
		if recorder == nil {
			do {
				recorder = try StatsRecorder()
				recordingURL = recorder?.url
			} catch {
				lastError = "Cannot record statistics: \(error.localizedDescription)"
				recordsStats = false
				return
			}
		}
		recorder?.append(stats)
	}
}

/// Hands frames from the capture queue to whichever ``FrameSender`` is current, and keeps the
/// newest frame so a new connection starts with a full image even if the screen is static —
/// ScreenCaptureKit delivers nothing while the display is idle.
private final class CaptureLink: @unchecked Sendable {
	private let lock = NSLock()
	private var sender: FrameSender?
	private var latest: CapturedFrame?

	func deliver(_ frame: CapturedFrame) {
		let sender = lock.withLock {
			latest = frame
			return self.sender
		}
		sender?.submit(frame)
	}

	func setSender(_ newSender: FrameSender?) {
		let (old, latest) = lock.withLock {
			let old = sender
			sender = newSender
			return (old, self.latest)
		}
		if old !== newSender {
			old?.stop()
		}
		if let newSender, let latest {
			// The sender starts with the whole display marked dirty, so this goes out as a full frame.
			newSender.submit(CapturedFrame(sampleBuffer: latest.sampleBuffer, pixelBuffer: latest.pixelBuffer, dirtyRects: [], captureTime: latest.captureTime))
		}
	}

	func reset() {
		setSender(nil)
		lock.withLock { latest = nil }
	}

	/// The sender for the current connection, if any.
	func currentSender() -> FrameSender? {
		lock.withLock { sender }
	}

	/// Forwards a settings change to the receiver, if connected.
	func sendSettings(_ settings: SharedSettings) {
		lock.withLock { sender }?.sendSettings(settings)
	}
}
