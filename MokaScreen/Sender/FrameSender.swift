// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import CoreVideo
import Foundation
import os

/// Streams captured frames to one receiver, newest frame first.
///
/// Latest-frame-wins: captures arrive on the capture queue and replace any frame still
/// waiting to be sent, while their dirty rectangles accumulate in a ``DirtyRegion``. The send
/// thread always takes the newest frame plus everything that changed since the receiver was
/// last updated, so a TCP stall delays the screen by at most one frame instead of building a
/// queue of stale ones.
final class FrameSender {
	/// Frames covering more than this fraction of the display are sent as one full-frame rectangle:
	/// rows are then contiguous in the capture buffer and go out as a single iovec.
	static let fullFrameThreshold = 0.85

	private let stream: ByteStream
	private let pixels: PixelChannel
	private let width: Int
	private let height: Int
	private let stats: SenderStats
	private let condition = NSCondition()
	private var pending: CapturedFrame?
	/// A settings change waiting to go out ahead of the next frame.
	private var pendingSettings: SharedSettings?
	/// A request for per-frame timing waiting to go out ahead of the next frame.
	private var pendingTimingRequest: TimingRequestMessage?
	/// A clock ping waiting to be answered, with this Mac's host time when it arrived.
	private var pendingClockPing: (ping: ClockPingMessage, receivedTime: UInt64)?
	private var dirty: DirtyRegion
	private var running = true
	private var nextFrameID: UInt64 = 1
	private let onClose: (Error) -> Void
	private let onSettings: (SharedSettings) -> Void
	private let onInput: (InputMessage) -> Void
	/// Capture time of each recent frame, so `presented` acknowledgements yield latency.
	private let inflight = InflightFrames()
	/// Develop › Record Frame Timing; idle unless a recording is running.
	let timing = FrameTimingRecorder()

	/// Starts the send and acknowledgement threads on a stream that has completed the handshake.
	/// - Parameters:
	///   - pixels: Carries the frames' pixels; nil sends them inline on `stream`.
	///   - settings: This Mac's shared settings, sent before the first frame so the receiver
	///     starts out matching them.
	///   - onSettings: Called from a background thread when the receiver changes a setting.
	///   - onInput: Called from the acknowledgement thread for each keyboard or trackpad event
	///     the receiver forwards.
	///   - onClose: Called once, from a background thread, when the connection fails.
	init(stream: ByteStream, pixels: PixelChannel? = nil, width: Int, height: Int, stats: SenderStats, settings: SharedSettings, onSettings: @escaping (SharedSettings) -> Void, onInput: @escaping (InputMessage) -> Void = { _ in }, onClose: @escaping (Error) -> Void) {
		self.stream = stream
		self.pixels = pixels ?? StreamPixelChannel(stream: stream)
		self.width = width
		self.height = height
		self.stats = stats
		self.onSettings = onSettings
		self.onInput = onInput
		self.onClose = onClose
		pendingSettings = settings
		dirty = DirtyRegion(width: width, height: height)
		dirty.insertAll()

		let sendThread = Thread { [self] in sendLoop() }
		sendThread.name = "MokaScreen.send"
		sendThread.qualityOfService = .userInteractive
		sendThread.start()

		let ackThread = Thread { [self] in ackLoop() }
		ackThread.name = "MokaScreen.ack"
		ackThread.qualityOfService = .userInitiated
		ackThread.start()
	}

	/// Hands over the newest capture. Called on the capture queue; never blocks on the network.
	func submit(_ frame: CapturedFrame) {
		timing.record(FrameTimingRecorder.Capture(captureTime: frame.captureTime, submitTime: HostClock.now, dirtyRects: Int32(clamping: frame.dirtyRects.count)))
		condition.lock()
		for rect in frame.dirtyRects {
			dirty.insert(rect)
		}
		if pending != nil {
			stats.recordSuperseded()
		}
		pending = frame
		condition.signal()
		condition.unlock()
	}

	/// Sends the shared settings to the receiver. Thread-safe; the message goes out on the send
	/// thread so it never lands inside a frame.
	func sendSettings(_ settings: SharedSettings) {
		condition.lock()
		pendingSettings = settings
		condition.signal()
		condition.unlock()
	}

	/// Starts recording per-frame timing on both Macs for `seconds`. Read the result with
	/// ``FrameTimingRecorder/write()`` on ``timing`` once the time is up.
	func recordFrameTiming(seconds: Double) {
		timing.start(seconds: seconds)
		condition.lock()
		pendingTimingRequest = TimingRequestMessage(durationMillis: UInt32(seconds * 1000))
		condition.signal()
		condition.unlock()
	}

	/// Closes the connection and stops both threads.
	func stop() {
		condition.lock()
		running = false
		pending = nil
		condition.signal()
		condition.unlock()
		stream.close()
		pixels.close()
	}

