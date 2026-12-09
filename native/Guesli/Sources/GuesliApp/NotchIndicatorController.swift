import AppKit
import SwiftUI

// Ported from Muesli-HQ/muesli's notch indicator without Quill, computer use,
// feedback capture, meeting transcript and dictation-overlap presentation.

enum NotchStatus: Equatable {
    case loading, warning, success
}

enum NotchOutcome: Equatable {
    case success, needsInput

    var color: NSColor {
        switch self {
        case .success: return .systemGreen
        case .needsInput: return .systemYellow
        }
    }
}

/// Visual noise gate only; never changes captured audio or transcription.
enum NotchWaveformLevel {
    static func amplitude(decibels: Float) -> CGFloat {
        guard decibels.isFinite, decibels > -50 else { return 0 }
        let normalized = CGFloat(min(1, (decibels + 50) / 30))
        return normalized * normalized
    }
}

struct NotchActivityVisibility {
    private(set) var active = false
    private(set) var dismissAt: Date?

    mutating func update(active: Bool, now: Date) -> Bool {
        let wasActive = self.active
        if active {
            dismissAt = nil
        } else if self.active {
            // Defer only to the next UI turn so the synchronous successful-paste
            // callback can request its completion pulse. No idle grace period.
            dismissAt = now
        }
        self.active = active
        return active || wasActive || (dismissAt.map { now < $0 } ?? false)
    }

    mutating func complete(now: Date) {
        guard !active else { return }
        dismissAt = now.addingTimeInterval(NotchCompletionTiming.duration)
    }
}

/// Screen coordinates come from AppKit, in points, including nonzero display origins.
struct NotchIndicatorGeometry: Equatable {
    let cutout: CGRect
    private(set) var leftWingWidth: CGFloat
    private(set) var rightWingWidth: CGFloat

    init(cutout: CGRect, wingWidth: CGFloat) {
        self.cutout = cutout
        rightWingWidth = cutout.width > 0 ? min(wingWidth, 78) : wingWidth
        leftWingWidth = rightWingWidth
    }

    static func resolve(screen: CGRect, topInset: CGFloat, left: CGRect?, right: CGRect?) -> Self? {
        guard topInset.isFinite, topInset > 0, topInset < screen.height / 4,
              let left, let right,
              left.width > 0, right.width > 0,
              left.maxX < right.minX,
              left.minX >= screen.minX, right.maxX <= screen.maxX,
              abs(left.maxY - screen.maxY) < 1,
              abs(right.maxY - screen.maxY) < 1 else { return nil }
        let width = right.minX - left.maxX
        guard width < screen.width / 2 else { return nil }
        let wing = min(110, left.width, right.width)
        guard wing >= 80 else { return nil }
        return Self(cutout: CGRect(x: left.maxX, y: screen.maxY - topInset,
                                  width: width, height: topInset), wingWidth: wing)
    }

    /// External displays use the same surface, with no space reserved for a camera.
    static func presentation(screen: CGRect, visibleFrame: CGRect, topInset: CGFloat,
                             left: CGRect?, right: CGRect?) -> Self {
        if let physical = resolve(screen: screen, topInset: topInset, left: left, right: right) {
            return physical
        }
        // Keep controls usable when the menu bar is hidden, and stay at the screen's top edge.
        let height = max(CGFloat(28), min(32, screen.maxY - visibleFrame.maxY))
        return Self(cutout: CGRect(x: screen.midX, y: screen.maxY - height, width: 0, height: height),
                    wingWidth: min(110, screen.width / 2))
    }

    func frame() -> CGRect {
        let height = cutout.height
        return CGRect(x: cutout.minX - leftWingWidth, y: cutout.maxY - height,
                      width: leftWingWidth + cutout.width + rightWingWidth, height: height)
    }

    var hasRoomForRecordingControls: Bool {
        min(leftWingWidth, rightWingWidth) >= 22
    }

