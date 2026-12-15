// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import Foundation
import os
import Synchronization

/// A ``PixelChannel`` over RDMA over Thunderbolt (Apple TN3205), for two Macs with Thunderbolt 5
/// and System Settings › RDMA over Thunderbolt on.
///
/// Apple's Verbs implementation offers only SEND into receives posted in advance, on unreliable
/// connected (UC) queue pairs, with one scatter-gather entry per request and messages of at most
/// 4095 × 4 KB; a send waits until the other side has posted its receive. So every rectangle's
/// pixels are cut into messages of at most ``messageBytes`` at the same offsets on both Macs,
/// which gives every send a receive of its size, and message *i* of a frame goes on queue pair
/// *i* mod ``queuePairCount``. A rectangle as wide as the display is contiguous in the capture
/// surface and is sent straight from it; a narrower one is first copied row by row into a
/// registered staging buffer. Pixels land directly in the receiver's slot.
///
/// UC has no acknowledgements: a completed send has left, not necessarily arrived. A frame has
/// arrived when all its receives complete. A failed completion, or a wait past its deadline,
/// flushes both queue pairs, so nothing more lands in memory, and throws
/// ``TransportError/rdma(_:)``.
///
/// Measured between two M5 Max MacBook Pros (MokaScreen-RDMA-Bench, 2026-12-14): full frames at
/// 120 Hz took 3.66 ms at the median and 3.85 ms at worst, against 4.70 and 16.2 ms over TCP.
final class RDMAPixelChannel: PixelChannel {
	/// The bench's fastest shape: 4 MB messages on two queue pairs. On one queue pair, 16 MB
	/// messages were 0.3 ms slower a full frame than 4 MB ones; a second queue pair saved another
	/// 0.3 ms, a third nothing.
	static let messageBytes = 4 << 20
	static let queuePairCount = 2
	/// Sleeping this long between empty completion polls added 0.04 ms to a full frame against
	/// spinning, and cut the polling thread's CPU from 3.5 to 0.74 ms a frame. There is no
	/// blocking alternative: `ibv_req_notify_cq` returns ENOTSUP on macOS 27.2.
	static let pollNapMicros: useconds_t = 25
	/// Thunderbolt RDMA queues are sized in 4 KB frames, not in work requests (TN3205).
	static let queueFrameBytes = 4096
	/// TN3205 connects with GID index 1, the port's IPv6 link-local address.
	static let gidIndex: Int32 = 1
	/// Most registered regions kept: capture surfaces on the sending side, slots on the receiving side.
	static let maximumRegistrations = 16

	enum Role {
		case sending
		case receiving
	}

	/// This side's queue pairs, for the other side to connect to.
	let address: RDMAConnectMessage
	/// The RDMA device in use, such as `rdma_en2`, for logs.
	let deviceName: String

	private let role: Role
	private let stream: ByteStream
	private let context: UnsafeMutablePointer<ibv_context>
	private let protectionDomain: UnsafeMutablePointer<ibv_pd>
	private let completionQueue: UnsafeMutablePointer<ibv_cq>
	private let queuePairs: [UnsafeMutablePointer<ibv_qp>]
	/// Queue capacity of the role's direction, in 4 KB frames.
	private let capacityFrames: Int
	/// A send waits for the other side to post its receive, which waits for a free slot; a
	/// receive follows its header within microseconds unless the sender is gone.
	private let deadlineNanos: UInt64
	private let closed = Atomic<Bool>(false)

	private let outstandingFrames: UnsafeMutableBufferPointer<Int>
	private let completions: UnsafeMutablePointer<ibv_wc>
	private static let completionBatch: Int32 = 16
	private let gatherEntry: UnsafeMutablePointer<ibv_sge>
	private let sendRequest: UnsafeMutablePointer<ibv_send_wr>
	private let receiveRequest: UnsafeMutablePointer<ibv_recv_wr>
	private var posted = 0
	private var completed = 0
	private var messageIndex = 0

	private struct Registration {
		var start: UnsafeRawPointer
		var count: Int
		var region: UnsafeMutablePointer<ibv_mr>
		/// Keeps a capture surface alive while registered, so its address is not reused.
		var owner: AnyObject?
	}
	private var registrations: [Registration] = []

