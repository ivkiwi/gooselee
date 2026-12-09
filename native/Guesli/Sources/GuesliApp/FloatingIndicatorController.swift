import AppKit
import ApplicationServices
import QuartzCore
import Foundation
import GuesliCore

/// Geometry for the two controls drawn on the recording pill, shared by the
/// layout code and by click hit-testing so the visible affordance and the
/// clickable region cannot drift apart.
///
/// The trailing control finalizes a meeting recording, so its hit region must
/// stay anchored to the dot the user can actually see rather than absorbing
/// every click that lands on the pill body.
enum FloatingIndicatorControlLayout {
    /// Leading control: cancel for dictation, pause/resume for meetings.
    static let leadingInset: CGFloat = 7
    static let leadingSize: CGFloat = 10

    /// Trailing control: stop.
    static let trailingInset: CGFloat = 8
    static let trailingSize: CGFloat = 6

    /// Both controls are drawn only a few points across. Clicks get a wider
    /// column so they stay comfortable to hit without swallowing the pill.
    static let minimumTouchTarget: CGFloat = 24

    enum Hit: Equatable {
        case leadingControl
        case trailingControl
        case body
    }

    static func leadingControlFrame(in size: CGSize) -> CGRect {
        CGRect(
            x: leadingInset,
            y: floor((size.height - leadingSize) / 2),
            width: leadingSize,
            height: leadingSize
        )
    }

    static func trailingControlFrame(in size: CGSize) -> CGRect {
        CGRect(
            x: size.width - trailingSize - trailingInset,
            y: floor((size.height - trailingSize) / 2),
            width: trailingSize,
            height: trailingSize
        )
    }

    static func hit(at point: CGPoint, in size: CGSize) -> Hit {
        let leadingFrame = leadingControlFrame(in: size)
        let trailingFrame = trailingControlFrame(in: size)
        let inLeading = touchTarget(for: leadingFrame, in: size).contains(point)
        let inTrailing = touchTarget(for: trailingFrame, in: size).contains(point)

        switch (inLeading, inTrailing) {
        case (true, false):
            return .leadingControl
        case (false, true):
            return .trailingControl
        case (true, true):
            // A narrow pill can overlap the two targets; pick the nearer control.
            let toLeading = abs(point.x - leadingFrame.midX)
            let toTrailing = abs(point.x - trailingFrame.midX)
            return toTrailing < toLeading ? .trailingControl : .leadingControl
        case (false, false):
            return .body
        }
    }

    /// Widen a control to the minimum touch target horizontally, and to the full
    /// pill height vertically. Nothing is stacked vertically, so being generous
    /// there costs no precision.
    private static func touchTarget(for frame: CGRect, in size: CGSize) -> CGRect {
        let dx = max(0, (minimumTouchTarget - frame.width) / 2)
        return CGRect(
            x: frame.minX - dx,
            y: 0,
            width: frame.width + (dx * 2),
            height: size.height
        )
    }
}

@MainActor
private final class HoverIndicatorView: NSView {
    weak var owner: FloatingIndicatorController?
    private var trackingAreaRef: NSTrackingArea?
    private var dragOrigin: NSPoint?
    private var didDrag = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // AppKit updates .inVisibleRect without losing entered/exited state.
        if owner?.usesIdleHoverTracking == true, trackingAreaRef != nil { return }
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let tracking = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        trackingAreaRef = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        owner?.setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        owner?.scheduleHoverExit()
    }

    override func mouseDown(with event: NSEvent) {
        didDrag = false
        owner?.collapseForDrag()
        // Recalculate drag origin after collapse (frame changed)
        dragOrigin = NSPoint(x: (window?.frame.width ?? 0) / 2, y: (window?.frame.height ?? 0) / 2)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        didDrag = true
        let current = event.locationInWindow
        let frame = window.frame
        let newOrigin = NSPoint(
            x: frame.origin.x + (current.x - (dragOrigin?.x ?? current.x)),
            y: frame.origin.y + (current.y - (dragOrigin?.y ?? current.y))
        )
        window.setFrameOrigin(newOrigin)
    }

    override func mouseUp(with event: NSEvent) {
        owner?.isDragging = false
        if didDrag {
            owner?.savePosition()
        } else if event.modifierFlags.contains(.option) {
            owner?.handleOptionClick()
        } else {
            let clickPoint = convert(event.locationInWindow, from: nil)
            owner?.handleClick(at: clickPoint)
        }
        dragOrigin = nil
        didDrag = false
    }

    override func rightMouseUp(with event: NSEvent) {
        owner?.handleOptionClick()
    }
}

@MainActor
final class FloatingIndicatorController: NSObject {
    private let notchIndicator: NotchIndicatorController
    /// Set when a recording notch could not be shown on the current desktop.
    private var recordingUsesFloatingFallback = false
    private var lastLoadedConfig: AppConfig?
    private var panel: NSPanel?
    private var contentView: HoverIndicatorView?
    private var iconLabel: NSTextField?
    private var textLabel: NSTextField?
    private var state: DictationState = .idle
    private var isHovered = false
    private var hoverExitWorkItem: DispatchWorkItem?
    private var dockFrameCache: (screenFrame: NSRect, visibleFrame: NSRect, dockFrame: NSRect)?
    private let configStore: ConfigStore
    private let pointerLocation: () -> NSPoint
    private var isMeetingRecording = false
    private var isMeetingRecordingPaused = false
    private var glassView: NSVisualEffectView?
    private var tintLayer: CALayer?
    private var micIconView: NSImageView?
    private var wandIconView: NSImageView?
    private var barLayers: [CALayer] = []
    private var amplitudeTimer: Timer?
    private var smoothedAmplitude: CGFloat = 0
    private var waveformAnimationMode: WaveformAnimationMode = .level
    private var recordingWaveformMode: WaveformAnimationMode = .level
    private var waveformAnimationStartedAt = Date()
    fileprivate var isDragging = false
    var powerProvider: (() -> Float)?
    var onStopMeeting: (() -> Void)?
    var onDiscardMeeting: (() -> Void)?
    var onToggleMeetingPause: (() -> Void)?
    var onCancelToggleDictation: (() -> Void)?
    var onPositionSaved: ((CGPoint) -> Void)?
    var onOpenMeetingNotes: (() -> Void)?
    var onAddMeetingBookmark: (() -> Void)?
    var onOpenHome: (() -> Void)?
    var isToggleDictation = false
    private var isVoiceCommand = false
    private var stopLayer: CALayer?
    private var transcribingTitle = String(localized: "Transcribing")
    private var loadingSpinner: NSProgressIndicator?
    private var isShowingLoading = false
    private var isMeetingTranscriptManuallyDismissed = false
    private lazy var meetingTranscriptPanel = FloatingMeetingTranscriptPanelController(
        onHoverChanged: { [weak self] hovered in
            self?.setMeetingTranscriptPanelHovered(hovered)
        },
        onOpenNotes: { [weak self] in
            self?.openMeetingNotesFromTranscript()
        },
        onDismiss: { [weak self] in
            self?.dismissMeetingTranscript()
        },
        onBookmark: { [weak self] in
            self?.onAddMeetingBookmark?()
        }
    )

    private enum WaveformAnimationMode {
        case level
        case waiting
    }

