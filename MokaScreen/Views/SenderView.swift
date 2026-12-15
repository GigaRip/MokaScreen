// -----------------------------------------------------------------------------
// Copyright © 2026 GigaRip LLC.
//
// Licensed under the MIT License or the Apache License, Version 2.0, at your
// option. See LICENSE-MIT and LICENSE-APACHE in the repository root.
//
// SPDX-License-Identifier: MIT OR Apache-2.0
// -----------------------------------------------------------------------------

import SwiftUI

struct SenderView: View {
	@Environment(AppModel.self) private var model
	@Bindable var session: SenderSession
	@AppStorage(StatisticsPreference.key) private var showsStatistics = false

	var body: some View {
		VStack(alignment: .leading, spacing: 18) {
			RoleHeader(symbol: Role.sender.symbolName, title: "Extending this Mac", status: session.status.label, isActive: session.status.isConnected)

			if session.status == .needsPermission {
				PermissionCallout(reopen: model.relaunch)
			}

			if session.inputNeedsPermission {
				InputPermissionCallout()
			}

			InfoSection {
				if let performance = session.performanceSummary {
					InfoRow(label: "Performance") {
						Text(performance).monospacedDigit()
					}
				}
				InfoRow("Extended display", session.displayDescription)
				InfoRow(label: "Shape") {
					Picker("Shape", selection: $session.shape) {
						ForEach(DisplayShape.available(on: session.receiverPanel)) { Text($0.title(on: session.receiverPanel)).tag($0) }
					}
					.labelsHidden()
					.fixedSize()
					.disabled(session.isRunning)
				}
				InfoRow("Thunderbolt", model.bridge.summary)
				if showsStatistics {
					BridgeDetailRows(bridge: model.bridge)
				}
				if session.receivers.count > 1 {
					InfoRow(label: "Display Mac") {
						Picker("Display Mac", selection: $session.preferredReceiver) {
							ForEach(session.receivers, id: \.self) { Text($0).tag(Optional($0)) }
						}
						.labelsHidden()
						.fixedSize()
					}
				}
			}

			// Nothing can be measured until Screen Recording is allowed.
			if showsStatistics, session.status != .needsPermission {
				if LatencyBreakdown.hasMeasurements(stats: session.stats, history: session.history) {
					LatencyBreakdown(stats: session.stats, history: session.history, refreshRate: session.refreshRate ?? 120)
				}
				InfoSection {
					SenderStatsView(stats: session.stats)
					InfoRow(label: "Record to a CSV file") {
						Toggle("Record to a CSV file", isOn: $session.recordsStats)
							.labelsHidden()
							.toggleStyle(.switch)
							.controlSize(.small)
					}
					if let url = session.recordingURL, session.recordsStats {
						Text(url.path(percentEncoded: false))
							.font(.caption)
							.foregroundStyle(.secondary)
							.textSelection(.enabled)
							.frame(maxWidth: .infinity, alignment: .leading)
					}
				}
			}

			if let error = session.lastError {
				Text(error)
					.font(.callout)
					.foregroundStyle(.secondary)
			}

			HStack {
				Button("Change Role") { model.reset() }
				Button("Arrange Displays…") {
					NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
				}
				Spacer()
				if session.isRunning {
					Button("Stop") { session.stop() }
				} else {
					Button("Start") { session.start() }
						.keyboardShortcut(.defaultAction)
				}
			}
		}
	}
}

private extension SenderSession.Status {
	var isConnected: Bool {
		if case .connected = self { return true }
		return false
	}
}

/// Title, status line, and a state light.
struct RoleHeader: View {
	let symbol: String
	let title: String
	let status: String
	let isActive: Bool

	var body: some View {
		HStack(spacing: 14) {
			Image(systemName: symbol)
				.font(.system(size: 30, weight: .light))
				.frame(width: 44)
			VStack(alignment: .leading, spacing: 2) {
				Text(title).font(.title2.weight(.semibold))
				HStack(spacing: 6) {
					Circle()
						.fill(isActive ? Color.green : Color.secondary.opacity(0.5))
						.frame(width: 8, height: 8)
					Text(status).foregroundStyle(.secondary)
				}
			}
		}
	}
}

/// Asks for the Accessibility permission, which lets this Mac accept the other MacBook's
/// keyboard and trackpad. Shown while Settings › Share the keyboard and trackpad is on without it.
private struct InputPermissionCallout: View {
	var body: some View {
		HStack(alignment: .top, spacing: 14) {
			Image(systemName: "keyboard")
				.font(.system(size: 24))
				.foregroundStyle(.orange)
				.frame(width: 32)
			VStack(alignment: .leading, spacing: 10) {
				Text("Allow Accessibility")
					.font(.headline)
				Text("To use the other MacBook's keyboard and trackpad, turn on \(appNameInPrivacySettings) in Privacy & Security › Accessibility, or turn off Share the keyboard and trackpad in MokaScreen's Settings.")
					.foregroundStyle(.secondary)
					.fixedSize(horizontal: false, vertical: true)
				Button("Open Privacy Settings") {
					NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
				}
				.buttonStyle(.borderedProminent)
				.padding(.top, 2)
			}
		}
		.padding(14)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
	}
}

/// The name Privacy & Security lists this build under: "MokaScreen Dev" for Debug builds, which
/// have their own bundle ID and so their own grants, separate from the installed app's.
private let appNameInPrivacySettings = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MokaScreen"

#if DEBUG
/// Development-signed builds are never added to the Screen Recording list on their own (seen on
/// macOS 27.2: tccd answers "does not allow prompting; returning denied" and adds no entry, from
/// DerivedData or /Applications alike), so the build is dragged in from Finder. The grant is
/// keyed to the bundle ID and signing certificate, not the path.
private let screenRecordingSteps = "Drag \(appNameInPrivacySettings) from the Finder window into Privacy & Security › Screen & System Audio Recording, turn it on, then reopen it."
#else
private let screenRecordingSteps = "Turn on \(appNameInPrivacySettings) in Privacy & Security › Screen & System Audio Recording, then reopen it."
#endif

/// Asks for Screen Recording permission. macOS applies a new grant only to a newly opened
/// app, so the second step is reopening MokaScreen rather than trying again in place.
private struct PermissionCallout: View {
	let reopen: () -> Void

	var body: some View {
		HStack(alignment: .top, spacing: 14) {
			Image(systemName: "lock.display")
				.font(.system(size: 26))
				.foregroundStyle(.orange)
				.frame(width: 32)
			VStack(alignment: .leading, spacing: 10) {
				Text("Allow Screen Recording")
					.font(.headline)
				Text("MokaScreen reads the extended display with Screen Recording. \(screenRecordingSteps)")
					.foregroundStyle(.secondary)
					.fixedSize(horizontal: false, vertical: true)
				HStack {
					Button("Open Privacy Settings") {
						NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
						#if DEBUG
						NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
						#endif
					}
					.buttonStyle(.borderedProminent)
					Button("Reopen \(appNameInPrivacySettings)", action: reopen)
				}
				.padding(.top, 2)
			}
		}
		.padding(14)
		.frame(maxWidth: .infinity, alignment: .leading)
		.background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
	}
}