	// Sending side.
	private var headerChunks = UnsafeMutableBufferPointer<UnsafeRawBufferPointer>.allocate(capacity: 4096)
	private let staging: UnsafeMutableRawPointer?
	private let stagingBytes: Int
	private var stagingKey: UInt32 = 0
	private var stagingUsed = 0

	// Receiving side.
	private var destinationKey: UInt32 = 0
	private var destinationEnd: UnsafeMutableRawPointer?
	private var nextDestination: UnsafeMutableRawPointer?

	/// Whether this Mac has a Thunderbolt RDMA port with a peer on it.
	static var isAvailable: Bool {
		guard let port = openActivePort() else { return false }
		ibv_close_device(port.context)
		return true
	}

	/// Opens the first RDMA device whose port is active, which needs RDMA turned on at both ends of
	/// its cable.
	private static func openActivePort() -> (context: UnsafeMutablePointer<ibv_context>, lid: UInt16, name: String)? {
		var count: Int32 = 0
		guard let devices = ibv_get_device_list(&count) else { return nil }
		defer { ibv_free_device_list(devices) }
		for i in 0..<Int(count) {
			guard let device = devices[i], let context = ibv_open_device(device) else { continue }
			var port = ibv_port_attr()
			// ibv_query_port is a C macro, which Swift does not import; this is the function it expands to.
			if ___ibv_query_port(context, 1, &port) == 0, port.state == IBV_PORT_ACTIVE {
				return (context, port.lid, String(cString: ibv_get_device_name(device)))
			}
			ibv_close_device(context)
		}
		return nil
	}

