// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import Foundation

/// Carries the pixels of each frame from the extending Mac to the display Mac.
///
/// Frame and rectangle headers, and every other message, travel on the ``ByteStream``. A pixel
/// channel decides how the pixels that belong to each rectangle header travel. Over TCP they
/// follow their header on the same stream. RDMA over Thunderbolt only offers fixed-size
/// messages into receives posted in advance (Apple TN3205), so a stream of bytes cannot carry
/// pixels zero-copy there. That is why pixels have their own channel next to the stream
/// instead of hiding behind it, and why the receiver names each rectangle's destination before
/// waiting for the frame to arrive.
///
/// Calls block. The sending side calls ``writeFrame(_:isPixels:source:)`` from one thread; the
/// receiving side calls ``beginFrame(destination:)``, ``receivePixels(into:count:)`` and
/// ``finishFrame()`` from one thread. ``close()`` may be called from any thread.
protocol PixelChannel: AnyObject {
	/// Sends one frame. `chunks` holds the frame's headers and pixels in wire order, and
	/// `isPixels[i]` is true when `chunks[i]` is pixels. The chunks must stay valid until the call
	/// returns.
	/// - Parameter source: The memory every pixel chunk lies in, so a channel can register it once.
	/// - Throws: ``TransportError`` if the connection fails or is closed.
	func writeFrame(_ chunks: UnsafeBufferPointer<UnsafeRawBufferPointer>, isPixels: UnsafeBufferPointer<Bool>, source: PixelSource) throws

	/// Starts receiving a frame whose pixels all go into `destination`, in the order its
	/// rectangles arrive and with no gaps.
	/// - Parameter owner: Owns `destination`; kept alive while a channel has it registered.
	/// - Throws: ``TransportError`` if the connection fails or is closed.
	func beginFrame(destination: UnsafeMutableRawBufferPointer, owner: AnyObject) throws

	/// Receives the next `count` pixel bytes of the current frame into `buffer`. May return before
	/// they have arrived; ``finishFrame()`` waits for them.
	/// - Throws: ``TransportError`` if the connection fails or is closed.
	func receivePixels(into buffer: UnsafeMutableRawPointer, count: Int) throws

	/// Returns once every pixel byte of the current frame has arrived.
	/// - Throws: ``TransportError`` if the connection fails or is closed.
	func finishFrame() throws

	/// Stops the channel, unblocking any call in progress, which then throws.
	func close()
}

/// The memory a frame's pixels are sent from: in the app, a capture IOSurface.
struct PixelSource {
	/// Every byte the frame's pixel chunks may point into.
	var memory: UnsafeRawBufferPointer
	/// Owns `memory`. A channel that registers the memory keeps this alive while registered, so
	/// the address cannot be reused by other memory underneath the registration.
	var owner: AnyObject
}

/// A ``PixelChannel`` that sends each rectangle's pixels right after its header on the
/// ``ByteStream``, so a frame is one uninterrupted gathered write.
final class StreamPixelChannel: PixelChannel {
	private let stream: ByteStream

	/// Sends and receives pixels inline on `stream`.
	init(stream: ByteStream) {
		self.stream = stream
	}

	func writeFrame(_ chunks: UnsafeBufferPointer<UnsafeRawBufferPointer>, isPixels: UnsafeBufferPointer<Bool>, source: PixelSource) throws {
		try stream.write(chunks)
	}

	func beginFrame(destination: UnsafeMutableRawBufferPointer, owner: AnyObject) throws {}

	func receivePixels(into buffer: UnsafeMutableRawPointer, count: Int) throws {
		try stream.read(into: buffer, count: count)
	}

	func finishFrame() throws {}

	func close() {
		stream.close()
	}
}