    func clearingMenuBar(_ items: [CGRect]) -> Self {
        guard cutout.width > 0 else { return self }
        var result = self
        for item in items where item.intersects(frame()) {
            if item.minX >= cutout.maxX {
                result.rightWingWidth = min(result.rightWingWidth, item.minX - cutout.maxX)
            } else if item.maxX <= cutout.minX {
                result.leftWingWidth = min(result.leftWingWidth, cutout.minX - item.maxX)
            }
        }
        return result
    }

    func expandedOriginX(width: CGFloat, in screen: CGRect) -> CGFloat {
        min(max(cutout.midX - width / 2, screen.minX), screen.maxX - width)
    }
}

@MainActor
private final class NotchIndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns only presentation; recording and meeting state remain in the existing controller.
@MainActor
final class NotchIndicatorController {
    private var panel: NSPanel?
    private var statusPanel: NSPanel?
    private var geometry: NotchIndicatorGeometry?
    private var title = ""
    private var detail = ""
    private var recording = false
    private var paused = false
    private var meeting = false
    private var handsFree = false
    private var cancellable = true
    private var activationID = 0
    private var completionID = 0
    private var dismissActivity: DispatchWorkItem?
    private var visibility = NotchActivityVisibility()
    private var icon = NSImage()
    private var accent = RecordingIndicatorPalette.accent(hex: "")
    private var screenBounds = CGRect.zero
    private(set) var outcome: NotchOutcome?
    private(set) var status: NotchStatus?
    private(set) var statusMessage: String?
    private(set) var statusDismissAt: Date?
    // AppKit can keep an ordered panel marked visible while WindowServer omits it
    // from the current desktop. Query just our own window; no screen capture.
    private var recordingPanelCheck: Task<Void, Never>?
    var onRecordingPanelUnavailable: (() -> Void)?
    private let isPanelOnScreen: @MainActor (NSPanel) async -> Bool

    static func windowServerShows(_ panel: NSPanel) async -> Bool {
        let id = CGWindowID(panel.windowNumber)
        return await Task.detached {
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
            return info?.first?[kCGWindowIsOnscreen as String] as? Bool == true
        }.value
    }

    private let baseGeometry: @MainActor (NSScreen) -> NotchIndicatorGeometry?
    private let scansMenuBar: Bool
    private var menuBarItems: [CGRect] = []
    private var clearanceTask: Task<Void, Never>?

    private func resolveGeometry(_ screen: NSScreen) -> NotchIndicatorGeometry? {
        baseGeometry(screen)?.clearingMenuBar(menuBarItems)
    }

    init(resolveGeometry: (@MainActor (NSScreen) -> NotchIndicatorGeometry?)? = nil,
         isPanelOnScreen: @escaping @MainActor (NSPanel) async -> Bool = NotchIndicatorController.windowServerShows) {
        self.isPanelOnScreen = isPanelOnScreen
        self.baseGeometry = resolveGeometry ?? NotchIndicatorController.geometry
        self.scansMenuBar = resolveGeometry == nil
    }

    var onOpenHome: (() -> Void)?
    var onCancel: (() -> Void)?
    var onToggleMeetingPause: (() -> Void)?
    var onStopMeeting: (() -> Void)?
    var onStopRecording: (() -> Void)?
    var powerProvider: (() -> Float)?

    var isVisible: Bool { panel?.isVisible == true }
    var screenFrame: CGRect? { isVisible ? panel?.frame : nil }

