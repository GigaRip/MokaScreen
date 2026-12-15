// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import Foundation
import Synchronization

/// Memory that can hold one full display of pixels, received straight off the socket.
final class FrameSlot {
	let contents: UnsafeMutableRawPointer
	let capacity: Int
	/// The object that owns `contents` (an `MTLBuffer` in the app), kept alive with the slot.
	let owner: AnyObject

	init(contents: UnsafeMutableRawPointer, capacity: Int, owner: AnyObject) {
		self.contents = contents
		self.capacity = capacity
		self.owner = owner
	}
}

/// One rectangle of a received frame and where its pixels sit in the slot.
struct ReceivedRect {
	var x: Int
	var y: Int
	var width: Int
	var height: Int
	var offset: Int
}

/// A complete frame, ready to be applied to the display image.
struct ReceivedFrame {
	var frameID: UInt64
	var rects: [ReceivedRect]
	var slot: FrameSlot
	/// Host time (nanoseconds) at which the frame's last byte arrived.
	var receivedTime: UInt64
	/// Sender host time (nanoseconds) at which the frame was captured, on the sender's clock.
	var captureTime: UInt64 = 0
}

/// Where the reader puts frames. The renderer implements it; tests use plain memory.
protocol FrameSink: AnyObject {
	/// Prepares for a display of this size. Called once per connection, before any frame.
	func configure(width: Int, height: Int) throws
	/// Returns an empty slot, blocking while all are in use. Returns `nil` once the sink is shutting down.
	func acquireSlot() -> FrameSlot?
	/// Returns a slot without using it, after a read failed mid-frame.
	func releaseUnused(_ slot: FrameSlot)
	/// Hands over a complete frame. The sink returns its slot to the pool when done with it.
	func commit(_ frame: ReceivedFrame)
}

/// Reads one sender's stream and feeds complete frames to a ``FrameSink``.
///
/// Pixels are received directly into the sink's slots — in the app, GPU-visible buffers —
/// so the only copy on the receiving side is the GPU's blit into the display texture. That
/// blit costs ~0.1 ms for a full frame, which is why rectangles are not blitted while the
/// rest of their frame is still arriving.
final class FrameReceiver {
	private let stream: ByteStream
	/// Read and replaced only on the reader thread; `activePixels` holds it for ``stop()``.
	private var pixels: PixelChannel
	private let activePixels = Mutex<PixelChannel?>(nil)
	private let acceptsRDMA: Bool
	private let sink: FrameSink
	private let stats: ReceiverStats
	private let clock: ClockSync?
	private let onHello: (HelloMessage) -> Void
	private let onSettings: (SharedSettings) -> Void
	private let onTimingRequest: (TimingRequestMessage) -> Void
	private let onClose: (Error) -> Void
	private let ackQueue = DispatchQueue(label: "com.gigarip.mokascreen.ack", qos: .userInteractive)
	private let ackLock = NSLock()
	private var latestPresented: UInt64 = 0
	private var latestGlassTime: UInt64 = 0
	private var ackScheduled = false

	/// - Parameters:
	///   - pixels: Carries the frames' pixels; nil receives them inline on `stream`.
	///   - acceptsRDMA: Offer the sender RDMA over Thunderbolt, if this Mac has a port for it.
	///   - clock: Kept in step with the sender's clock by pinging it; nil sends no pings.
	///   - onHello: Called on the reader thread once the sender is accepted.
	///   - onSettings: Called on the reader thread when the sender changes a shared setting.
	///   - onTimingRequest: Called on the reader thread when the sender asks for per-frame timing.
	///   - onClose: Called once on the reader thread when the stream ends or fails.
	init(stream: ByteStream, pixels: PixelChannel? = nil, acceptsRDMA: Bool = false, sink: FrameSink, stats: ReceiverStats, clock: ClockSync? = nil, onHello: @escaping (HelloMessage) -> Void, onSettings: @escaping (SharedSettings) -> Void, onTimingRequest: @escaping (TimingRequestMessage) -> Void = { _ in }, onClose: @escaping (Error) -> Void) {
		self.stream = stream
		self.pixels = pixels ?? StreamPixelChannel(stream: stream)
		self.acceptsRDMA = acceptsRDMA
		self.sink = sink
		self.stats = stats
		self.clock = clock
		self.onHello = onHello
		self.onSettings = onSettings
		self.onTimingRequest = onTimingRequest
		self.onClose = onClose
	}