	/// Sets up the device and queue pairs, not yet connected.
	/// - Parameter stagingBytes: For the sending side, room for one display of pixels.
	private init(role: Role, stream: ByteStream, stagingBytes: Int) throws {
		guard let port = Self.openActivePort() else { throw TransportError.rdma("no Thunderbolt RDMA port has a peer") }
		self.role = role
		self.stream = stream
		context = port.context
		deviceName = port.name
		deadlineNanos = role == .sending ? 10_000_000_000 : 2_000_000_000

		var gid = ibv_gid()
		guard ibv_query_gid(context, 1, Self.gidIndex, &gid) == 0, withUnsafeBytes(of: gid, { $0.contains { $0 != 0 } }) else {
			ibv_close_device(context)
			throw TransportError.rdma("\(port.name) has no GID at index \(Self.gidIndex)")
		}
		guard let protectionDomain = ibv_alloc_pd(context) else {
			ibv_close_device(context)
			throw TransportError.rdma("ibv_alloc_pd: \(String(cString: strerror(errno)))")
		}
		self.protectionDomain = protectionDomain
		guard let completionQueue = ibv_create_cq(context, 4096, nil, nil, 0) else {
			ibv_dealloc_pd(protectionDomain)
			ibv_close_device(context)
			throw TransportError.rdma("ibv_create_cq: \(String(cString: strerror(errno)))")
		}
		self.completionQueue = completionQueue

		var queuePairs: [UnsafeMutablePointer<ibv_qp>] = []
		var capacity = Int.max
		var failure: String?
		for _ in 0..<Self.queuePairCount {
			var attributes = ibv_qp_init_attr()
			attributes.send_cq = completionQueue
			attributes.recv_cq = completionQueue
			attributes.qp_type = IBV_QPT_UC
			attributes.sq_sig_all = 1
			attributes.cap = ibv_qp_cap(max_send_wr: 4095, max_recv_wr: 4095, max_send_sge: 1, max_recv_sge: 1, max_inline_data: 0)
			// The device has 3 queue pairs in all, shared by every process: another app using RDMA,
			// such as MokaScreen-RDMA-Bench, can leave none.
			guard let queuePair = ibv_create_qp(protectionDomain, &attributes) else {
				failure = "no free queue pairs (\(String(cString: strerror(errno)))); is another app using RDMA?"
				break
			}
			queuePairs.append(queuePair)
			var current = ibv_qp_attr()
			var granted = ibv_qp_init_attr()
			if ibv_query_qp(queuePair, &current, Int32(IBV_QP_CAP.rawValue), &granted) == 0 {
				capacity = min(capacity, Int(role == .sending ? granted.cap.max_send_wr : granted.cap.max_recv_wr))
			} else {
				capacity = min(capacity, 4095)
			}
			var initial = ibv_qp_attr()
			initial.qp_state = IBV_QPS_INIT
			initial.port_num = 1
			initial.pkey_index = 0
			initial.qp_access_flags = IBV_ACCESS_LOCAL_WRITE.rawValue
			let result = ibv_modify_qp(queuePair, &initial, Int32(IBV_QP_STATE.rawValue | IBV_QP_PKEY_INDEX.rawValue | IBV_QP_PORT.rawValue | IBV_QP_ACCESS_FLAGS.rawValue))
			if result != 0 {
				failure = "moving a queue pair to INIT: \(String(cString: strerror(result)))"
				break
			}
		}
		if failure == nil, capacity < Self.messageBytes / Self.queueFrameBytes {
			failure = "queues hold \(capacity) frames, fewer than one \(Self.messageBytes >> 20) MB message"
		}
		if let failure {
			for queuePair in queuePairs { ibv_destroy_qp(queuePair) }
			ibv_destroy_cq(completionQueue)
			ibv_dealloc_pd(protectionDomain)
			ibv_close_device(context)
			throw TransportError.rdma(failure)
		}
		self.queuePairs = queuePairs
		capacityFrames = capacity
		address = RDMAConnectMessage(queuePairs: queuePairs.map { $0.pointee.qp_num }, lid: port.lid, gid: withUnsafeBytes(of: gid) { Array($0) })

		outstandingFrames = .allocate(capacity: Self.queuePairCount)
		outstandingFrames.initialize(repeating: 0)
		completions = .allocate(capacity: Int(Self.completionBatch))
		completions.initialize(repeating: ibv_wc(), count: Int(Self.completionBatch))
		gatherEntry = .allocate(capacity: 1)
		gatherEntry.initialize(to: ibv_sge())
		sendRequest = .allocate(capacity: 1)
		sendRequest.initialize(to: ibv_send_wr())
		sendRequest.pointee.sg_list = gatherEntry
		sendRequest.pointee.num_sge = 1
		sendRequest.pointee.opcode = IBV_WR_SEND
		sendRequest.pointee.send_flags = IBV_SEND_SIGNALED.rawValue
		receiveRequest = .allocate(capacity: 1)
		receiveRequest.initialize(to: ibv_recv_wr())
		receiveRequest.pointee.sg_list = gatherEntry
		receiveRequest.pointee.num_sge = 1

		if stagingBytes > 0 {
			let rounded = (stagingBytes + 16_383) & ~16_383
			staging = UnsafeMutableRawPointer.allocate(byteCount: rounded, alignment: 16_384)
			self.stagingBytes = rounded
		} else {
			staging = nil
			self.stagingBytes = 0
		}
		registrations.reserveCapacity(Self.maximumRegistrations)
		if let staging {
			stagingKey = try key(for: UnsafeRawBufferPointer(start: staging, count: self.stagingBytes), owner: nil)
		}
	}

	deinit {
		for queuePair in queuePairs { ibv_destroy_qp(queuePair) }
		for registration in registrations { ibv_dereg_mr(registration.region) }
		ibv_destroy_cq(completionQueue)
		ibv_dealloc_pd(protectionDomain)
		ibv_close_device(context)
		staging?.deallocate()
		headerChunks.deallocate()
		outstandingFrames.deallocate()
		completions.deallocate()
		gatherEntry.deallocate()
		sendRequest.deallocate()
		receiveRequest.deallocate()
	}