    static func geometry(for screen: NSScreen) -> NotchIndicatorGeometry? {
        NotchIndicatorGeometry.presentation(screen: screen.frame, visibleFrame: screen.visibleFrame,
            topInset: screen.safeAreaInsets.top,
            left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    /// Window bounds only (CGWindowListCopyWindowInfo), never a screen image.
    private nonisolated static func menuBarItemFrames(desktopTop: CGFloat, level: Int) -> [CGRect] {
        guard let owner = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] else { return [] }
        return windows.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerPID as String] as? Int32 == owner.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == level,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return CGRect(x: rect.minX, y: desktopTop - rect.maxY, width: rect.width, height: rect.height)
        }
    }

    private func refreshMenuBarClearance(on screen: NSScreen) {
        clearanceTask?.cancel()
        guard let base = baseGeometry(screen), base.cutout.width > 0,
              let desktopTop = NSScreen.screens.first?.frame.maxY else { return }
        let scansMenuBar = self.scansMenuBar
        let level = NSWindow.Level.statusBar.rawValue
        clearanceTask = Task { [weak self] in
            // Give Control Centre time to place its microphone item after capture starts.
            if self?.recording == true {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            let items = scansMenuBar ? await Task.detached {
                Self.menuBarItemFrames(desktopTop: desktopTop, level: level)
            }.value : []
            guard !Task.isCancelled, let self else { return }
            self.menuBarItems = items
            let updated = base.clearingMenuBar(items)
            if self.recording && !updated.hasRoomForRecordingControls {
                self.onRecordingPanelUnavailable?()
            } else if self.geometry != updated {
                self.geometry = updated
                self.render()
            }
        }
    }

    @discardableResult
    func show(on screen: NSScreen, title: String, detail: String,
              recording: Bool, paused: Bool, meeting: Bool, handsFree: Bool, active: Bool,
              cancellable: Bool = true, icon: NSImage, accent: NSColor, status: NotchStatus? = nil, statusMessage: String? = nil) -> Bool {
        guard let geometry = resolveGeometry(screen) else { hide(); return false }
        if !recording { cancelRecordingPanelCheck() }
        self.status = status
        self.statusMessage = status == nil ? nil : statusMessage
        statusDismissAt = nil
        outcome = status == .warning ? .needsInput : (status == .success ? .success : nil)
        dismissActivity?.cancel()
        dismissActivity = nil
        let now = Date()
        if active && !visibility.active {
            activationID += 1
            completionID = 0
        }
        guard visibility.update(active: active, now: now) else {
            hide()
            // Supported but intentionally hidden: do not show the floating fallback.
            return true
        }
        self.icon = icon
        self.screenBounds = screen.visibleFrame
        self.accent = accent
        self.geometry = geometry
        self.title = title
        self.detail = detail
        self.recording = recording
        self.paused = paused
        self.meeting = meeting
        self.handsFree = handsFree
        self.cancellable = cancellable
        if panel == nil {
            panel = makePanel(frame: geometry.frame())
        }
        render()
        panel?.orderFrontRegardless()
        if recording, let panel {
            verifyRecordingPanel(panel)
        }
        refreshMenuBarClearance(on: screen)
        scheduleDismissal()
        return true
    }

    private func makePanel(frame: CGRect) -> NSPanel {
        let panel = NotchIndicatorPanel(contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    private func verifyRecordingPanel(_ initialPanel: NSPanel) {
        guard recordingPanelCheck == nil else { return }
        recordingPanelCheck = Task { @MainActor [weak self] in
            var candidate = initialPanel
            for attempt in 0..<2 {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.panel === candidate, self.recording else { return }
                let visible = await self.isPanelOnScreen(candidate)
                guard !Task.isCancelled, self.panel === candidate, self.recording else { return }
                if visible {
                    self.recordingPanelCheck = nil
                    return
                }
                if attempt == 0 {
                    let replacement = self.makePanel(frame: candidate.frame)
                    candidate.orderOut(nil)
                    candidate.contentView = nil
                    candidate.close()
                    self.panel = replacement
                    self.render()
                    replacement.orderFrontRegardless()
                    candidate = replacement
                } else {
                    self.recordingPanelCheck = nil
                    self.onRecordingPanelUnavailable?()
                }
            }
        }
    }

    func cancelRecordingPanelCheck() {
        recordingPanelCheck?.cancel()
        recordingPanelCheck = nil
    }

    private func scheduleDismissal() {
        dismissActivity?.cancel()
        dismissActivity = nil
        if let deadline = visibility.dismissAt {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.visibility.active,
                      self.visibility.dismissAt == deadline else { return }
                self.hide()
            }
            dismissActivity = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: work)
        }
    }

    func hide() {
        cancelRecordingPanelCheck()
        clearanceTask?.cancel()
        status = nil
        statusMessage = nil
        statusDismissAt = nil
        outcome = nil
        statusPanel?.orderOut(nil)
        statusPanel?.contentView = nil
        dismissActivity?.cancel()
        dismissActivity = nil
        visibility = NotchActivityVisibility()
        completionID = 0
        panel?.orderOut(nil)
        // Releasing the hosted view cancels waveform/activation tasks while hidden.
        panel?.contentView = nil
    }

    /// Geometry-only update for a visible status: keep its message and original dismissal.
    /// Returns false when the target display cannot host the notch.
    @discardableResult
    func refreshStatusPlacement(on screen: NSScreen?) -> Bool {
        guard status != nil else { return false }
        guard let screen, let resolved = resolveGeometry(screen) else { return false }
        screenBounds = screen.visibleFrame
        geometry = resolved
        render()
        panel?.orderFrontRegardless()
        refreshMenuBarClearance(on: screen)
        return true
    }

    @discardableResult
    func showStatus(on screen: NSScreen, kind: NotchStatus, message: String, icon: NSImage,
                    accent: NSColor, duration: TimeInterval? = nil) -> Bool {
        if duration == nil, status == kind, statusMessage == message, isVisible {
            return refreshStatusPlacement(on: screen)
        }
        let title: String
        switch kind {
        case .loading: title = String(localized: "Working")
        case .warning: title = String(localized: "Notice")
        case .success: title = String(localized: "Done")
        }
        guard show(on: screen, title: title, detail: message, recording: false,
                   paused: false, meeting: false, handsFree: false, active: true,
                   icon: icon, accent: accent, status: kind, statusMessage: message) else { return false }
        if let duration {
            statusDismissAt = Date().addingTimeInterval(duration)
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            dismissActivity = work
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        }
        return true
    }

    func showCompletion() {
        guard outcome == nil, isVisible, !visibility.active else { return }
        visibility.complete(now: Date())
        completionID += 1
        render()
        scheduleDismissal()
    }

    private func render() {
        guard let geometry, let panel else { return }
        panel.setFrame(geometry.frame(), display: true)
        let view = NotchIndicatorView(geometry: geometry, active: visibility.active, activationID: activationID,
            completionID: completionID, handsFree: handsFree, accent: accent,
            title: title, detail: detail, recording: recording, paused: paused, meeting: meeting,
            icon: icon, outcome: outcome, isStatus: status != nil,
            canCancel: cancellable || outcome != nil || status != nil,
            onCancel: { [weak self] in self?.cancelOrDismiss() },
            onToggleMeetingPause: { [weak self] in self?.onToggleMeetingPause?() },
            onStopMeeting: { [weak self] in self?.onStopMeeting?() },
            onStopRecording: { [weak self] in self?.onStopRecording?() },
            onOpenHome: { [weak self] in self?.onOpenHome?() },
            power: { [weak self] in self?.powerProvider?() ?? -160 })
        if let hosting = panel.contentView as? NSHostingView<NotchIndicatorView> {
            hosting.rootView = view
        } else {
            panel.contentView = NSHostingView(rootView: view)
        }
        renderStatus()
    }

    private func renderStatus() {
        guard let geometry, visibility.active, status != nil, let statusMessage else {
            statusPanel?.orderOut(nil)
            statusPanel?.contentView = nil
            return
        }
        if statusPanel == nil { statusPanel = makePanel(frame: .zero) }
        let width = min(CGFloat(380), screenBounds.width)
        let frame = CGRect(x: geometry.expandedOriginX(width: width, in: screenBounds),
            y: max(screenBounds.minY, geometry.cutout.minY - 64), width: width, height: 64)
        let view = NotchStatusView(message: statusMessage)
        if let hosting = statusPanel?.contentView as? NSHostingView<NotchStatusView> {
            hosting.rootView = view
        } else { statusPanel?.contentView = NSHostingView(rootView: view) }
        statusPanel?.setFrame(frame, display: true)
        statusPanel?.orderFrontRegardless()
    }

    private func cancelOrDismiss() {
        if status != nil { hide() } else { onCancel?() }
    }
}