	private func sendLoop() {
		var chunks = UnsafeMutableBufferPointer<UnsafeRawBufferPointer>.allocate(capacity: 4096)
		var isPixels = UnsafeMutableBufferPointer<Bool>.allocate(capacity: 4096)
		let headers = UnsafeMutableRawPointer.allocate(byteCount: Wire.headerSize * 4096, alignment: 8)
		defer {
			chunks.deallocate()
			isPixels.deallocate()
			headers.deallocate()
		}

		while true {
			condition.lock()
			while running && pendingSettings == nil && pendingTimingRequest == nil && pendingClockPing == nil && (pending == nil || dirty.isEmpty) {
				condition.wait()
			}
			// Answered ahead of everything else: the sooner the reply leaves, the less of this
			// Mac's own time is in the exchange.
			if running, let (ping, receivedTime) = pendingClockPing {
				pendingClockPing = nil
				condition.unlock()
				do {
					try stream.writeHeader {
						ClockPongMessage(pingSentTime: ping.sentTime, receivedTime: receivedTime, sentTime: HostClock.now).encode(into: $0)
					}
				} catch {
					fail(error)
					return
				}
				continue
			}
			if running, let request = pendingTimingRequest {
				pendingTimingRequest = nil
				condition.unlock()
				do {
					try stream.writeHeader { request.encode(into: $0) }
				} catch {
					fail(error)
					return
				}
				continue
			}
			if running, let settings = pendingSettings {
				pendingSettings = nil
				condition.unlock()
				do {
					try stream.writeHeader { SettingsMessage(settings: settings).encode(into: $0) }
				} catch {
					fail(error)
					return
				}
				continue
			}
			guard running, let frame = pending else {
				condition.unlock()
				return
			}
			pending = nil
			let fraction = dirty.dirtyFraction
			let rects = fraction > Self.fullFrameThreshold
				? [PixelRect(x: 0, y: 0, width: width, height: height)]
				: dirty.rectangles()
			dirty.removeAll()
			condition.unlock()
			let pickupTime = HostClock.now

			guard CVPixelBufferGetWidth(frame.pixelBuffer) == width, CVPixelBufferGetHeight(frame.pixelBuffer) == height else {
				Log.capture.error("Dropping frame of unexpected size \(CVPixelBufferGetWidth(frame.pixelBuffer), privacy: .public)×\(CVPixelBufferGetHeight(frame.pixelBuffer), privacy: .public)")
				continue
			}

			do {
				try send(frame, rects: rects, pickupTime: pickupTime, chunks: &chunks, isPixels: &isPixels, headers: headers)
			} catch {
				fail(error)
				return
			}
		}
	}

	private func send(_ frame: CapturedFrame, rects: [PixelRect], pickupTime: UInt64, chunks: inout UnsafeMutableBufferPointer<UnsafeRawBufferPointer>, isPixels: inout UnsafeMutableBufferPointer<Bool>, headers: UnsafeMutableRawPointer) throws {
		let pixelBuffer = frame.pixelBuffer
		// Timed for Record Frame Timing: 0.8–1.4 ms pass between a frame's hand-off and the start
		// of its write, and waking this thread accounts for 0.01 ms of it (measured 2026-11-21).
		let lockStart = HostClock.now
		CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
		let lockNanos = HostClock.now &- lockStart
		defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
		guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
		let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

		// Worst case: one chunk per rectangle header plus one per row.
		let needed = 1 + rects.reduce(0) { $0 + 1 + $1.height }
		if needed > chunks.count {
			chunks.deallocate()
			chunks = .allocate(capacity: needed)
			isPixels.deallocate()
			isPixels = .allocate(capacity: needed)
		}
		let headerSlots = 1 + rects.count
		let headerBytes = headerSlots > 4096 ? UnsafeMutableRawPointer.allocate(byteCount: headerSlots * Wire.headerSize, alignment: 8) : headers
		defer { if headerBytes != headers { headerBytes.deallocate() } }

		let frameID = nextFrameID
		nextFrameID += 1
		FrameBeginMessage(frameID: frameID, captureTime: frame.captureTime, rectCount: UInt32(rects.count)).encode(into: headerBytes)
		var count = 0
		func append(_ chunk: UnsafeRawBufferPointer, pixels: Bool) {
			chunks[count] = chunk
			isPixels[count] = pixels
			count += 1
		}
		append(UnsafeRawBufferPointer(start: headerBytes, count: Wire.headerSize), pixels: false)

		var payloadBytes = 0
		for (i, rect) in rects.enumerated() {
			let header = headerBytes + (i + 1) * Wire.headerSize
			let rowBytes = rect.width * 4
			RectMessage(x: UInt32(rect.x), y: UInt32(rect.y), width: UInt32(rect.width), height: UInt32(rect.height), byteCount: UInt32(rowBytes * rect.height)).encode(into: header)
			append(UnsafeRawBufferPointer(start: header, count: Wire.headerSize), pixels: false)
			let origin = base + rect.y * bytesPerRow + rect.x * 4
			if rowBytes == bytesPerRow {
				append(UnsafeRawBufferPointer(start: origin, count: rowBytes * rect.height), pixels: true)
			} else {
				for row in 0..<rect.height {
					append(UnsafeRawBufferPointer(start: origin + row * bytesPerRow, count: rowBytes), pixels: true)
				}
			}
			payloadBytes += rowBytes * rect.height
		}

		inflight.record(frameID: frameID, captureTime: frame.captureTime)
		let start = HostClock.now
		// The IOSurface, not the pixel buffer, owns the memory: holding pixel buffers would starve
		// ScreenCaptureKit's pool, while its surfaces are reused at the same addresses.
		let owner: AnyObject = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() ?? pixelBuffer
		let source = PixelSource(memory: UnsafeRawBufferPointer(start: base, count: bytesPerRow * CVPixelBufferGetHeight(pixelBuffer)), owner: owner)
		try pixels.writeFrame(UnsafeBufferPointer(rebasing: chunks[0..<count]), isPixels: UnsafeBufferPointer(rebasing: isPixels[0..<count]), source: source)
		let end = HostClock.now
		let coverage = Double(payloadBytes) / Double(width * height * 4)
		stats.recordSent(bytes: payloadBytes + headerSlots * Wire.headerSize, rects: rects.count, coverage: coverage, seconds: Double(end &- start) / 1e9, sinceHandoff: frame.handoffTime.map { Double(end &- min(end, $0)) / 1e9 })
		timing.record(FrameTimingRecorder.Send(frameID: frameID, captureTime: frame.captureTime, startTime: start, endTime: end, bytes: Int64(payloadBytes), rects: Int32(clamping: rects.count), coverage: Float(coverage), pickupTime: pickupTime, lockNanos: lockNanos))
	}