	/// Connects this side's queue pairs to the other side's, in order.
	private func connect(to peer: RDMAConnectMessage) throws {
		guard peer.queuePairs.count == queuePairs.count, peer.gid.count == 16 else {
			throw TransportError.rdma("the other Mac offered \(peer.queuePairs.count) queue pairs, this one has \(queuePairs.count)")
		}
		var gid = ibv_gid()
		withUnsafeMutableBytes(of: &gid) { $0.copyBytes(from: peer.gid) }
		for (queuePair, peerNumber) in zip(queuePairs, peer.queuePairs) {
			var ready = ibv_qp_attr()
			ready.qp_state = IBV_QPS_RTR
			ready.path_mtu = IBV_MTU_4096
			ready.dest_qp_num = peerNumber
			ready.rq_psn = 0
			ready.ah_attr.dlid = peer.lid
			ready.ah_attr.port_num = 1
			ready.ah_attr.is_global = 1
			ready.ah_attr.grh.hop_limit = 1
			ready.ah_attr.grh.sgid_index = UInt8(Self.gidIndex)
			ready.ah_attr.grh.dgid = gid
			var result = ibv_modify_qp(queuePair, &ready, Int32(IBV_QP_STATE.rawValue | IBV_QP_AV.rawValue | IBV_QP_PATH_MTU.rawValue | IBV_QP_DEST_QPN.rawValue | IBV_QP_RQ_PSN.rawValue))
			guard result == 0 else { throw TransportError.rdma("moving a queue pair to RTR: \(String(cString: strerror(result)))") }
			var sending = ibv_qp_attr()
			sending.qp_state = IBV_QPS_RTS
			sending.sq_psn = 0
			result = ibv_modify_qp(queuePair, &sending, Int32(IBV_QP_STATE.rawValue | IBV_QP_SQ_PSN.rawValue))
			guard result == 0 else { throw TransportError.rdma("moving a queue pair to RTS: \(String(cString: strerror(result)))") }
		}
	}

	// MARK: - Negotiation

	/// On the extending Mac, after a `helloAck` that accepts RDMA: offers this Mac's queue pairs
	/// and connects to the display Mac's. Returns nil, having logged why, to keep pixels on the
	/// stream. Call with a read timeout set on `stream`.
	/// - Parameter frameBytes: One display of pixels, the most a frame can stage.
	/// - Throws: ``TransportError/rdma(_:)`` if the display Mac accepted but this Mac then failed
	///   to connect; the connection cannot go on, because the display Mac expects RDMA.
	static func offer(on stream: ByteStream, frameBytes: Int) throws -> RDMAPixelChannel? {
		let channel: RDMAPixelChannel
		do {
			channel = try RDMAPixelChannel(role: .sending, stream: stream, stagingBytes: frameBytes)
		} catch {
			Log.transport.info("Not offering RDMA: \(String(describing: error), privacy: .public)")
			return nil
		}
		try stream.writeHeader { channel.address.encode(into: $0) }
		// The display Mac starts sending clock pings and reports as soon as it accepts the session;
		// the few that arrive before its answer are of no use yet.
		var answer: RDMAConnectMessage?
		while answer == nil {
			answer = try stream.readHeader { header in
				WireHeader.type(header) == MessageType.rdmaConnect.rawValue ? try RDMAConnectMessage.decode(header) : nil
			}
		}
		guard let answer, !answer.queuePairs.isEmpty else {
			Log.transport.info("The display Mac declined RDMA; pixels go over TCP")
			return nil
		}
		try channel.connect(to: answer)
		Log.transport.info("Pixels go over RDMA on \(channel.deviceName, privacy: .public)")
		return channel
	}

	/// On the display Mac, answering an `rdmaConnect` offer: connects to the extending Mac's queue
	/// pairs and replies with this Mac's, or replies with a refusal and returns nil to keep pixels
	/// on the stream.
	/// - Throws: ``TransportError`` only if the reply cannot be written.
	static func answer(_ offer: RDMAConnectMessage, on stream: ByteStream) throws -> RDMAPixelChannel? {
		var channel: RDMAPixelChannel?
		do {
			let candidate = try RDMAPixelChannel(role: .receiving, stream: stream, stagingBytes: 0)
			try candidate.connect(to: offer)
			channel = candidate
		} catch {
			Log.transport.info("Declining RDMA: \(String(describing: error), privacy: .public)")
		}
		let reply = channel?.address ?? .refusal
		try stream.writeHeader { reply.encode(into: $0) }
		if let channel {
			Log.transport.info("Pixels arrive over RDMA on \(channel.deviceName, privacy: .public)")
		}
		return channel
	}

	// MARK: - PixelChannel