	/// Starts the reader thread.
	func start() {
		let thread = Thread { [self] in
			do {
				try run()
			} catch {
				stream.close()
				// The device has only 3 RDMA queue pairs for every app on this Mac, so they go back
				// now rather than whenever this receiver is freed.
				activePixels.withLock { $0 = nil }
				pixels = StreamPixelChannel(stream: stream)
				onClose(error)
			}
		}
		thread.name = "MokaScreen.receive"
		thread.qualityOfService = .userInteractive
		thread.start()
	}

	/// Closes the stream; the reader thread then exits and reports through `onClose`.
	func stop() {
		stream.close()
		activePixels.withLock { $0?.close() }
	}

	/// Tells the sender that `frameID` reached the display at `glassTime`, in host nanoseconds.
	/// Acknowledgements are coalesced, so a slow write never queues more than one behind it.
	/// Thread-safe.
	func reportPresented(frameID: UInt64, glassTime: UInt64) {
		ackLock.lock()
		if frameID >= latestPresented {
			latestPresented = frameID
			latestGlassTime = glassTime
		}
		let schedule = !ackScheduled
		ackScheduled = true
		ackLock.unlock()
		guard schedule else { return }
		ackQueue.async { [self] in
			ackLock.lock()
			let frameID = latestPresented
			let glassTime = latestGlassTime
			ackScheduled = false
			ackLock.unlock()
			try? stream.writeHeader {
				let offset = (Int64(bitPattern: glassTime) - Int64(bitPattern: HostClock.now)) / 1000
				PresentedMessage(frameID: frameID, glassOffsetMicros: Int32(clamping: offset)).encode(into: $0)
			}
		}
	}

	/// Sends the shared settings to the sender. Thread-safe; written on the queue that writes
	/// `presented`, so the two never interleave.
	func sendSettings(_ settings: SharedSettings) {
		ackQueue.async { [self] in
			try? stream.writeHeader { SettingsMessage(settings: settings).encode(into: $0) }
		}
	}

	/// Sends one keyboard or trackpad event to the sender. Thread-safe; written on the queue that
	/// writes `presented`, so events leave in the order they were made.
	func sendInput(_ input: InputMessage) {
		ackQueue.async { [self] in
			try? stream.writeHeader { input.encode(into: $0) }
		}
	}

	/// Sends one frame's timing to the sender. Thread-safe; written on the queue that writes
	/// `presented`.
	func sendFrameTiming(_ timing: FrameTimingMessage) {
		ackQueue.async { [self] in
			try? stream.writeHeader { timing.encode(into: $0) }
		}
	}

	/// Sends this second's statistics to the sender. Thread-safe; written on the queue that writes
	/// `presented`.
	func sendReport(_ snapshot: ReceiverSnapshot) {
		let report = DisplayReportMessage(snapshot)
		let pace = PaceReportMessage(snapshot)
		ackQueue.async { [self] in
			try? stream.writeHeader { report.encode(into: $0) }
			try? stream.writeHeader { pace.encode(into: $0) }
		}
	}

	/// Sends a clock ping now and another every ``ClockSync/pingInterval`` until a write fails,
	/// which is how the loop ends when the connection does. Written on the queue that writes
	/// `presented`.
	private func sendClockPings() {
		ackQueue.async { [weak self] in
			guard let self else { return }
			do {
				try stream.writeHeader { ClockPingMessage(sentTime: HostClock.now).encode(into: $0) }
			} catch {
				return
			}
			ackQueue.asyncAfter(deadline: .now() + ClockSync.pingInterval) { [weak self] in
				self?.sendClockPings()
			}
		}
	}