private struct NotchStatusView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(2)
            .help(message)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18))
            .preferredColorScheme(.dark)
    }
}

private struct NotchIndicatorView: View {
    private static let recordingMark = MenuBarIconRenderer.make()

    let geometry: NotchIndicatorGeometry
    let active: Bool
    let activationID: Int
    let completionID: Int
    let handsFree: Bool
    let accent: NSColor
    let title: String
    let detail: String
    let recording: Bool
    let paused: Bool
    let meeting: Bool
    let icon: NSImage
    let outcome: NotchOutcome?
    let isStatus: Bool
    /// Dictation processing cannot be cancelled, so the notch must not offer it.
    let canCancel: Bool
    let onCancel: () -> Void
    let onToggleMeetingPause: () -> Void
    let onStopMeeting: () -> Void
    let onStopRecording: () -> Void
    let onOpenHome: () -> Void
    let power: () -> Float

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var edgeIntensity = 0.18

    private var silhouette: UnevenRoundedRectangle {
        UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12)
    }

    private var waveformWidth: CGFloat {
        let controlWidth: CGFloat = active ? (meeting ? 40 : (recording && handsFree ? 42 : 22)) : 0
        let gaps: CGFloat = active ? ((meeting || (recording && handsFree)) ? 8 : 4) : 0
        return max(0, min(58, geometry.rightWingWidth - 12 - controlWidth - gaps))
    }

    var body: some View {
        HStack(spacing: 0) {
            if geometry.cutout.width > 0 && min(geometry.leftWingWidth, geometry.rightWingWidth) < 78 {
                crowdedBody
            } else {
                spaciousBody
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(outcome == nil ? .white : .black)
        .frame(width: geometry.frame().width, height: geometry.frame().height)
        .background(outcome.map { Color(nsColor: $0.color) } ?? .black)
        .overlay {
            silhouette.strokeBorder(
                LinearGradient(colors: [Color(nsColor: accent).opacity(edgeIntensity), .white.opacity(0.07),
                                        Color(nsColor: accent).opacity(edgeIntensity * 0.6)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 0.75
            ).allowsHitTesting(false)
        }
        // Clip after lighting so neither the waveform glow nor the edge spills
        // below the menu bar. The AppKit panel itself has no shadow.
        .overlay {
            NotchCompletionAnimation(completionID: completionID, reduceMotion: reduceMotion, accent: accent)
                .allowsHitTesting(false)
        }
        .clipShape(silhouette)
        .task(id: activationID) {
            edgeIntensity = reduceMotion ? 0.25 : 0.7
            guard !reduceMotion else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            withAnimation(.easeOut(duration: 1.2)) { edgeIntensity = 0.18 }
        }
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
    }

    /// Menu-bar items leave narrow wings: one menu on the left, one control on the right.
    @ViewBuilder private var crowdedBody: some View {
        Menu {
            Button("Open GooseLee", action: onOpenHome)
            if active && meeting {
                Button(paused ? "Resume meeting" : "Pause meeting", action: onToggleMeetingPause)
                Button("Discard meeting…", action: onCancel)
            } else if active && recording && handsFree {
                Button("Cancel recording", action: onCancel)
            }
        } label: {
            Color.clear.frame(width: geometry.leftWingWidth, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .accessibilityLabel(detail.isEmpty ? title : detail)
        .help(detail.isEmpty ? title : detail)
        .buttonStyle(.plain)
        .frame(width: geometry.leftWingWidth)
        .overlay {
            HStack(spacing: 5) {
                Image(nsImage: recording && !paused ? (Self.recordingMark ?? icon) : icon)
                    .resizable().scaledToFit().frame(width: 16, height: 16)
                if recording && !paused && geometry.leftWingWidth >= 38 {
                    NotchWaveform(power: power, scrolling: handsFree, reduceMotion: reduceMotion, accent: accent)
                        .frame(width: min(48, geometry.leftWingWidth - 29), height: 18)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .clipped()
        Color.black.frame(width: geometry.cutout.width).allowsHitTesting(false).accessibilityHidden(true)
        Group {
            if active && (meeting || (recording && handsFree)) {
                Button(action: meeting ? onStopMeeting : onStopRecording) {
                    Image(systemName: "stop.fill")
                }.accessibilityLabel(meeting ? "Stop meeting recording" : "Finish recording")
            } else if active && canCancel {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                }.accessibilityLabel(outcome != nil || isStatus ? "Dismiss" : "Cancel")
            } else {
                Color.clear
            }
        }
        .frame(width: geometry.rightWingWidth)
        .clipped()
    }

    @ViewBuilder private var spaciousBody: some View {
        HStack(spacing: 4) {
            if active && meeting {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Discard meeting")
                .help("Discard meeting…")
            }
            Button(action: onOpenHome) {
                HStack(spacing: 5) {
                    if geometry.cutout.width == 0 || !meeting {
                        Image(nsImage: icon).resizable().scaledToFit().frame(width: 16, height: 16)
                    }
                    Text(title).font(.system(size: 10, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: geometry.cutout.height)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("\(title). \(String(localized: "Open GooseLee"))"))
            .help("Open GooseLee")
        }
        .padding(.horizontal, 7)
        .frame(width: geometry.leftWingWidth)

        // The physical camera region must stay black and noninteractive.
        Color.black.frame(width: geometry.cutout.width).allowsHitTesting(false)
            .accessibilityHidden(true)

        HStack(spacing: 4) {
            Group {
                if recording && !paused {
                    NotchWaveform(power: power, scrolling: handsFree, reduceMotion: reduceMotion, accent: accent)
                        .frame(width: waveformWidth,
                               height: min(20, geometry.cutout.height - 8))
                } else if paused {
                    Image(systemName: "pause.fill")
                } else if let outcome {
                    Image(systemName: outcome == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                } else if active {
                    ProgressView().controlSize(.mini).tint(Color(nsColor: accent))
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
            if active && meeting {
                Button(action: onToggleMeetingPause) {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(paused ? "Resume meeting" : "Pause meeting")
                .help(paused ? "Resume meeting" : "Pause meeting")
                Button(action: onStopMeeting) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Stop meeting recording")
                .help("Stop and save meeting")
            } else if active {
                if recording && handsFree {
                    Button(action: onStopRecording) {
                        Image(systemName: "stop.fill").font(.system(size: 10))
                            .frame(width: 20, height: 22)
                    }.accessibilityLabel("Finish recording")
                }
                if canCancel {
                    Button(action: onCancel) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .background {
                                Circle().fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.06)],
                                                             startPoint: .top, endPoint: .bottom))
                            }
                            .overlay { Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
                            .contentShape(Circle())
                    }
                    .accessibilityLabel(outcome != nil || isStatus ? "Dismiss" : "Cancel")
                    .help(outcome != nil || isStatus ? "Dismiss" : "Cancel · Esc")
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(width: geometry.rightWingWidth)
    }
}

/// Keep per-frame work out of SwiftUI layout, matching the floating pill's
/// common-mode timer + fixed CALayer bars. The representable owns its timer.
struct NotchWaveform: NSViewRepresentable {
    let power: () -> Float
    let scrolling: Bool
    let reduceMotion: Bool
    let accent: NSColor

    func makeNSView(context: Context) -> NotchWaveformView { NotchWaveformView() }
    func updateNSView(_ view: NotchWaveformView, context: Context) {
        view.configure(power: power, scrolling: scrolling, reduceMotion: reduceMotion, accent: accent)
    }
    static func dismantleNSView(_ view: NotchWaveformView, coordinator: ()) { view.stop() }
}

@MainActor
final class NotchWaveformView: NSView {
    private var bars: [CALayer] = []
    private var timer: Timer?
    private var power: () -> Float = { -160 }
    private var scrolling = false
    private var reduceMotion = false
    private var smoothed: CGFloat = 0
    private var samples = Array(repeating: CGFloat(0), count: 15)
    private var nextSample = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Keep both bars and their glow inside the space reserved beside controls.
        layer?.masksToBounds = true
        for _ in 0..<15 {
            let bar = CALayer()
            bar.cornerRadius = 1
            bar.shadowRadius = 3
            bar.shadowOffset = .zero
            layer?.addSublayer(bar)
            bars.append(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(power: @escaping () -> Float, scrolling: Bool, reduceMotion: Bool, accent: NSColor) {
        self.power = power
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.backgroundColor = accent.cgColor
            bar.shadowColor = accent.cgColor
        }
        CATransaction.commit()
        let changed = self.scrolling != scrolling
        self.scrolling = scrolling
        if changed {
            samples = Array(repeating: smoothed, count: 15)
            nextSample = 0
        }
        if self.reduceMotion != reduceMotion { stop() }
        self.reduceMotion = reduceMotion
        startIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() } else { startIfNeeded() }
    }

    override func layout() {
        super.layout()
        drawBars()
    }

    private func startIfNeeded() {
        guard window != nil, timer == nil else { return }
        tick()
        let timer = Timer(timeInterval: reduceMotion ? 0.1 : 1.0 / 30.0,
                          target: self, selector: #selector(timerFired(_:)),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func timerFired(_ timer: Timer) { tick() }

    private func tick() {
        let level = NotchWaveformLevel.amplitude(decibels: power())
        smoothed = IndicatorWaveformDynamics.smooth(level, previous: smoothed)
        if level == 0 {
            for index in samples.indices { samples[index] *= 0.55 }
        }
        samples[nextSample] = smoothed
        nextSample = (nextSample + 1) % samples.count
        drawBars()
    }

    private func drawBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let isStanding = !scrolling || reduceMotion
        let count = isStanding ? 7 : bars.count
        for (index, bar) in bars.enumerated() {
            bar.isHidden = index >= count
            guard index < count else { continue }
            let amplitude = scrolling && !reduceMotion
                ? samples[(nextSample + index) % samples.count]
                : smoothed * IndicatorWaveformDynamics.standingWeight(index: index, count: count)
            if isStanding {
                bar.frame = IndicatorWaveformDynamics.standingBarFrame(
                    index: index, count: count, amplitude: amplitude, bounds: bounds)
            } else {
                let height = 0.75 + amplitude * max(0, min(14, bounds.height) - 0.75)
                let stride = bounds.width / CGFloat(count)
                let width = min(1.25, stride * 0.5)
                bar.frame = CGRect(x: CGFloat(index) * stride + (stride - width) / 2,
                                   y: (bounds.height - height) / 2, width: width, height: height)
            }
            bar.cornerRadius = min(bar.frame.width, bar.frame.height) / 2
            bar.shadowOpacity = Float(amplitude * 0.2)
            bar.shadowPath = CGPath(roundedRect: bar.bounds, cornerWidth: bar.cornerRadius,
                                   cornerHeight: bar.cornerRadius, transform: nil)
        }
        CATransaction.commit()
    }
}