	func writeFrame(_ chunks: UnsafeBufferPointer<UnsafeRawBufferPointer>, isPixels: UnsafeBufferPointer<Bool>, source: PixelSource) throws {
		if headerChunks.count < chunks.count {
			headerChunks.deallocate()
			headerChunks = .allocate(capacity: chunks.count)
		}
		var headerCount = 0
		for i in 0..<chunks.count where !isPixels[i] {
			headerChunks[headerCount] = chunks[i]
			headerCount += 1
		}
		// Headers first: the display Mac posts each rectangle's receives once it has read the
		// rectangle's header, and the sends below wait for those receives.
		try stream.write(UnsafeBufferPointer(rebasing: headerChunks[0..<headerCount]))

		let sourceKey = try key(for: source.memory, owner: source.owner)
		posted = 0
		completed = 0
		messageIndex = 0
		stagingUsed = 0
		var first = 0
		while first < chunks.count {
			guard isPixels[first] else {
				first += 1
				continue
			}
			var end = first + 1
			while end < chunks.count, isPixels[end] {
				end += 1
			}
			try sendRectangle(chunks, first..<end, source: source.memory, sourceKey: sourceKey)
			first = end
		}
		while completed < posted {
			try reap()
		}
	}

	/// Sends one rectangle's pixels, the pixel chunks between two headers.
	private func sendRectangle(_ chunks: UnsafeBufferPointer<UnsafeRawBufferPointer>, _ range: Range<Int>, source: UnsafeRawBufferPointer, sourceKey: UInt32) throws {
		let only = chunks[range.lowerBound]
		if range.count == 1, let start = only.baseAddress, let sourceStart = source.baseAddress,
		   start >= sourceStart, start + only.count <= sourceStart + source.count {
			var offset = 0
			while offset < only.count {
				let length = min(Self.messageBytes, only.count - offset)
				try post(start + offset, length: length, key: sourceKey)
				offset += length
			}
			return
		}

		var total = 0
		for i in range {
			total += chunks[i].count
		}
		guard let staging, stagingUsed + total <= stagingBytes else {
			throw fail("a frame's pixels exceed one display")
		}
		var chunk = range.lowerBound
		var chunkOffset = 0
		var offset = 0
		while offset < total {
			let length = min(Self.messageBytes, total - offset)
			let destination = staging + stagingUsed + offset
			var copied = 0
			while copied < length {
				let piece = chunks[chunk]
				let count = min(piece.count - chunkOffset, length - copied)
				(destination + copied).copyMemory(from: piece.baseAddress! + chunkOffset, byteCount: count)
				copied += count
				chunkOffset += count
				if chunkOffset == piece.count {
					chunk += 1
					chunkOffset = 0
				}
			}
			try post(destination, length: length, key: stagingKey)
			offset += length
		}
		stagingUsed += total
	}

	func beginFrame(destination: UnsafeMutableRawBufferPointer, owner: AnyObject) throws {
		destinationKey = try key(for: UnsafeRawBufferPointer(destination), owner: owner)
		nextDestination = destination.baseAddress
		destinationEnd = destination.baseAddress.map { $0 + destination.count }
		posted = 0
		completed = 0
		messageIndex = 0
	}

	func receivePixels(into buffer: UnsafeMutableRawPointer, count: Int) throws {
		// The sender cuts messages from each rectangle's start, so receives must follow the same
		// rectangles in the same order, back to back in the slot.
		guard buffer == nextDestination, let destinationEnd, buffer + count <= destinationEnd else {
			throw fail("pixels received out of order")
		}
		var offset = 0
		while offset < count {
			let length = min(Self.messageBytes, count - offset)
			try post(buffer + offset, length: length, key: destinationKey)
			offset += length
		}
		nextDestination = buffer + count
	}

	func finishFrame() throws {
		while completed < posted {
			try reap()
		}
	}

	func close() {
		guard !closed.exchange(true, ordering: .acquiringAndReleasing) else { return }
		flush()
	}

	// MARK: - Posting and completions