    init(
        configStore: ConfigStore,
        pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        notchIndicator: NotchIndicatorController? = nil
    ) {
        self.configStore = configStore
        self.pointerLocation = pointerLocation
        self.notchIndicator = notchIndicator ?? NotchIndicatorController()
        super.init()
        self.notchIndicator.onOpenHome = { [weak self] in self?.onOpenHome?() }
        self.notchIndicator.onCancel = { [weak self] in self?.cancelNotchActivity() }
        self.notchIndicator.onToggleMeetingPause = { [weak self] in
            guard let self, self.isMeetingRecording, self.state == .recording else { return }
            self.onToggleMeetingPause?()
        }
        self.notchIndicator.onStopMeeting = { [weak self] in
            guard let self, self.isMeetingRecording, self.state == .recording else { return }
            self.onStopMeeting?()
        }
        self.notchIndicator.onStopRecording = { [weak self] in
            guard let self, self.state == .recording, self.isToggleDictation else { return }
            self.onStopToggleDictation?()
        }
        self.notchIndicator.onRecordingPanelUnavailable = { [weak self] in
            guard let self, self.state == .recording, let config = self.lastLoadedConfig else { return }
            self.recordingUsesFloatingFallback = true
            self.setState(.recording, config: config)
        }
        self.notchIndicator.powerProvider = { [weak self] in self?.powerProvider?() ?? -160 }
        NotificationCenter.default.addObserver(self, selector: #selector(displayConfigurationChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    @objc private func displayConfigurationChanged() {
        guard let config = lastLoadedConfig, config.indicatorAnchor == .notch else { return }
        if notchIndicator.refreshStatusPlacement(on: NSScreen.main) { return }
        guard !isShowingLoading else { return }
        notchIndicator.cancelRecordingPanelCheck()
        recordingUsesFloatingFallback = false
        setState(state, config: config)
    }

    @objc private func activeSpaceChanged() {
        guard state == .recording, let config = lastLoadedConfig, config.indicatorAnchor == .notch else { return }
        notchIndicator.cancelRecordingPanelCheck()
        recordingUsesFloatingFallback = false
        setState(state, config: config)
    }

    /// Brief outline sweep after a successful dictation paste in notch mode.
    func showDictationCompletion() {
        guard state == .idle else { return }
        notchIndicator.showCompletion()
    }

    func cancelNotchActivity() {
        guard state != .idle else { return }
        if isMeetingRecording {
            onDiscardMeeting?()
        } else {
            onCancelToggleDictation?()
        }
    }

    private func prepareForNotchPresentation() {
        hoverExitWorkItem?.cancel()
        isHovered = false
        meetingTranscriptPanel.hide()
        // The notch's waveform reads the same level provider the pill used.
        let provider = state == .idle ? nil : powerProvider
        stopWaveformAnimation()
        powerProvider = provider
        panel?.orderOut(nil)
    }

    private static func idleIndicatorIcon(config: AppConfig) -> NSImage {
        let fallback = NSImage(systemSymbolName: "waveform.badge.microphone", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)) ?? NSImage()
        fallback.isTemplate = true
        return MenuBarIconRenderer.make(choice: config.menuBarIcon) ?? fallback
    }

    /// Returns true when the notch owns presentation for this state (shown or intentionally hidden).
    private func presentInNotch(_ state: DictationState, config: AppConfig) -> Bool {
        guard config.indicatorAnchor == .notch, !recordingUsesFloatingFallback,
              let screen = NSScreen.main else { return false }
        let title: String
        switch state {
        case .idle: title = "GooseLee"
        case .preparing: title = String(localized: "Preparing")
        case .recording:
            title = isMeetingRecordingPaused ? String(localized: "Paused")
                : (isMeetingRecording ? String(localized: "Meeting") : String(localized: "Listening"))
        case .transcribing: title = transcribingTitle
        }
        let detail = state == .idle
            ? String(format: String(localized: "Dictation · %@"), config.dictationHotkey.label) : title
        return notchIndicator.show(on: screen, title: title, detail: detail,
            recording: state == .recording, paused: isMeetingRecordingPaused, meeting: isMeetingRecording,
            handsFree: isToggleDictation || isMeetingRecording, active: state != .idle,
            cancellable: state != .transcribing,
            icon: Self.idleIndicatorIcon(config: config),
            accent: RecordingIndicatorPalette.accent(hex: config.recordingColorHex))
    }

    private func showNotchStatus(_ kind: NotchStatus, message: String, duration: TimeInterval? = nil) -> Bool {
        let config = configStore.load()
        guard config.indicatorAnchor == .notch, let screen = NSScreen.main,
              notchIndicator.showStatus(on: screen, kind: kind, message: message,
                  icon: Self.idleIndicatorIcon(config: config),
                  accent: RecordingIndicatorPalette.accent(hex: config.recordingColorHex),
                  duration: duration) else { return false }
        lastLoadedConfig = config
        prepareForNotchPresentation()
        return true
    }

    var onStopToggleDictation: (() -> Void)?

    var currentFrame: NSRect? {
        notchIndicator.screenFrame ?? panel?.frame
    }