	private func ackLoop() {
		while true {
			do {
				let message = try stream.readHeader(ReceiverMessage.decode)
				switch message {
				case .presented(let presented):
					if let captureTime = inflight.take(upTo: presented.frameID) {
						let arrival = Double(HostClock.now &- captureTime) / 1e9
						stats.recordPresented(latency: arrival + Double(presented.glassOffsetMicros) / 1e6)
					}
				case .settings(let message):
					onSettings(message.settings)
				case .displayReport(let report):
					stats.recordDisplayReport(report)
				case .paceReport(let report):
					stats.recordPaceReport(report)
				case .frameTiming(let report):
					timing.record(report)
				case .input(let input):
					onInput(input)
				case .clockPing(let ping):
					let receivedTime = HostClock.now
					condition.lock()
					pendingClockPing = (ping, receivedTime)
					condition.signal()
					condition.unlock()
				case .unknown:
					break
				}
			} catch {
				fail(error)
				return
			}
		}
	}

	private func fail(_ error: Error) {
		condition.lock()
		let wasRunning = running
		running = false
		condition.signal()
		condition.unlock()
		stream.close()
		if wasRunning {
			onClose(error)
		}
	}
}

/// A message from the receiver.
private enum ReceiverMessage {
	case presented(PresentedMessage)
	case settings(SettingsMessage)
	case displayReport(DisplayReportMessage)
	case paceReport(PaceReportMessage)
	case frameTiming(FrameTimingMessage)
	case clockPing(ClockPingMessage)
	case input(InputMessage)
	case unknown

	static func decode(_ p: UnsafeRawPointer) throws -> ReceiverMessage {
		switch MessageType(rawValue: WireHeader.type(p)) {
		case .presented: .presented(try PresentedMessage.decode(p))
		case .settings: .settings(try SettingsMessage.decode(p))
		case .displayReport: .displayReport(try DisplayReportMessage.decode(p))
		case .paceReport: .paceReport(try PaceReportMessage.decode(p))
		case .frameTiming: .frameTiming(try FrameTimingMessage.decode(p))
		case .clockPing: .clockPing(try ClockPingMessage.decode(p))
		case .input: .input(try InputMessage.decode(p))
		default: .unknown
		}
	}
}

/// Capture times of frames sent but not yet acknowledged.
private final class InflightFrames {
	private let lock = NSLock()
	private var frames: [(id: UInt64, captureTime: UInt64)] = []

	func record(frameID: UInt64, captureTime: UInt64) {
		lock.lock()
		defer { lock.unlock() }
		frames.append((frameID, captureTime))
		if frames.count > 256 { frames.removeFirst(frames.count - 256) }
	}

	/// Removes every frame up to `frameID` and returns that frame's capture time.
	func take(upTo frameID: UInt64) -> UInt64? {
		lock.lock()
		defer { lock.unlock() }
		guard let index = frames.firstIndex(where: { $0.id == frameID }) else {
			frames.removeAll { $0.id < frameID }
			return nil
		}
		let captureTime = frames[index].captureTime
		frames.removeFirst(index + 1)
		return captureTime
	}
}