	private func run() throws {
		let hello = try stream.readHeader(HelloMessage.decode)
		guard hello.pixelFormat == Wire.pixelFormatBGRA8, hello.colorSpace == Wire.colorSpaceDisplayP3,
		      (1...16_384).contains(hello.width), (1...16_384).contains(hello.height)
		else { throw WireError.unsupportedFormat }
		try sink.configure(width: Int(hello.width), height: Int(hello.height))
		let accepts = acceptsRDMA && RDMAPixelChannel.isAvailable
		try stream.writeHeader { HelloAckMessage(acceptsRDMA: accepts).encode(into: $0) }
		onHello(hello)
		if clock != nil {
			sendClockPings()
		}

		while true {
			let begin: FrameBeginMessage
			switch try stream.readHeader(SenderMessage.decode) {
			case .frameBegin(let message):
				begin = message
			case .settings(let message):
				onSettings(message.settings)
				continue
			case .timingRequest(let message):
				onTimingRequest(message)
				continue
			case .clockPong(let pong):
				clock?.record(sent: pong.pingSentTime, peerReceived: pong.receivedTime, peerSent: pong.sentTime, received: HostClock.now)
				continue
			case .rdmaConnect(let offer):
				guard accepts else { throw WireError.unexpectedMessage(MessageType.rdmaConnect.rawValue) }
				if let channel = try RDMAPixelChannel.answer(offer, on: stream) {
					pixels = channel
					activePixels.withLock { $0 = channel }
				}
				continue
			case .unknown:
				continue
			}
			guard let slot = sink.acquireSlot() else { throw TransportError.closed }
			var committed = false
			defer { if !committed { sink.releaseUnused(slot) } }
			try pixels.beginFrame(destination: UnsafeMutableRawBufferPointer(start: slot.contents, count: slot.capacity), owner: slot.owner)

			var rects: [ReceivedRect] = []
			rects.reserveCapacity(Int(min(begin.rectCount, 4096)))
			var offset = 0
			for _ in 0..<begin.rectCount {
				let rect = try stream.readHeader(RectMessage.decode)
				try rect.validate(displayWidth: hello.width, displayHeight: hello.height)
				let byteCount = Int(rect.byteCount)
				guard offset + byteCount <= slot.capacity else { throw WireError.frameTooLarge }
				try pixels.receivePixels(into: slot.contents + offset, count: byteCount)
				rects.append(ReceivedRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height), offset: offset))
				offset += byteCount
			}
			try pixels.finishFrame()
			stats.recordReceived(bytes: offset + Wire.headerSize * (1 + rects.count))
			committed = true
			sink.commit(ReceivedFrame(frameID: begin.frameID, rects: rects, slot: slot, receivedTime: HostClock.now, captureTime: begin.captureTime))
		}
	}
}

/// A message from the sender between frames.
private enum SenderMessage {
	case frameBegin(FrameBeginMessage)
	case settings(SettingsMessage)
	case timingRequest(TimingRequestMessage)
	case clockPong(ClockPongMessage)
	case rdmaConnect(RDMAConnectMessage)
	case unknown

	static func decode(_ p: UnsafeRawPointer) throws -> SenderMessage {
		switch MessageType(rawValue: WireHeader.type(p)) {
		case .frameBegin: .frameBegin(try FrameBeginMessage.decode(p))
		case .settings: .settings(try SettingsMessage.decode(p))
		case .timingRequest: .timingRequest(try TimingRequestMessage.decode(p))
		case .clockPong: .clockPong(try ClockPongMessage.decode(p))
		case .rdmaConnect: .rdmaConnect(try RDMAConnectMessage.decode(p))
		// A rect outside a frame is a protocol error, not an unknown message.
		case .rect, .hello, .helloAck, .presented, .displayReport, .paceReport, .frameTiming, .clockPing, .input: throw WireError.unexpectedMessage(WireHeader.type(p))
		case nil: .unknown
		}
	}
}