    private func positioningScreen() -> NSScreen? {
        if let panelFrame = panel?.frame,
           let currentScreen = NSScreen.screens.first(where: { $0.frame.intersects(panelFrame) }) {
            return currentScreen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func stableDockFrame(on screen: NSScreen) -> NSRect? {
        if let cached = dockFrameCache,
           cached.screenFrame == screen.frame,
           cached.visibleFrame == screen.visibleFrame {
            return cached.dockFrame
        }
        guard let rawDockFrame = Self.dockFrame(on: screen) else { return nil }
        let dockFrame = Self.dockAlignmentFrame(
            rawDockFrame,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame
        )
        dockFrameCache = (screen.frame, screen.visibleFrame, dockFrame)
        return dockFrame
    }

    func handleClick(at point: CGPoint? = nil) {
        guard state == .recording else { return }

        guard let point, let size = contentView?.bounds.size else {
            // No pointer context (programmatic invocation): run the primary command.
            performTrailingControl()
            return
        }

        switch FloatingIndicatorControlLayout.hit(at: point, in: size) {
        case .leadingControl:
            performLeadingControl()
        case .trailingControl:
            performTrailingControl()
        case .body:
            // Clicks on the pill body used to stop the recording outright, which
            // silently finalized meetings whenever the indicator was clicked for
            // any other reason. Only the drawn controls act now.
            break
        }
    }

    private func performLeadingControl() {
        if isMeetingRecording {
            onToggleMeetingPause?()
        } else {
            onCancelToggleDictation?()
        }
    }

    private func performTrailingControl() {
        if isMeetingRecording {
            onStopMeeting?()
        } else {
            onStopToggleDictation?()
        }
    }

    func handleOptionClick() {
        if isMeetingRecording, state == .recording {
            onDiscardMeeting?()
        } else if state == .recording {
            onCancelToggleDictation?()
        }
    }

    func collapseForDrag() {
        isDragging = true
        hoverExitWorkItem?.cancel()
        guard state == .idle,
              !isShowingLoading,
              let panel,
              let contentView,
              let iconLabel,
              let textLabel else { return }
        isHovered = false

        let config = configStore.load()
        let style = styleForState(.idle, config: config)
        let targetFrame = frameForState(.idle, config: config)

        // Instant resize — no animation
        panel.setFrame(targetFrame, display: true)
        contentView.frame = NSRect(origin: .zero, size: targetFrame.size)
        contentView.layer?.cornerRadius = targetFrame.height / 2
        contentView.layer?.backgroundColor = style.background.cgColor
        contentView.layer?.borderColor = style.border.cgColor
        glassView?.frame = NSRect(origin: .zero, size: targetFrame.size)
        panel.alphaValue = style.alpha

        iconLabel.stringValue = style.icon
        iconLabel.textColor = style.iconColor
        textLabel.isHidden = true
        textLabel.alphaValue = 0
        layoutLabels(iconLabel: iconLabel, textLabel: textLabel, in: targetFrame.size, hasTitle: false, animated: false)
        applyGlassState(.idle, frameSize: targetFrame.size)
    }

    func savePosition() {
        guard !notchIndicator.isVisible, let frame = panel?.frame else { return }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        onPositionSaved?(center)
    }

    func setVoiceCommand(_ active: Bool, config: AppConfig) {
        guard isVoiceCommand != active else { return }
        isVoiceCommand = active
        setState(state, config: config)
    }

    func setToggleDictation(_ active: Bool, config: AppConfig) {
        isToggleDictation = active
        if active {
            setState(.recording, config: config)
        } else {
            removeStopLayer()
            setState(.idle, config: config)
        }
    }

    func setMeetingRecording(_ recording: Bool, config: AppConfig) {
        isMeetingRecording = recording
        recordingWaveformMode = .level
        meetingTranscriptPanel.setRecording(recording)
        if !recording {
            isMeetingRecordingPaused = false
            isMeetingTranscriptManuallyDismissed = false
            meetingTranscriptPanel.hide(reset: true)
        }
        if recording {
            setState(.recording, config: config)
        } else {
            setState(.idle, config: config)
        }
    }

    func setRecordingWaveformWaiting(config: AppConfig) {
        recordingWaveformMode = .waiting
        guard state == .recording else { return }
        let targetSize = frameForState(.recording, config: config).size
        ensureWaveformAnimation(in: targetSize, mode: .waiting)
    }

    func setRecordingWaveformLevel(config: AppConfig) {
        recordingWaveformMode = .level
        guard state == .recording else {
            setState(.recording, config: config)
            return
        }
        let targetSize = frameForState(.recording, config: config).size
        ensureWaveformAnimation(in: targetSize, mode: .level)
    }

    func setPreparingWaveformWaiting(config: AppConfig) {
        recordingWaveformMode = .waiting
        guard state == .preparing else {
            setState(.preparing, config: config)
            return
        }
        if let panel {
            ensureWaveformAnimation(in: panel.frame.size, mode: .waiting)
        }
    }

    func setMeetingRecordingPaused(_ paused: Bool, config: AppConfig) {
        guard isMeetingRecordingPaused != paused else { return }
        isMeetingRecordingPaused = paused
        meetingTranscriptPanel.setPaused(paused)
        guard isMeetingRecording, state == .recording else { return }
        setState(.recording, config: config)
    }

    func updateMeetingTranscript(transcript: String, partialYou: String, partialOthers: String) {
        meetingTranscriptPanel.update(
            transcript: transcript,
            partialYou: partialYou,
            partialOthers: partialOthers
        )
    }

    func configureMeetingQuickActions(appState: AppState) {
        meetingTranscriptPanel.configureQuickActions(appState: appState)
    }

    func setTranscribingTitle(_ title: String, config: AppConfig) {
        transcribingTitle = title
        guard state == .transcribing else { return }
        setState(.transcribing, config: config)
    }

    func setState(_ state: DictationState, config: AppConfig) {
        let previousState = self.state
        let previousHover = isHovered
        self.state = state
        lastLoadedConfig = config
        if state != .recording {
            recordingUsesFloatingFallback = false
        }
        if state != .transcribing {
            transcribingTitle = String(localized: "Transcribing")
        }
        if state != .recording {
            recordingWaveformMode = .level
        }
        if state != .idle {
            hoverExitWorkItem?.cancel()
            isHovered = false
        }
        if !config.showFloatingIndicator && config.indicatorAnchor != .notch && state == .idle {
            close()
            return
        }
        if presentInNotch(state, config: config) {
            prepareForNotchPresentation()
            return
        }
        notchIndicator.hide()
        if config.indicatorAnchor == .notch && state == .idle {
            // The notch's floating fallback is activity-only too.
            close()
            return
        }
        if panel == nil {
            createPanel(config: config)
        }
        guard let panel, let contentView, let iconLabel, let textLabel else { return }

        contentView.setAccessibilityLabel(isVoiceCommand ? String(localized: "Voice command") : nil)

        let preservesWaveformAcrossTransition = previousState == .preparing && state == .recording
        if (previousState == .recording || previousState == .preparing)
            && state != previousState
            && !preservesWaveformAcrossTransition {
            stopWaveformAnimation()
        }

        // Immediately snap glass elements off when leaving idle so the SF Symbol
        // mic doesn't linger/fade during the recording/transcribing transition.
        if state != .idle {
            micIconView?.isHidden = true
            glassView?.isHidden = true
            tintLayer?.isHidden = true

        }

        let style = styleForState(state, config: config)
        let targetFrame = frameForState(state, config: config)

        let duration = transitionDuration(
            from: previousState,
            to: state,
            wasHovered: previousHover,
            isHovered: isHovered
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = style.alpha

            contentView.animator().frame = NSRect(origin: .zero, size: targetFrame.size)
            contentView.layer?.cornerRadius = targetFrame.height / 2
            contentView.layer?.backgroundColor = style.background.cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = style.border.cgColor

            if state == .recording {
                // Dictation uses cancel on the left. Meeting recordings use pause/resume.
                iconLabel.isHidden = false
                iconLabel.animator().alphaValue = 1
                iconLabel.stringValue = recordingControlSymbol()
                iconLabel.textColor = .white.withAlphaComponent(isMeetingRecording ? 0.86 : 0.45)
                iconLabel.font = NSFont.systemFont(ofSize: isMeetingRecording ? 8 : 7, weight: .semibold)
                iconLabel.frame = FloatingIndicatorControlLayout.leadingControlFrame(
                    in: targetFrame.size
                )

                textLabel.animator().alphaValue = 0
                textLabel.isHidden = true
            } else {
                iconLabel.isHidden = false
                iconLabel.animator().alphaValue = 1
                iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
                iconLabel.stringValue = style.icon
                iconLabel.textColor = style.iconColor
                Self.configureTextLabel(textLabel)
                textLabel.stringValue = style.title
                textLabel.textColor = style.textColor
                textLabel.animator().alphaValue = style.title.isEmpty ? 0 : 1
                textLabel.isHidden = style.title.isEmpty
                layoutLabels(
                    iconLabel: iconLabel,
                    textLabel: textLabel,
                    in: targetFrame.size,
                    hasTitle: !style.title.isEmpty,
                    animated: true
                )
            }

            // Apply glass state last so it can override iconLabel visibility set above.
            applyGlassState(state, frameSize: targetFrame.size)
        } completionHandler: { [weak self] in
            guard let self, self.panel === panel else { return }
            self.reconcileIdleHover()
        }

        // Manage SF Symbol effects — stop everything first, then start for the new state.
        micIconView?.removeAllSymbolEffects(animated: false)
        wandIconView?.removeAllSymbolEffects(animated: false)

        switch state {
        case .recording:
            ensureWaveformAnimation(in: targetFrame.size, mode: recordingWaveformMode)
            addStopLayer(in: targetFrame.size)
        case .transcribing:
            if #available(macOS 15, *) {
                wandIconView?.addSymbolEffect(
                    .wiggle.backward.byLayer,
                    options: .repeating, animated: true
                )
            }
        case .preparing:
            ensureWaveformAnimation(in: targetFrame.size, mode: .waiting)
        default:
            break
        }

        panel.orderFrontRegardless()
        if state == .preparing {
            contentView.displayIfNeeded()
            panel.displayIfNeeded()
        }
    }

    func ensureVisible(config: AppConfig) {
        setState(state, config: config)
    }

    /// Refresh the idle icon to match the user's selected menu bar icon.
    func refreshIcon() {
        let config = configStore.load()
        let newImage = Self.idleIndicatorIcon(config: config)
        micIconView?.image = newImage
        micIconView?.contentTintColor = MenuBarIconRenderer.shouldApplyMonochromeTint(to: newImage) ? .white : nil
        if config.indicatorAnchor == .notch, !isShowingLoading, notchIndicator.isVisible {
            setState(state, config: config)
        }
    }

    /// Flash a brief warning message on the indicator pill, then snap back to idle.
    func showWarning(_ message: String, icon: String = "⚡", duration: TimeInterval = 2.5) {
        guard state == .idle else { return }
        if showNotchStatus(icon == "✓" ? .success : .warning, message: message, duration: duration) { return }
        notchIndicator.hide()
        let config = configStore.load()
        if panel == nil { createPanel(config: config) }
        guard let panel, let contentView, let iconLabel, let textLabel else { return }
        guard let targetScreen = positioningScreen() else { return }
        let screen = Self.positioningBounds(for: config.indicatorAnchor, on: targetScreen)

        let warningFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let warningSize = warningPillSize(
            message: message,
            icon: icon,
            font: warningFont,
            screen: screen
        )
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let x = min(max(center.x - warningSize.width / 2, screen.minX), screen.maxX - warningSize.width)
        let y = min(max(center.y - warningSize.height / 2, screen.minY), screen.maxY - warningSize.height)
        let targetFrame = NSRect(x: x, y: y, width: warningSize.width, height: warningSize.height)

        // Warning uses its own solid amber background — hide glass layers.
        glassView?.isHidden = true
        tintLayer?.isHidden = true
        micIconView?.isHidden = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
            contentView.animator().frame = NSRect(origin: .zero, size: warningSize)
            contentView.layer?.cornerRadius = warningSize.height / 2
            contentView.layer?.backgroundColor = NSColor.colorWith(hex: 0xD99A11, alpha: 0.92).cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.24).cgColor

            let hasIcon = !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            iconLabel.isHidden = !hasIcon
            iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
            iconLabel.stringValue = icon
            iconLabel.textColor = NSColor.colorWith(hex: 0x1A140D, alpha: 0.95)
            iconLabel.animator().alphaValue = hasIcon ? 1 : 0

            textLabel.stringValue = message
            textLabel.font = warningFont
            textLabel.textColor = NSColor.colorWith(hex: 0x1A140D, alpha: 0.95)
            textLabel.isHidden = false
            textLabel.animator().alphaValue = 1
            layoutLabels(iconLabel: iconLabel, textLabel: textLabel, in: warningSize, hasTitle: true, animated: true)
        }
        panel.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.setState(.idle, config: self.configStore.load())
        }
    }

    private func warningPillSize(message: String, icon: String, font: NSFont, screen: NSRect) -> NSSize {
        let horizontalPadding: CGFloat = 18
        let hasIcon = !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let iconWidth = hasIcon
            ? max(24, ceil((icon as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .bold)]).width) + 2)
            : 0
        let iconGap: CGFloat = hasIcon ? 4 : 0
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width) + 2
        let preferredWidth = horizontalPadding + iconWidth + iconGap + textWidth + horizontalPadding
        let minWidth: CGFloat = hasIcon ? 180 : 88
        let maxWidth = max(minWidth, min(640, screen.width - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 36)
    }

    func showLoading(_ message: String) {
        if state == .idle, showNotchStatus(.loading, message: message) {
            isShowingLoading = true
            return
        }
        notchIndicator.hide()
        let config = configStore.load()
        if panel == nil { createPanel(config: config) }
        guard let panel, let contentView, let textLabel else { return }
        guard let targetScreen = positioningScreen() else { return }
        let screen = Self.positioningBounds(for: config.indicatorAnchor, on: targetScreen)

        isShowingLoading = true
        let loadingSize = loadingPillSize(message: message, screen: screen)
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let x = min(max(center.x - loadingSize.width / 2, screen.minX), screen.maxX - loadingSize.width)
        let y = min(max(center.y - loadingSize.height / 2, screen.minY), screen.maxY - loadingSize.height)
        let targetFrame = NSRect(x: x, y: y, width: loadingSize.width, height: loadingSize.height)

        // Create spinner if needed
        if loadingSpinner == nil {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.appearance = NSAppearance(named: .darkAqua)
            contentView.addSubview(spinner)
            loadingSpinner = spinner
        }

        let spinnerSize: CGFloat = 16
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium)]
        let measuredTextW = ceil((message as NSString).size(withAttributes: attrs).width) + 2
        let availableTextW = max(40, loadingSize.width - (horizontalPadding * 2) - spinnerSize - gap)
        let textW = min(measuredTextW, availableTextW)
        let totalW = spinnerSize + gap + textW
        let startX = max(horizontalPadding, (loadingSize.width - totalW) / 2)

        micIconView?.isHidden = true
        wandIconView?.isHidden = true
        iconLabel?.isHidden = true
        glassView?.isHidden = false
        tintLayer?.isHidden = false
        tintLayer?.backgroundColor = NSColor.colorWith(hexString: "1e1e2e", alpha: 0.72).cgColor
        applyTintLayerGeometry(size: loadingSize, radius: loadingSize.height / 2)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
            contentView.animator().frame = NSRect(origin: .zero, size: loadingSize)
            contentView.layer?.cornerRadius = loadingSize.height / 2
            contentView.layer?.backgroundColor = NSColor.clear.cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.16).cgColor

            loadingSpinner?.frame = NSRect(
                x: startX, y: (loadingSize.height - spinnerSize) / 2,
                width: spinnerSize, height: spinnerSize
            )
            loadingSpinner?.isHidden = false
            loadingSpinner?.startAnimation(nil)

            textLabel.stringValue = message
            textLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.maximumNumberOfLines = 1
            textLabel.usesSingleLineMode = true
            textLabel.cell?.wraps = false
            textLabel.cell?.isScrollable = false
            textLabel.textColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.82)
            textLabel.frame = NSRect(
                x: startX + spinnerSize + gap,
                y: (loadingSize.height - 14) / 2,
                width: textW, height: 14
            )
            textLabel.isHidden = false
            textLabel.animator().alphaValue = 1
        }
        panel.orderFrontRegardless()
    }

    private func loadingPillSize(message: String, screen: NSRect) -> NSSize {
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let spinnerSize: CGFloat = 16
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width) + 2
        let preferredWidth = horizontalPadding + spinnerSize + gap + textWidth + horizontalPadding
        let minWidth = min(CGFloat(180), max(120, screen.width - 32))
        let maxWidth = max(minWidth, min(360, screen.width - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 36)
    }

    func hideLoading() {
        guard isShowingLoading else { return }
        isShowingLoading = false
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
        // Only reset to idle if no dictation started during the warmup window,
        // and never retire a newer notch notice.
        if state == .idle || state == .preparing,
           notchIndicator.status == nil || notchIndicator.status == .loading {
            setState(.idle, config: configStore.load())
        }
    }

    func setHovered(_ hovered: Bool) {
        guard !notchIndicator.isVisible, !isShowingLoading, !isDragging else { return }
        if state == .recording, isMeetingRecording {
            hoverExitWorkItem?.cancel()
            isHovered = hovered
            if hovered, !isMeetingTranscriptManuallyDismissed, let indicatorFrame = panel?.frame {
                meetingTranscriptPanel.show(beside: indicatorFrame)
            } else if !hovered {
                isMeetingTranscriptManuallyDismissed = false
                meetingTranscriptPanel.hide()
            }
            return
        }
        guard state == .idle, isHovered != hovered else { return }
        hoverExitWorkItem?.cancel()
        isHovered = hovered
        let config = configStore.load()
        setState(.idle, config: config)
    }

    func scheduleHoverExit() {
        guard (state == .idle || (state == .recording && isMeetingRecording)),
              !isShowingLoading,
              isHovered else { return }
        hoverExitWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.pointerIsInsidePanel(), !self.meetingTranscriptPanel.containsMouseLocation else { return }
            self.setHovered(false)
        }
        hoverExitWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: workItem)
    }

    fileprivate var usesIdleHoverTracking: Bool {
        state == .idle && !isShowingLoading
    }

    private func reconcileIdleHover() {
        guard usesIdleHoverTracking, isHovered, !isDragging,
              panel?.isVisible == true, !pointerIsInsidePanel() else { return }
        setHovered(false)
    }

    func closeIfIdle() {
        if state == .idle {
            if !isShowingLoading { close() }
        } else {
            // A hidden-at-rest indicator still follows style changes made mid-activity.
            setState(state, config: configStore.load())
        }
    }

    func close() {
        notchIndicator.hide()
        stopWaveformAnimation()
        hoverExitWorkItem?.cancel()
        hoverExitWorkItem = nil
        isHovered = false
        isDragging = false
        panel?.close()
        panel = nil
        meetingTranscriptPanel.close()
        contentView = nil
        iconLabel = nil
        textLabel = nil
        glassView = nil
        tintLayer = nil
        micIconView = nil
        wandIconView = nil
    }

    private func setMeetingTranscriptPanelHovered(_ hovered: Bool) {
        hoverExitWorkItem?.cancel()
        if hovered {
            isHovered = true
        } else {
            scheduleHoverExit()
        }
    }

    private func dismissMeetingTranscript() {
        isMeetingTranscriptManuallyDismissed = true
        meetingTranscriptPanel.hide()
    }

    private func openMeetingNotesFromTranscript() {
        meetingTranscriptPanel.hide()
        onOpenMeetingNotes?()
    }

    // MARK: - Stop Layer (toggle dictation)

    private func addStopLayer(in size: NSSize) {
        removeStopLayer()
        guard let contentView else { return }

        let stop = CALayer()
        stop.frame = FloatingIndicatorControlLayout.trailingControlFrame(in: size)
        stop.cornerRadius = 1
        stop.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor

        contentView.layer?.addSublayer(stop)
        stopLayer = stop
    }

    private func recordingControlSymbol() -> String {
        guard isMeetingRecording else { return "\u{2715}" }
        return isMeetingRecordingPaused ? "\u{25B6}" : "\u{23F8}"
    }

    private func removeStopLayer() {
        stopLayer?.removeFromSuperlayer()
        stopLayer = nil
    }

    private func stopWaveformAnimation() {
        amplitudeTimer?.invalidate()
        amplitudeTimer = nil
        barLayers.forEach { $0.removeFromSuperlayer() }
        barLayers.removeAll()
        smoothedAmplitude = 0
        waveformAnimationMode = .level
        powerProvider = nil
        contentView?.layer?.transform = CATransform3DIdentity
        removeStopLayer()
    }

    private func setupWaveformBars(in frameSize: NSSize) {
        barLayers.forEach { $0.removeFromSuperlayer() }
        barLayers.removeAll()
        guard let layer = contentView?.layer else { return }

        let barCount = 5
        let barWidth: CGFloat = 3
        let barSpacing: CGFloat = 3
        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
        let startX = (frameSize.width - totalWidth) / 2
        let minHeight: CGFloat = 4

        for i in 0..<barCount {
            let bar = CALayer()
            bar.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
            bar.cornerRadius = barWidth / 2
            let x = startX + CGFloat(i) * (barWidth + barSpacing)
            bar.frame = CGRect(x: x, y: (frameSize.height - minHeight) / 2, width: barWidth, height: minHeight)
            layer.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    private func updateWaveformBarsLayout(in frameSize: NSSize) {
        guard !barLayers.isEmpty else { return }
        let barWidth: CGFloat = 3
        let barSpacing: CGFloat = 3
        let totalWidth = CGFloat(barLayers.count) * barWidth + CGFloat(max(0, barLayers.count - 1)) * barSpacing
        let startX = (frameSize.width - totalWidth) / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            var frame = bar.frame
            frame.origin.x = startX + CGFloat(i) * (barWidth + barSpacing)
            frame.origin.y = (frameSize.height - frame.height) / 2
            frame.size.width = barWidth
            bar.frame = frame
            bar.cornerRadius = barWidth / 2
        }
        CATransaction.commit()
    }

    private func ensureWaveformAnimation(in frameSize: NSSize, mode: WaveformAnimationMode) {
        if barLayers.isEmpty {
            setupWaveformBars(in: frameSize)
        } else {
            updateWaveformBarsLayout(in: frameSize)
        }
        setWaveformAnimationMode(mode)
        if amplitudeTimer == nil {
            startWaveformAnimation(mode: mode)
        }
    }

    private func setWaveformAnimationMode(_ mode: WaveformAnimationMode) {
        guard waveformAnimationMode != mode else { return }
        waveformAnimationMode = mode
        waveformAnimationStartedAt = Date()
    }

    private func startWaveformAnimation(mode: WaveformAnimationMode) {
        amplitudeTimer?.invalidate()
        waveformAnimationMode = mode
        waveformAnimationStartedAt = Date()
        let timer = Timer(
            timeInterval: 1.0 / 30.0,
            target: self,
            selector: #selector(waveformTimerFired(_:)),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        amplitudeTimer = timer
    }

    @objc private func waveformTimerFired(_ timer: Timer) {
        guard let contentView else { return }
        let multipliers: [CGFloat] = [0.6, 0.85, 1.0, 0.85, 0.6]
        let minHeight: CGFloat = 3
        let maxHeight: CGFloat = 14
        let pillHeight = contentView.frame.height
        let elapsed = CGFloat(Date().timeIntervalSince(waveformAnimationStartedAt))
        let levelAmplitude: CGFloat
        if waveformAnimationMode == .level {
            let dB = CGFloat(powerProvider?() ?? -160)
            let raw = max(0, min(1, (dB + 68) / 38))
            smoothedAmplitude = 0.48 * raw + 0.52 * smoothedAmplitude
            levelAmplitude = smoothedAmplitude
        } else {
            levelAmplitude = 0
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let m = i < multipliers.count ? multipliers[i] : 1.0
            let amplitude: CGFloat
            switch waveformAnimationMode {
            case .level:
                amplitude = levelAmplitude * m
                bar.opacity = 0.85
            case .waiting:
                let phase = elapsed * 5.8 + CGFloat(i) * 0.72
                amplitude = 0.28 + (sin(phase) + 1) * 0.22 * m
                bar.opacity = Float(0.38 + (sin(phase) + 1) * 0.18)
            }
            let h = minHeight + (maxHeight - minHeight) * amplitude
            bar.frame.size.height = h
            bar.frame.origin.y = (pillHeight - h) / 2
        }
        CATransaction.commit()
    }

    private func applyGlassState(_ state: DictationState, frameSize: NSSize) {
        let config = configStore.load()
        let radius = frameSize.height / 2
        let themeHex = config.recordingColorHex

        // During recording, hide frost and show solid accent. Otherwise frosted glass.
        let isRecording = (state == .recording)
        glassView?.isHidden = isRecording
        glassView?.frame = NSRect(origin: .zero, size: frameSize)
        glassView?.layer?.cornerRadius = radius
        glassView?.layer?.masksToBounds = true

        let tintAlpha: CGFloat
        let tintHex: String
        switch state {
        case .idle:
            tintAlpha = isHovered ? 0.72 : 0.44
            tintHex = "1e1e2e"
        case .preparing:
            tintAlpha = 0.62
            tintHex = "1e1e2e"
        case .recording:
            tintAlpha = 0.85
            tintHex = isVoiceCommand && !isMeetingRecording ? "30659B" : themeHex
        case .transcribing:
            tintAlpha = 0.62
            tintHex = "1e1e2e"
        }
        tintLayer?.isHidden = false
        tintLayer?.backgroundColor = NSColor.colorWith(hexString: tintHex, alpha: tintAlpha).cgColor
        applyTintLayerGeometry(size: frameSize, radius: radius)

        let iconDimension = state == .idle ? config.indicatorSize.iconSize : 18
        let iconSize = NSSize(width: iconDimension, height: iconDimension)

        switch state {
        case .idle:
            // Mic symbol centred (or left-aligned when hovered beside text).
            wandIconView?.isHidden = true
            iconLabel?.isHidden = true
            micIconView?.isHidden = false
            if let mic = micIconView {
                mic.alphaValue = 1
                if isHovered {
                    mic.frame = NSRect(x: 12, y: (frameSize.height - iconSize.height) / 2,
                                      width: iconSize.width, height: iconSize.height)
                } else {
                    mic.frame = NSRect(x: (frameSize.width - iconSize.width) / 2,
                                       y: (frameSize.height - iconSize.height) / 2,
                                       width: iconSize.width, height: iconSize.height)
                }
            }

        case .recording:
            // Waveform bars replace mic icon during recording.
            wandIconView?.isHidden = true
            iconLabel?.isHidden = false   // keeps the ✕ cancel label
            micIconView?.isHidden = true

        case .transcribing:
            // Animated wand beside "Transcribing" label, the pair centred in the pill.
            micIconView?.isHidden = true
            iconLabel?.isHidden = true
            wandIconView?.isHidden = false
            if let wand = wandIconView {
                let gap: CGFloat = 6
                let horizontalPadding: CGFloat = 14
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: .regular)
                ]
                let measuredTextW = max(
                    ceil((transcribingTitle as NSString).size(withAttributes: attrs).width),
                    ceil(textLabel?.intrinsicContentSize.width ?? 0)
                ) + 8
                let availableTextW = max(0, frameSize.width - iconSize.width - gap - (horizontalPadding * 2))
                let textW = min(measuredTextW, availableTextW)
                let totalW = iconSize.width + gap + textW
                let startX = (frameSize.width - totalW) / 2
                wand.frame = NSRect(x: startX, y: (frameSize.height - iconSize.height) / 2,
                                    width: iconSize.width, height: iconSize.height)
                // Reposition text label to sit right of the wand.
                let textH: CGFloat = 14
                textLabel?.frame = NSRect(x: startX + iconSize.width + gap,
                                          y: (frameSize.height - textH) / 2,
                                          width: textW, height: textH)
                textLabel?.isHidden = false
                textLabel?.alphaValue = 1
            }

        case .preparing:
            wandIconView?.isHidden = true
            iconLabel?.isHidden = true
            micIconView?.isHidden = true
        }
    }

    private static func configureTextLabel(_ textLabel: NSTextField) {
        textLabel.alignment = .left
        textLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        textLabel.lineBreakMode = .byTruncatingTail
        textLabel.maximumNumberOfLines = 1
        textLabel.usesSingleLineMode = true
        textLabel.cell?.wraps = false
        textLabel.cell?.isScrollable = false
    }

    private func createPanel(config: AppConfig) {
        let panel = NSPanel(
            contentRect: frameForState(.idle, config: config),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let contentView = HoverIndicatorView(frame: NSRect(origin: .zero, size: panel.frame.size))
        contentView.owner = self
        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = panel.frame.height / 2
        contentView.layer?.masksToBounds = false

        let iconLabel = NSTextField(labelWithString: "")
        iconLabel.alignment = .center
        iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        contentView.addSubview(iconLabel)

        let textLabel = NSTextField(labelWithString: "")
        textLabel.alignment = .left
        textLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        Self.configureTextLabel(textLabel)
        contentView.addSubview(textLabel)

        panel.contentView = contentView

        self.panel = panel
        self.contentView = contentView
        self.iconLabel = iconLabel
        self.textLabel = textLabel

        setupGlassLayer(in: contentView, iconLabel: iconLabel)
    }

    private func setupGlassLayer(in contentView: HoverIndicatorView, iconLabel: NSTextField) {
        // masksToBounds clips both the glass blur and the tint layer to the pill shape.
        // The panel's compositor-level shadow is unaffected.
        contentView.layer?.masksToBounds = true

        // NSVisualEffectView — frosted blur behind the pill.
        let vev = NSVisualEffectView(frame: contentView.bounds)
        vev.autoresizingMask = [.width, .height]
        vev.material = .hudWindow
        vev.blendingMode = .behindWindow
        vev.state = .active
        // Force dark appearance so the glass always looks dark regardless of
        // what's behind the pill (light windows, bright desktops, etc.).
        vev.appearance = NSAppearance(named: .darkAqua)
        vev.isHidden = true
        contentView.addSubview(vev, positioned: .below, relativeTo: iconLabel)
        glassView = vev

        // Dark Catppuccin Mocha tint over the blur — gives the pill a defined
        // dark glass presence rather than showing everything underneath.
        let tint = CALayer()
        tint.backgroundColor = NSColor.colorWith(hex: 0x1e1e2e, alpha: 0.44).cgColor
        tint.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        tint.masksToBounds = false
        tint.cornerCurve = .continuous
        tint.isHidden = true
        contentView.layer?.insertSublayer(tint, at: 0)
        tintLayer = tint

        // Idle icon — uses the user's selected menu bar icon from config.
        // Falls back to waveform.badge.microphone if the configured icon can't be loaded.
        let config = configStore.load()
        let fallbackImage = NSImage(systemSymbolName: "waveform.badge.microphone", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)) ?? NSImage()
        fallbackImage.isTemplate = true
        let idleImage = MenuBarIconRenderer.make(choice: config.menuBarIcon) ?? fallbackImage
        let micView = NSImageView(image: idleImage)
        micView.contentTintColor = MenuBarIconRenderer.shouldApplyMonochromeTint(to: idleImage) ? .white : nil
        micView.imageScaling = .scaleProportionallyDown
        micView.isHidden = true
        contentView.addSubview(micView)
        micIconView = micView

        // wand.and.sparkles — transcribing (animated).
        let wandConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let wandImage = NSImage(systemSymbolName: "wand.and.sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(wandConfig)
        let wandView = NSImageView(image: wandImage ?? NSImage())
        wandView.contentTintColor = .white
        wandView.imageScaling = .scaleProportionallyDown
        wandView.isHidden = true
        contentView.addSubview(wandView)
        wandIconView = wandView

    }

    private func applyTintLayerGeometry(size: NSSize, radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer?.frame = CGRect(origin: .zero, size: size)
        tintLayer?.cornerRadius = radius
        tintLayer?.cornerCurve = .continuous
        CATransaction.commit()
    }

    static func defaultIndicatorCenter(
        in visibleFrame: NSRect,
        idleSize: NSSize = IndicatorSize.medium.idleSize
    ) -> CGPoint {
        anchorCenter(.midTrailing, in: visibleFrame, size: idleSize)
    }

    static func dockAnchorReferenceSize(
        _ anchor: IndicatorAnchor,
        currentSize: NSSize,
        idleSize: NSSize
    ) -> NSSize {
        switch anchor {
        case .dockStart, .dockEnd:
            return idleSize
        default:
            return currentSize
        }
    }

    static func anchorCenter(_ anchor: IndicatorAnchor, in visibleFrame: NSRect, size: NSSize) -> CGPoint {
        let inset: CGFloat = 8
        let leadingX = visibleFrame.minX + size.width / 2 + inset
        let centerX = visibleFrame.midX
        let trailingX = visibleFrame.maxX - size.width / 2 - inset
        let topY = visibleFrame.maxY - size.height / 2 - inset
        let midY = visibleFrame.midY
        let bottomY = visibleFrame.minY + size.height / 2 + inset

        switch anchor {
        case .topLeading:
            return CGPoint(x: leadingX, y: topY)
        case .topCenter, .notch:
            // Notch's floating fallback sits at the top center.
            return CGPoint(x: centerX, y: topY)
        case .topTrailing:
            return CGPoint(x: trailingX, y: topY)
        case .midLeading:
            return CGPoint(x: leadingX, y: midY)
        case .midTrailing:
            return CGPoint(x: trailingX, y: midY)
        case .bottomLeading:
            return CGPoint(x: leadingX, y: bottomY)
        case .bottomCenter:
            return CGPoint(x: centerX, y: bottomY)
        case .bottomTrailing:
            return CGPoint(x: trailingX, y: bottomY)
        case .dockInner, .dockStart, .dockEnd:
            return CGPoint(x: centerX, y: bottomY + 12)
        case .custom:
            return defaultIndicatorCenter(in: visibleFrame, idleSize: size)
        }
    }

    static func dockAnchorCenter(
        _ anchor: IndicatorAnchor,
        dockFrame: NSRect?,
        screenFrame: NSRect,
        visibleFrame: NSRect,
        size: NSSize,
        gap: CGFloat
    ) -> CGPoint {
        guard let dockFrame else {
            return CGPoint(
                x: visibleFrame.midX,
                y: visibleFrame.minY + size.height / 2 + gap
            )
        }
        let gap = max(gap, 0)
        if dockFrame.height > dockFrame.width {
            switch anchor {
            case .dockStart:
                return CGPoint(x: dockFrame.midX, y: dockFrame.maxY + gap + size.height / 2)
            case .dockEnd:
                return CGPoint(x: dockFrame.midX, y: dockFrame.minY - gap - size.height / 2)
            default:
                let x = dockFrame.midX < screenFrame.midX
                    ? dockFrame.maxX + gap + size.width / 2
                    : dockFrame.minX - gap - size.width / 2
                return CGPoint(x: x, y: dockFrame.midY)
            }
        }
        switch anchor {
        case .dockStart:
            return CGPoint(x: dockFrame.minX - gap - size.width / 2, y: dockFrame.midY)
        case .dockEnd:
            return CGPoint(x: dockFrame.maxX + gap + size.width / 2, y: dockFrame.midY)
        default:
            let y = dockFrame.midY < screenFrame.midY
                ? dockFrame.maxY + gap + size.height / 2
                : dockFrame.minY - gap - size.height / 2
            return CGPoint(x: dockFrame.midX, y: y)
        }
    }

    static func dockAlignmentFrame(
        _ dockFrame: NSRect,
        screenFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSRect {
        var alignedFrame = dockFrame
        if dockFrame.height > dockFrame.width {
            let alignedCenterX: CGFloat
            if dockFrame.midX < screenFrame.midX {
                let dockEdge = visibleFrame.minX > screenFrame.minX
                    ? visibleFrame.minX
                    : dockFrame.maxX
                alignedCenterX = (screenFrame.minX + dockEdge) / 2
            } else {
                let dockEdge = visibleFrame.maxX < screenFrame.maxX
                    ? visibleFrame.maxX
                    : dockFrame.minX
                alignedCenterX = (dockEdge + screenFrame.maxX) / 2
            }
            alignedFrame.origin.x = alignedCenterX - dockFrame.width / 2
        } else {
            let dockEdge = visibleFrame.minY > screenFrame.minY
                ? visibleFrame.minY
                : dockFrame.maxY
            let alignedCenterY = (screenFrame.minY + dockEdge) / 2
            alignedFrame.origin.y = alignedCenterY - dockFrame.height / 2
        }
        return alignedFrame
    }

    private static func dockFrame(on screen: NSScreen) -> NSRect? {
        guard let dockPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock")
            .first?.processIdentifier
        else { return nil }

        let app = AXUIElementCreateApplication(dockPID)
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement],
              let dock = children.first,
              var frame = accessibilityFrame(of: dock)
        else { return nil }

        frame.origin.y = (NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY) - frame.maxY
        return frame.intersects(screen.frame) ? frame : nil
    }

    private static func accessibilityFrame(of element: AXUIElement) -> NSRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef,
              let sizeRef else { return nil }

        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size),
              size.width > 0,
              size.height > 0 else { return nil }
        return NSRect(origin: position, size: size)
    }

    private static func positioningBounds(for anchor: IndicatorAnchor, on screen: NSScreen) -> NSRect {
        anchor == .custom || anchor.isDockPosition ? screen.frame : screen.visibleFrame
    }

    static func customIndicatorCenter(
        saved: CGPointCodable?,
        currentFrame: NSRect?,
        screenFrame: NSRect,
        size: NSSize,
        fallback: CGPoint
    ) -> CGPoint {
        if let saved,
           isUsableIndicatorCenter(CGPoint(x: saved.x, y: saved.y), in: screenFrame, size: size) {
            return CGPoint(x: saved.x, y: saved.y)
        }
        if let currentFrame, currentFrame.width > 0 {
            return CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        }
        return fallback
    }

    static func dockInwardExpandedFrame(
        baseFrame: NSRect,
        expandedSize: NSSize,
        dockFrame: NSRect,
        screenFrame: NSRect
    ) -> NSRect {
        let growsLeft = dockFrame.height > dockFrame.width
            ? dockFrame.midX >= screenFrame.midX
            : baseFrame.midX >= dockFrame.midX
        let proposedX = growsLeft ? baseFrame.maxX - expandedSize.width : baseFrame.minX
        return NSRect(
            x: min(max(proposedX, screenFrame.minX), screenFrame.maxX - expandedSize.width),
            y: min(
                max(baseFrame.midY - expandedSize.height / 2, screenFrame.minY),
                screenFrame.maxY - expandedSize.height
            ),
            width: expandedSize.width,
            height: expandedSize.height
        )
    }

    static func dockAlignedFrame(
        center: CGPoint,
        size: NSSize,
        anchor: IndicatorAnchor,
        dockFrame: NSRect,
        bounds: NSRect,
        alignmentTolerance: CGFloat = 16
    ) -> NSRect {
        let proposedX = center.x - size.width / 2
        let proposedY = center.y - size.height / 2
        let verticalDock = dockFrame.height > dockFrame.width

        let x: CGFloat
        let y: CGFloat
        if anchor == .dockStart || anchor == .dockEnd {
            if verticalDock {
                x = clampAllowingSmallOverflow(
                    proposedX,
                    length: size.width,
                    bounds: bounds.minX...bounds.maxX,
                    tolerance: alignmentTolerance
                )
                y = min(max(proposedY, bounds.minY), bounds.maxY - size.height)
            } else {
                x = min(max(proposedX, bounds.minX), bounds.maxX - size.width)
                y = clampAllowingSmallOverflow(
                    proposedY,
                    length: size.height,
                    bounds: bounds.minY...bounds.maxY,
                    tolerance: alignmentTolerance
                )
            }
        } else {
            x = min(max(proposedX, bounds.minX), bounds.maxX - size.width)
            y = min(max(proposedY, bounds.minY), bounds.maxY - size.height)
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private static func clampAllowingSmallOverflow(
        _ origin: CGFloat,
        length: CGFloat,
        bounds: ClosedRange<CGFloat>,
        tolerance: CGFloat
    ) -> CGFloat {
        let underflow = bounds.lowerBound - origin
        let overflow = origin + length - bounds.upperBound
        if underflow > 0, underflow <= tolerance { return origin }
        if overflow > 0, overflow <= tolerance { return origin }
        return min(max(origin, bounds.lowerBound), bounds.upperBound - length)
    }

    static func isUsableIndicatorCenter(
        _ center: CGPoint,
        in visibleFrame: NSRect,
        size: NSSize
    ) -> Bool {
        let allowedRect = visibleFrame.insetBy(dx: size.width / 2, dy: size.height / 2)
        return allowedRect.contains(center)
    }

    private func frameForState(_ state: DictationState, config: AppConfig) -> NSRect {
        guard let targetScreen = positioningScreen() else {
            return NSRect(x: 0, y: 0, width: 64, height: 28)
        }
        let screen = targetScreen.visibleFrame
        let idleSize = config.indicatorSize.idleSize
        let expandsIdleOnHover = state == .idle && isHovered
        let size: NSSize
        switch state {
        case .idle:
            size = expandsIdleOnHover ? config.indicatorSize.hoverSize : idleSize
        case .preparing: size = NSSize(width: 76, height: 22)
        case .recording: size = NSSize(width: 76, height: 22)
        case .transcribing:
            size = Self.transcribingPillSize(title: isVoiceCommand ? String(localized: "Running command") : transcribingTitle, screenWidth: screen.width)
        }

        // Use the pill's current on-screen center if it exists, so state
        // transitions resize around the current position rather than jumping
        // for custom placement. Preset anchors always resolve from config so
        // changing the setting snaps immediately to the chosen anchor.
        let dockFrame: NSRect?
        if config.indicatorAnchor.isDockPosition {
            dockFrame = stableDockFrame(on: targetScreen)
        } else if config.indicatorAnchor == .custom {
            dockFrame = Self.dockFrame(on: targetScreen)
        } else {
            dockFrame = nil
        }
        let anchorSize: NSSize
        if expandsIdleOnHover {
            anchorSize = idleSize
        } else if config.indicatorAnchor.isDockPosition {
            anchorSize = Self.dockAnchorReferenceSize(
                config.indicatorAnchor,
                currentSize: size,
                idleSize: idleSize
            )
        } else {
            anchorSize = size
        }
        let center: CGPoint
        switch config.indicatorAnchor {
        case .custom:
            center = Self.customIndicatorCenter(
                saved: config.indicatorOrigin,
                currentFrame: panel?.frame,
                screenFrame: targetScreen.frame,
                size: anchorSize,
                fallback: Self.defaultIndicatorCenter(in: screen, idleSize: anchorSize)
            )
        case .dockInner, .dockStart, .dockEnd:
            center = Self.dockAnchorCenter(
                config.indicatorAnchor,
                dockFrame: dockFrame,
                screenFrame: targetScreen.frame,
                visibleFrame: screen,
                size: anchorSize,
                gap: CGFloat(config.indicatorDockGap)
            )
        default:
            center = Self.anchorCenter(config.indicatorAnchor, in: screen, size: size)
        }

        let bounds = Self.positioningBounds(for: config.indicatorAnchor, on: targetScreen)
        let baseFrame = dockFrame.map {
            Self.dockAlignedFrame(
                center: center,
                size: anchorSize,
                anchor: config.indicatorAnchor,
                dockFrame: $0,
                bounds: bounds
            )
        } ?? NSRect(
            x: min(max(center.x - anchorSize.width / 2, bounds.minX), bounds.maxX - anchorSize.width),
            y: min(max(center.y - anchorSize.height / 2, bounds.minY), bounds.maxY - anchorSize.height),
            width: anchorSize.width,
            height: anchorSize.height
        )
        if state == .idle,
           expandsIdleOnHover,
           let dockFrame,
           config.indicatorAnchor.isDockPosition
                || baseFrame.insetBy(dx: -64, dy: -64).intersects(dockFrame) {
            return Self.dockInwardExpandedFrame(
                baseFrame: baseFrame,
                expandedSize: size,
                dockFrame: dockFrame,
                screenFrame: bounds
            )
        }
        if state != .idle,
           config.indicatorAnchor == .dockStart || config.indicatorAnchor == .dockEnd,
           let dockFrame,
           size != anchorSize {
            return Self.dockInwardExpandedFrame(
                baseFrame: baseFrame,
                expandedSize: size,
                dockFrame: dockFrame,
                screenFrame: bounds
            )
        }
        if let dockFrame {
            return Self.dockAlignedFrame(
                center: center,
                size: size,
                anchor: config.indicatorAnchor,
                dockFrame: dockFrame,
                bounds: bounds
            )
        }
        let x = min(max(center.x - size.width / 2, bounds.minX), bounds.maxX - size.width)
        let y = min(max(center.y - size.height / 2, bounds.minY), bounds.maxY - size.height)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func styleForState(_ state: DictationState, config: AppConfig) -> (background: NSColor, border: NSColor, icon: String, title: String, iconColor: NSColor, textColor: NSColor, alpha: CGFloat) {
        switch state {
        case .idle:
            return (
                .clear,
                .colorWith(hex: 0xFFFFFF, alpha: isHovered ? 0.14 : 0.22),
                "",
                isHovered ? String(localized: "Hold \(config.dictationHotkey.localizedLabel) to dictate") : "",
                .colorWith(hex: 0xFFFFFF, alpha: 0.75),
                .colorWith(hex: 0xFFFFFF, alpha: 0.75),
                isHovered ? 1.0 : 0.85
            )
        case .preparing:
            return (.clear, .colorWith(hex: 0xFFFFFF, alpha: 0.16), "", "", .white, .white, 1.0)
        case .recording:
            return (
                .clear, .colorWith(hex: 0xFFFFFF, alpha: 0.16),
                isMeetingRecording ? "⏹" : "",
                isMeetingRecording ? "" : "",
                .white, .white, 1.0
            )
        case .transcribing:
            return (
                .clear, .colorWith(hex: 0xFFFFFF, alpha: 0.16),
                "", isVoiceCommand ? String(localized: "Running command") : transcribingTitle,
                .white, .colorWith(hex: 0xFFFFFF, alpha: 0.82), 1.0
            )
        }
    }

    private func transitionDuration(from oldState: DictationState, to newState: DictationState, wasHovered: Bool, isHovered: Bool) -> TimeInterval {
        if newState == .preparing {
            return 0
        }
        if oldState == .preparing, newState == .recording {
            return 0
        }
        if oldState == .idle, newState == .idle, wasHovered != isHovered {
            return isHovered ? 0.24 : 0.2
        }
        if oldState == .idle || newState == .idle {
            return 0.18
        }
        return 0.16
    }

    private func layoutLabels(iconLabel: NSTextField, textLabel: NSTextField, in size: NSSize, hasTitle: Bool, animated: Bool) {
        if !hasTitle {
            let iconSize = iconLabel.attributedStringValue.size()
            let iconWidth = max(26, ceil(iconSize.width) + 4)
            let iconHeight = max(18, ceil(iconSize.height))
            let iconFrame = NSRect(
                x: (size.width - iconWidth) / 2,
                y: (size.height - iconHeight) / 2,
                width: iconWidth,
                height: iconHeight
            )
            if animated {
                iconLabel.animator().frame = iconFrame
                textLabel.animator().alphaValue = 0
                textLabel.animator().frame = .zero
            } else {
                iconLabel.frame = iconFrame
                textLabel.alphaValue = 0
                textLabel.frame = .zero
            }
            return
        }

        let iconSize = iconLabel.attributedStringValue.size()
        let textSize = textLabel.attributedStringValue.size()
        let hasIcon = !iconLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let gap: CGFloat = hasIcon ? 4 : 0
        let horizontalPadding: CGFloat = 12

        let iconWidth = hasIcon ? max(24, ceil(iconSize.width) + 2) : 0
        let iconHeight = max(18, ceil(iconSize.height))
        let availableTextWidth = max(0, size.width - (horizontalPadding * 2) - iconWidth - gap)
        let textWidth = min(ceil(textSize.width) + 2, availableTextWidth)
        let textHeight = max(16, ceil(textSize.height))

        let totalWidth = iconWidth + gap + textWidth
        let originX = max((size.width - totalWidth) / 2, horizontalPadding)

        let iconFrame = NSRect(
            x: originX,
            y: (size.height - iconHeight) / 2,
            width: iconWidth,
            height: iconHeight
        )
        let textFrame = NSRect(
            x: originX + iconWidth + gap,
            y: (size.height - textHeight) / 2,
            width: textWidth,
            height: textHeight
        )
        if animated {
            iconLabel.animator().alphaValue = hasIcon ? 1 : 0
            iconLabel.animator().frame = iconFrame
            textLabel.animator().alphaValue = 1
            textLabel.animator().frame = textFrame
        } else {
            iconLabel.alphaValue = hasIcon ? 1 : 0
            iconLabel.frame = iconFrame
            textLabel.alphaValue = 1
            textLabel.frame = textFrame
        }
    }

    /// The pill size that `handleClick(at:)` hit-tests against.
    var controlHitTestSizeForTesting: CGSize? {
        contentView?.bounds.size
    }

    static func transcribingPillSizeForTesting(title: String, screenWidth: CGFloat) -> NSSize {
        transcribingPillSize(title: title, screenWidth: screenWidth)
    }

    private static func transcribingPillSize(title: String, screenWidth: CGFloat) -> NSSize {
        let font = NSFont.systemFont(ofSize: 11, weight: .regular)
        let iconWidth: CGFloat = 18
        let gap: CGFloat = 6
        let horizontalPadding: CGFloat = 14
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 8
        let preferredWidth = horizontalPadding + iconWidth + gap + textWidth + horizontalPadding
        let minWidth = min(CGFloat(190), max(120, screenWidth - 32))
        let maxWidth = max(minWidth, min(420, screenWidth - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 32)
    }

    private func pointerIsInsidePanel() -> Bool {
        guard let panel else { return false }
        return panel.frame.contains(pointerLocation())
    }
}

private extension NSColor {
    static func colorWith(hex: Int, alpha: CGFloat) -> NSColor {
        NSColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    static func colorWith(hexString: String, alpha: CGFloat = 1.0) -> NSColor {
        var h = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        h = h.hasPrefix("#") ? String(h.dropFirst()) : h
        guard h.count == 6, let value = UInt64(h, radix: 16) else {
            return .colorWith(hex: 0x1e1e2e, alpha: alpha)
        }
        return .colorWith(hex: Int(value), alpha: alpha)
    }
}