	/// Posts the frame's next message, on queue pair `messageIndex` mod ``queuePairCount``, once
	/// that queue has room for it.
	private func post(_ address: UnsafeRawPointer, length: Int, key: UInt32) throws {
		let queue = messageIndex % Self.queuePairCount
		let frames = (length + Self.queueFrameBytes - 1) / Self.queueFrameBytes
		while outstandingFrames[queue] > 0, outstandingFrames[queue] + frames > capacityFrames {
			try reap()
		}
		gatherEntry.pointee = ibv_sge(addr: UInt64(UInt(bitPattern: address)), length: UInt32(length), lkey: key)
		let id = UInt64(queue) << 32 | UInt64(frames)
		let result: Int32
		switch role {
		case .sending:
			sendRequest.pointee.wr_id = id
			var bad: UnsafeMutablePointer<ibv_send_wr>?
			result = ibv_post_send(queuePairs[queue], sendRequest, &bad)
		case .receiving:
			receiveRequest.pointee.wr_id = id
			var bad: UnsafeMutablePointer<ibv_recv_wr>?
			result = ibv_post_recv(queuePairs[queue], receiveRequest, &bad)
		}
		guard result == 0 else {
			throw fail("posting \(length) bytes: \(String(cString: strerror(result)))")
		}
		outstandingFrames[queue] += frames
		posted += 1
		messageIndex += 1
	}

	/// Waits for at least one completion and accounts for every one that has arrived.
	private func reap() throws {
		let deadline = HostClock.now &+ deadlineNanos
		while true {
			if closed.load(ordering: .relaxed) {
				throw TransportError.closed
			}
			let count = ibv_poll_cq(completionQueue, Self.completionBatch, completions)
			if count < 0 {
				throw fail("polling completions failed")
			}
			if count > 0 {
				for i in 0..<Int(count) {
					let completion = completions[i]
					guard completion.status == IBV_WC_SUCCESS else {
						throw fail("\(role == .sending ? "send" : "receive") completed with \(String(cString: ibv_wc_status_str(completion.status)))")
					}
					outstandingFrames[Int(completion.wr_id >> 32)] -= Int(completion.wr_id & 0xFFFF_FFFF)
					completed += 1
				}
				return
			}
			if HostClock.now > deadline {
				throw fail("no \(role == .sending ? "send" : "receive") completed within \(deadlineNanos / 1_000_000) ms")
			}
			usleep(Self.pollNapMicros)
		}
	}

	/// Stops both queue pairs and returns the error to throw. Moving a queue pair to the error
	/// state flushes its posted requests, so no more pixels land in a slot that is about to be
	/// handed back for reuse.
	private func fail(_ reason: String) -> TransportError {
		let wasClosed = closed.exchange(true, ordering: .acquiringAndReleasing)
		flush()
		return wasClosed ? .closed : .rdma(reason)
	}

	private func flush() {
		for queuePair in queuePairs {
			var attributes = ibv_qp_attr()
			attributes.qp_state = IBV_QPS_ERR
			ibv_modify_qp(queuePair, &attributes, Int32(IBV_QP_STATE.rawValue))
		}
	}

	/// The local key of a registered region covering `memory`, registering it on first use.
	private func key(for memory: UnsafeRawBufferPointer, owner: AnyObject?) throws -> UInt32 {
		guard let start = memory.baseAddress else { throw fail("no memory to register") }
		for i in registrations.indices where registrations[i].start == start && registrations[i].count >= memory.count {
			return registrations[i].region.pointee.lkey
		}
		// Only between frames, when no request uses any region.
		if registrations.count == Self.maximumRegistrations {
			ibv_dereg_mr(registrations.removeFirst().region)
		}
		let began = HostClock.now
		guard let region = ibv_reg_mr(protectionDomain, UnsafeMutableRawPointer(mutating: start), memory.count, Int32(IBV_ACCESS_LOCAL_WRITE.rawValue)) else {
			throw fail("registering \(memory.count) bytes: \(String(cString: strerror(errno)))")
		}
		registrations.append(Registration(start: start, count: memory.count, region: region, owner: owner))
		let megabytes = Double(memory.count) / 1e6
		let millis = Double(HostClock.now &- began) / 1e6
		Log.transport.info("Registered \(megabytes, format: .fixed(precision: 1), privacy: .public) MB for RDMA in \(millis, format: .fixed(precision: 2), privacy: .public) ms")
		return region.pointee.lkey
	}
}
